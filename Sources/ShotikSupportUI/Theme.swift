// Brand theme for the widget, ported from sdk/react-native/src/theme.ts (the copy is in Copy.swift). Colors follow the
// system scheme; the founder's brand sets accent, onAccent, radius and font.

#if canImport(UIKit) && !os(watchOS)
import ShotikSupport
import SwiftUI
import UIKit

public struct ShotikColors: Sendable, Equatable {
    public var bg, raised, line, text, sub, faint, danger, ok, warn, backdrop: String

    public static let light = ShotikColors(bg: "#FFFFFF", raised: "#F2F2F4", line: "rgba(0,0,0,0.08)", text: "#0B0B0C", sub: "#6B6B73", faint: "#A3A3AB",
                                           danger: "#E5484D", ok: "#30A46C", warn: "#E38A1B", backdrop: "rgba(0,0,0,0.32)")
    public static let dark = ShotikColors(bg: "#161617", raised: "#252527", line: "rgba(255,255,255,0.09)", text: "#F4F4F5", sub: "#9B9BA3", faint: "#6B6B73",
                                          danger: "#FF6369", ok: "#3DD68C", warn: "#FFB224", backdrop: "rgba(0,0,0,0.5)")
}

public struct SupportTheme: Sendable, Equatable {
    // Brand color for your bubbles, the send button, the launcher and links.
    public var accent: String?
    // Text and icons drawn on the accent (default white).
    public var onAccent: String?
    // Bubble corner radius (default 18); the sheet, chips and fields follow it.
    public var radius: CGFloat?
    // PostScript names for regular and semibold text (default: the system font). Both scale with Dynamic Type.
    public var font: String?
    public var fontBold: String?
    // Force a scheme instead of following the system.
    public var scheme: ColorScheme?
    public var light: ShotikColors?
    public var dark: ShotikColors?

    public init(accent: String? = nil, onAccent: String? = nil, radius: CGFloat? = nil, font: String? = nil, fontBold: String? = nil, scheme: ColorScheme? = nil,
                light: ShotikColors? = nil, dark: ShotikColors? = nil)
    {
        self.accent = accent
        self.onAccent = onAccent
        self.radius = radius
        self.font = font
        self.fontBold = fontBold
        self.scheme = scheme
        self.light = light
        self.dark = dark
    }
}

struct Resolved: Equatable {
    var dark: Bool
    var bg, raised, line, text, sub, faint, danger, ok, warn: Color
    var accent, onAccent: Color
    var radius: CGFloat
    var font: String?
    var fontBold: String?

    init(_ t: SupportTheme, system: ColorScheme) {
        let scheme = t.scheme ?? system
        dark = scheme == .dark
        let c = (dark ? t.dark : t.light) ?? (dark ? ShotikColors.dark : ShotikColors.light)
        bg = Color(css: c.bg)
        raised = Color(css: c.raised)
        line = Color(css: c.line)
        text = Color(css: c.text)
        sub = Color(css: c.sub)
        faint = Color(css: c.faint)
        danger = Color(css: c.danger)
        ok = Color(css: c.ok)
        warn = Color(css: c.warn)
        accent = Color(css: t.accent ?? (dark ? "#0A84FF" : "#007AFF"))
        onAccent = Color(css: t.onAccent ?? "#FFFFFF")
        radius = t.radius ?? 18
        font = t.font
        fontBold = t.fontBold
    }
}

extension Color {
    // #RGB, #RRGGBB, #RRGGBBAA or rgba(r,g,b,a).
    init(css: String) {
        let s = css.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("rgb") {
            let n = s.drop { $0 != "(" }.dropFirst().prefix { $0 != ")" }.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
            self = Color(.sRGB, red: (n.first ?? 0) / 255, green: (n.count > 1 ? n[1] : 0) / 255, blue: (n.count > 2 ? n[2] : 0) / 255, opacity: n.count > 3 ? n[3] : 1)
            return
        }
        var hex = s.hasPrefix("#") ? String(s.dropFirst()) : s
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        let v = UInt64(hex, radix: 16) ?? 0
        if hex.count == 8 {
            self = Color(.sRGB, red: Double((v >> 24) & 255) / 255, green: Double((v >> 16) & 255) / 255, blue: Double((v >> 8) & 255) / 255, opacity: Double(v & 255) / 255)
        } else {
            self = Color(.sRGB, red: Double((v >> 16) & 255) / 255, green: Double((v >> 8) & 255) / 255, blue: Double(v & 255) / 255, opacity: 1)
        }
    }
}

// Widget options, shared by the sheet and the launcher.
public struct SupportWidgetOptions: Sendable, Equatable {
    // Header title (default "Support" in the user's language).
    public var title: String?
    // Who answers besides the AI, shown above founder replies (default "Team").
    public var teamName: String?
    // Chips on the empty thread; a tap sends it as the first message.
    public var quickReplies: [String]
    public var theme: SupportTheme
    // "en" | "ru" (other languages fall back to en). Default: the device locale.
    public var locale: String?
    // Your app's name for the "Rate {app}" row (default "Rate the app").
    public var appName: String?
    // Show the "Something wrong? Write to us" chip after friction (default true; false when you place
    // ShotikSupportFrictionChip yourself).
    public var frictionChip: Bool

    public init(title: String? = nil, teamName: String? = nil, quickReplies: [String] = [], theme: SupportTheme = SupportTheme(), locale: String? = nil,
                appName: String? = nil, frictionChip: Bool = true)
    {
        self.title = title
        self.teamName = teamName
        self.quickReplies = quickReplies
        self.theme = theme
        self.locale = locale
        self.appName = appName
        self.frictionChip = frictionChip
    }
}

// Relative text: a size from the reference that scales with Dynamic Type (capped at the sheet's accessibility2).
struct SKFont: ViewModifier {
    @ScaledMetric var size: CGFloat
    let bold: Bool
    let c: Resolved
    let mono: Bool

    init(_ size: CGFloat, _ style: Font.TextStyle, bold: Bool, c: Resolved, mono: Bool = false) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: style)
        self.bold = bold
        self.c = c
        self.mono = mono
    }

    func body(content: Content) -> some View {
        let f: Font
        if bold, let name = c.fontBold ?? c.font {
            f = .custom(name, fixedSize: size)
        } else if !bold, let name = c.font {
            f = .custom(name, fixedSize: size)
        } else {
            f = .system(size: size, weight: bold ? .semibold : .regular)
        }
        return content.font(mono ? f.monospacedDigit() : f)
    }
}

extension View {
    func sk(_ size: CGFloat, _ style: Font.TextStyle = .body, bold: Bool = false, _ c: Resolved, mono: Bool = false) -> some View {
        modifier(SKFont(size, style, bold: bold, c: c, mono: mono))
    }
}

// Motion tokens from the reference (parts.tsx): bubble 170 ms cubic-bezier(0.25, 0.1, 0.25, 1), y 4 -> 0; chips 200 ms,
// 40 ms stagger, y 6 -> 0; dots 900 ms loop, 150 ms apart; reveal 200 ms on the bubble curve, y 6 -> 0; launcher press spring.
enum Motion {
    static let bubble = Animation.timingCurve(0.25, 0.1, 0.25, 1, duration: 0.17)
    static let chips = 0.2
    static let chipStagger = 0.04
    static let dotsPeriod = 0.9
    static let dotsGap = 0.15
    static let reveal = Animation.timingCurve(0.25, 0.1, 0.25, 1, duration: 0.2)
    static let revealY: CGFloat = 6
    static let press = Animation.interpolatingSpring(mass: 1, stiffness: 400, damping: 15)
}
#endif

// App-facing SwiftUI API. Put .shotikSupportSheet() on the root view: it presents the widget (a system sheet) when
// ShotikSupport.open() runs or a <scheme>://support link arrives, and shows the friction chip after ShotikSupport.friction.
// .shotikSupportLauncher() adds the floating button with the unread badge. Nothing but the launcher is built before the first open: the sheet's content closure runs
// only while it is presented.

#if canImport(UIKit) && !os(watchOS)
import ShotikCore
import ShotikSupport
import SwiftUI
import UIKit

struct SupportSheetModifier: ViewModifier {
    let options: SupportWidgetOptions
    let handleLinks: Bool
    @ObservedObject private var model = SupportModel.shared
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduce

    init(options: SupportWidgetOptions, handleLinks: Bool) {
        self.options = options
        self.handleLinks = handleLinks
    }

    func body(content: Content) -> some View {
        let above = model.launchers > 0
        return content
            .overlay(alignment: above ? .bottomTrailing : .bottom) {
                if options.frictionChip && model.state.friction != nil && !model.state.open {
                    FrictionChip(c: Resolved(options.theme, system: scheme), t: SupportCopy.forLocale(options.locale), reduce: reduce)
                        .padding(.horizontal, above ? 20 : 16)
                        .padding(.bottom, above ? 24 + 56 + 16 : 24)
                }
            }
            .onAppear { model.start() }
            .onOpenURL { url in if handleLinks { ShotikSupport.handle(url: url) } }
            .sheet(isPresented: Binding(get: { model.state.open }, set: { if !$0 { ShotikSupport.close() } })) {
                SupportSheet(options: options)
            }
    }
}

struct SupportLauncherModifier: ViewModifier {
    let options: SupportWidgetOptions
    @ObservedObject private var model = SupportModel.shared
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottomTrailing) {
                if !model.state.open {
                    Launcher(c: Resolved(options.theme, system: scheme), t: SupportCopy.forLocale(options.locale), unread: model.state.unread) {
                        ShotikSupport.open()
                    }
                    .padding(.trailing, 20)
                    .padding(.bottom, 24)
                }
            }
            .onAppear {
                model.start()
                model.launchers += 1
            }
            .onDisappear { model.launchers -= 1 }
    }
}

// The friction chip on its own, for apps that place it themselves (frictionChip: false) or host the widget from UIKit.
public struct ShotikSupportFrictionChip: View {
    let options: SupportWidgetOptions
    @ObservedObject private var model = SupportModel.shared
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduce

    public init(_ options: SupportWidgetOptions = SupportWidgetOptions()) { self.options = options }

    public var body: some View {
        Group {
            if model.state.friction != nil && !model.state.open {
                FrictionChip(c: Resolved(options.theme, system: scheme), t: SupportCopy.forLocale(options.locale), reduce: reduce)
            }
        }
        .onAppear { model.start() }
    }
}

extension View {
    // Presents the Support widget over this view. Opened by ShotikSupport.open(), and by <scheme>://support links when
    // handleLinks is true (the default).
    public func shotikSupportSheet(_ options: SupportWidgetOptions = SupportWidgetOptions(), handleLinks: Bool = true) -> some View {
        modifier(SupportSheetModifier(options: options, handleLinks: handleLinks))
    }

    // A floating launcher with the unread badge at the bottom end of this view.
    public func shotikSupportLauncher(_ options: SupportWidgetOptions = SupportWidgetOptions()) -> some View {
        modifier(SupportLauncherModifier(options: options))
    }
}

// UIKit apps (no SwiftUI root): call once, e.g. in scene(_:willConnectTo:options:). The widget is presented as a
// system sheet over the top view controller whenever ShotikSupport.open() runs.
@MainActor
public enum ShotikSupportWidget {
    private static var presenter: UIKitPresenter?

    public static func install(_ options: SupportWidgetOptions = SupportWidgetOptions()) {
        guard presenter == nil else { return }
        presenter = UIKitPresenter(options: options)
    }
}

@MainActor
final class UIKitPresenter: NSObject, UIAdaptivePresentationControllerDelegate {
    let options: SupportWidgetOptions
    private var observation: ShotikObservation?
    private weak var presented: UIViewController?

    init(options: SupportWidgetOptions) {
        self.options = options
        super.init()
        SupportModel.shared.start()
        observation = ShotikSupport.observe { [weak self] s in self?.apply(s.open) }
    }

    private func apply(_ open: Bool) {
        if open, presented == nil, let top = topController() {
            let host = UIHostingController(rootView: SupportSheet(options: options))
            host.modalPresentationStyle = .pageSheet
            if let sheet = host.sheetPresentationController {
                sheet.detents = [.large()]
                sheet.prefersGrabberVisible = true
                if #available(iOS 16.0, *) { sheet.preferredCornerRadius = (options.theme.radius ?? 18) + 10 }
            }
            host.presentationController?.delegate = self
            presented = host
            top.present(host, animated: true)
        } else if !open, let p = presented {
            presented = nil
            p.dismiss(animated: true)
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        presented = nil
        ShotikSupport.close()
    }

    private func topController() -> UIViewController? {
        var window: UIWindow?
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes where scene.activationState == .foregroundActive {
            window = scene.windows.first { $0.isKeyWindow } ?? scene.windows.first
        }
        var top = window?.rootViewController
        while let p = top?.presentedViewController, !p.isBeingDismissed { top = p }
        return top
    }
}

// The unread total for the app's own Help row badge.
@MainActor
public final class ShotikSupportBadge: ObservableObject {
    @Published public private(set) var unread = 0
    private var observation: ShotikObservation?

    public init() {
        observation = ShotikSupport.observe { [weak self] s in
            if self?.unread != s.unread { self?.unread = s.unread }
        }
    }
}
#endif

// On-device redaction shared by tap labels, error messages, custom props and network paths (PROTOCOL.md 7), a port of
// sdk/react-native/src/analytics/privacy.ts with the same rules in the same order. Runs before anything is queued.
// Character classes are spelled out as ASCII ([A-Za-z0-9_] for JS \w), so the rules match what the reference matches.

import Foundation
import ShotikCore

private func rx(_ pattern: String, _ ci: Bool = false) -> NSRegularExpression {
    try! NSRegularExpression(pattern: pattern, options: ci ? [.caseInsensitive] : [])
}

nonisolated(unsafe) private let RULES: [(NSRegularExpression, String)] = [
    (rx(#"(\bhttps?://[^\s?#]*)[?#][^\s]*"#, true), "$1"),
    (rx(#"\?[A-Za-z0-9_.%-]+=[^\s]*"#), ""),
    (rx(#"\b(Bearer|Basic)\s+[A-Za-z0-9_.~+/=-]+"#, true), "$1 [token]"),
    (rx(#"\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}(?:\.[A-Za-z0-9_-]+)?"#), "[token]"),
    (rx(#"[^\s@<>()"',;:]+@[^\s@<>()"',;:]+"#), "[email]"),
    (rx(#"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b"#, true), "[id]"),
    (rx(#"\b(?=[0-9a-f]*[0-9])[0-9a-f]{16,}\b"#, true), "[id]"),
    (rx(#"\b(?=[A-Za-z0-9_-]*[0-9])(?=[A-Za-z0-9_-]*[A-Za-z])[A-Za-z0-9_-]{24,}"#, true), "[token]"),
]
nonisolated(unsafe) private let PHONE = rx(#"\+?\(?[0-9][0-9\s().-]{5,}[0-9]"#)
nonisolated(unsafe) private let PHONE_SHAPE = rx(#"^\+|[()]|[0-9]\s[0-9]"#)
nonisolated(unsafe) private let DIGITS = rx(#"[0-9]{4,}"#)
nonisolated(unsafe) private let PII_KEY = rx("email|phone|name|token|password|address", true)

private func test(_ re: NSRegularExpression, _ s: String) -> Bool {
    re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
}

public func redact(_ s: String) -> String {
    var out = s
    for (re, to) in RULES {
        out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: to)
    }
    let ns = NSMutableString(string: out)
    for m in PHONE.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed() {
        let found = ns.substring(with: m.range)
        guard found.filter({ $0.isASCII && $0.isNumber }).count >= 7 else { continue }
        ns.replaceCharacters(in: m.range, with: test(PHONE_SHAPE, found) ? "[phone]" : "[n]")
    }
    out = ns as String
    return DIGITS.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "[n]")
}

// Custom props and identify traits: personal-data keys (email, phone, name, token, password, address, any case) are
// dropped, string values redacted, objects cleaned 3 levels deep; dropped(key) reports each dropped key.
func cleanProps(_ props: JSONObject, depth: Int = 0, dropped: (String) -> Void) -> JSONObject {
    func val(_ v: JSON) -> JSON? {
        switch v {
        case .string(let s): return .string(redact(s))
        case .object(let o): return depth < 2 ? .object(cleanProps(o, depth: depth + 1, dropped: dropped)) : nil
        case .array: return nil
        default: return v
        }
    }
    var out = JSONObject()
    for (k, v) in props {
        if test(PII_KEY, k) {
            dropped(k)
            continue
        }
        if case .array(let a) = v { out[k] = .array(a.map { val($0) ?? .null }) } else if let x = val(v) { out[k] = x }
    }
    return out
}

// An accessibilityIdentifier as words for a label: startTrialButton, start-trial, plan_card.annual -> "Start trial button",
// "Start trial", "Plan card annual".
func idWords(_ id: String) -> String {
    var w = id.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
    w = w.replacingOccurrences(of: "[-_.:/#]+", with: " ", options: .regularExpression)
    w = w.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces).lowercased()
    return w.prefix(1).uppercased() + w.dropFirst()
}

// The tap label (PROTOCOL.md 7, labels option): a11y = the element's own accessibility label, else its identifier as
// words; visible = the accessibility label, else the visible text; none = no label. Redacted, digits as #, <= 40 chars.
func tapLabel(_ mode: ShotikLabels, a11y: String?, id: String?, visible: String?) -> String? {
    let raw: String?
    switch mode {
    case .none: return nil
    case .a11y: raw = a11y ?? id.map(idWords)
    case .visible: raw = a11y ?? visible
    }
    guard let raw else { return nil }
    var t = redact(raw).replacingOccurrences(of: "[0-9]", with: "#", options: .regularExpression)
    t = t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    if t.isEmpty { return nil }
    return Health.matches(t) ? "[health]" : String(t.prefix(40))
}

// Health filter (PROTOCOL.md §7), copied verbatim from sdk/react-native/src/analytics/privacy.ts. A tap or rage label
// (after redaction) that contains a term becomes "[health]". Terms match at a word start, case-insensitively; a term
// ending in * is a prefix, any other term is a whole word (an English plural -s / -es included). Russian stems are
// prefixes, with whole word forms where a stem would also hit everyday words (больше, весь, стоп, месячная подписка).
// The app adds terms with ShotikConfig.healthTerms under the same rules; the filter cannot be turned off.
public let HEALTH_TERMS: [String] = [
    "pain", "painful", "ache*", "aching", "symptom*", "injur*", "sore", "боль", "боли", "болью", "болей", "болит*", "больн*", "симптом*", "травм*",
    "diagnos*", "disease*", "illness*", "medical condition*", "health condition*", "chronic*", "fasciitis", "arthritis", "diabet*", "диагноз*", "болезн*", "артрит*", "фасциит*", "диабет*",
    "medic*", "pill", "dose", "dosage*", "prescription*", "лекарств*", "таблет*", "медикамент*",
    "heart rate", "pulse", "blood", "glucose", "insulin", "blood pressure", "weight", "bmi", "пульс*", "давлен*", "вес", "веса", "весу", "весом", "весе", "кровь", "крови", "кровью", "глюкоз*", "инсулин*", "имт",
    "pregnan*", "menstrua*", "period pain", "ovulat*", "fertil*", "беремен*", "месячные", "месячных", "месячными", "овуляц*",
    "anxiety", "anxious", "depress*", "therapy", "therapist*", "тревог*", "тревожн*", "депресс*", "терапи*",
    "heel", "foot", "feet", "arch", "ankle", "knee", "hip", "back pain", "lower back", "upper back", "spine", "пятк*", "стопа", "стопы", "стопе", "стопу", "стопой", "колен*", "спин*", "лодыж*", "бедр*",
]

enum Health {
    private static let word = "a-z0-9а-яё_"

    private static func esc(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s+")
    }

    // The filter as one regex: HEALTH_TERMS plus the app's terms, matched against the lowercased label.
    static func pattern(_ extra: [String] = []) -> NSRegularExpression {
        let alt = (HEALTH_TERMS + extra)
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !($0.hasSuffix("*") ? String($0.dropLast()) : $0).isEmpty }
            .map { $0.hasSuffix("*") ? esc(String($0.dropLast())) : esc($0) + "(?:e?s)?(?![\(word)])" }
        return try! NSRegularExpression(pattern: "(?:^|[^\(word)])(?:" + alt.joined(separator: "|") + ")")
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var re = pattern()

    // The app's own terms, set when Analytics starts.
    static func setExtra(_ terms: [String]) {
        let r = pattern(terms)
        lock.lock()
        re = r
        lock.unlock()
    }

    // True when label contains a term from HEALTH_TERMS or the app's terms. extra overrides the stored app terms.
    static func matches(_ label: String, extra given: [String]? = nil) -> Bool {
        let s = label.lowercased()
        lock.lock()
        let r = re
        lock.unlock()
        let used = given.map { pattern($0) } ?? r
        return used.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
}

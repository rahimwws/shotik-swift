// Support data model, PROTOCOL.md 3.1. Field names match the wire and the React Native reference; unknown statuses and
// authors are kept as strings.

import Foundation
import ShotikCore

public enum Author {
    public static let user = "user"
    public static let ai = "ai"
    public static let founder = "founder"
    public static let system = "system"
    // Founder-only rows (widget events in the founder's timeline). The server never sends them; the client drops any it sees.
    public static let event = "event"
}

public enum SupportStatus: String, Sendable {
    case idle, identifying, connecting, live, offline, error
}

public enum Typing: String, Sendable {
    case ai, founder
}

public enum Receipt: String, Sendable {
    case sending, queued, failed, sent, delivered, seen
}

public enum Pending: String, Sendable {
    case sending, waiting, failed
}

public struct Conversation: Sendable, Equatable, Identifiable {
    public var id: String
    // open | needs_human | resolved | closed, or anything newer.
    public var status: String
    public var subject: String?
    public var lastMessageAt: Int
    public var lastPreview: String?
    public var lastAuthor: String?
    public var createdAt: Int
    // User messages the founder has not read yet; 0 means everything you sent was seen.
    public var founderUnread: Int?
    // "Did this help?" answer once the conversation was resolved: 1, -1, or nil (not asked or not answered yet).
    public var csat: Int?

    public init(id: String, status: String = "open", subject: String? = nil, lastMessageAt: Int, lastPreview: String? = nil,
                lastAuthor: String? = nil, createdAt: Int, founderUnread: Int? = nil, csat: Int? = nil)
    {
        self.id = id
        self.status = status
        self.subject = subject
        self.lastMessageAt = lastMessageAt
        self.lastPreview = lastPreview
        self.lastAuthor = lastAuthor
        self.createdAt = createdAt
        self.founderUnread = founderUnread
        self.csat = csat
    }

    public init?(json: JSON?) {
        guard let j = json, let id = j["id"]?.string else { return nil }
        self.init(id: id, status: j["status"]?.string ?? "open", subject: j["subject"]?.string, lastMessageAt: j["lastMessageAt"]?.int ?? 0,
                  lastPreview: j["lastPreview"]?.string, lastAuthor: j["lastAuthor"]?.string, createdAt: j["createdAt"]?.int ?? 0,
                  founderUnread: j["founderUnread"]?.int, csat: j["csat"]?.int)
    }
}

public struct Attachment: Sendable, Equatable {
    public var id: String
    public var type: String
    public var size: Int
    public var width: Int?
    public var height: Int?
    // Server-relative and signed: show it as serverUrl + path without headers.
    public var path: String

    public init?(json: JSON?) {
        guard let j = json, let id = j["id"]?.string, let path = j["path"]?.string else { return nil }
        self.id = id
        type = j["type"]?.string ?? "image/jpeg"
        size = j["size"]?.int ?? 0
        width = j["width"]?.int
        height = j["height"]?.int
        self.path = path
    }

    var json: JSON {
        ["id": .string(id), "type": .string(type), "size": .int(size), "width": width.map(JSON.int) ?? .null, "height": height.map(JSON.int) ?? .null,
         "path": .string(path)]
    }
}

// A picked photo or screenshot before upload. uri is a file:// URL (the SDK writes downscaled JPEGs to Caches).
public struct LocalAttachment: Sendable, Equatable {
    public var uri: String
    public var type: String?
    public var name: String?
    public var width: Int?
    public var height: Int?

    public init(uri: String, type: String? = nil, name: String? = nil, width: Int? = nil, height: Int? = nil) {
        self.uri = uri
        self.type = type
        self.name = name
        self.width = width
        self.height = height
    }
}

// One image of a message as the UI shows it: a local file while sending, the server path after.
public struct MessageImage: Sendable, Equatable {
    public var uri: String?
    public var path: String?
    public var width: Int?
    public var height: Int?
}

public struct Message: Sendable, Equatable, Identifiable {
    public var id: String
    public var conversationId: String
    public var author: String
    public var body: String
    public var createdAt: Int
    public var meta: JSONObject?
    // When the message reached the other side (Shotik for yours, the device for replies).
    public var deliveredAt: Int?
    public var localId: String?
    public var pending: Pending?

    public init(id: String, conversationId: String, author: String, body: String, createdAt: Int, meta: JSONObject? = nil, deliveredAt: Int? = nil,
                localId: String? = nil, pending: Pending? = nil)
    {
        self.id = id
        self.conversationId = conversationId
        self.author = author
        self.body = body
        self.createdAt = createdAt
        self.meta = meta
        self.deliveredAt = deliveredAt
        self.localId = localId
        self.pending = pending
    }

    public init?(json: JSON?) {
        guard let j = json, let id = j["id"]?.string else { return nil }
        self.init(id: id, conversationId: j["conversationId"]?.string ?? "", author: j["author"]?.string ?? Author.system, body: j["body"]?.string ?? "",
                  createdAt: j["createdAt"]?.int ?? 0, meta: j["meta"]?.object, deliveredAt: j["deliveredAt"]?.int)
    }

    public var images: [MessageImage] {
        (meta?["attachments"]?.array ?? []).map { a in
            MessageImage(uri: a["uri"]?.string, path: a["path"]?.string, width: a["width"]?.int, height: a["height"]?.int)
        }
    }

    public var quickReplies: [String] { (meta?["quickReplies"]?.array ?? []).compactMap(\.string) }

    // Buttons under a founder or AI message, at most 3; kinds this SDK does not know are left out.
    public var actions: [SupportAction] { Array((meta?["actions"]?.array ?? []).compactMap(SupportAction.init(json:)).prefix(3)) }
}

// The user's subscription as the host app knows it (StoreKit 2, RevenueCat), PROTOCOL.md 3.8.
public enum SubscriptionStatus: String, Sendable {
    case trial, active, grace, cancelled, expired, refunded, none
    case billingRetry = "billing_retry"
}

public enum SubscriptionStore: String, Sendable {
    case play, stripe
    case appStore = "app_store"
}

public struct SupportSubscription: Sendable, Equatable {
    public var status: SubscriptionStatus
    public var product: String?
    // P1W | P1M | P3M | P6M | P1Y | lifetime.
    public var period: String?
    // Localized, e.g. "$39.99".
    public var price: String?
    // Unix ms.
    public var renewsAt: Int?
    public var expiresAt: Int?
    public var trialEndsAt: Int?
    public var willRenew: Bool?
    public var store: SubscriptionStore?

    public init(status: SubscriptionStatus, product: String? = nil, period: String? = nil, price: String? = nil, renewsAt: Int? = nil,
                expiresAt: Int? = nil, trialEndsAt: Int? = nil, willRenew: Bool? = nil, store: SubscriptionStore? = nil)
    {
        self.status = status
        self.product = product
        self.period = period
        self.price = price
        self.renewsAt = renewsAt
        self.expiresAt = expiresAt
        self.trialEndsAt = trialEndsAt
        self.willRenew = willRenew
        self.store = store
    }

    var json: JSON {
        var o: JSONObject = ["status": .string(status.rawValue)]
        if let v = product { o["product"] = .string(v) }
        if let v = period { o["period"] = .string(v) }
        if let v = price { o["price"] = .string(v) }
        if let v = renewsAt { o["renewsAt"] = .int(v) }
        if let v = expiresAt { o["expiresAt"] = .int(v) }
        if let v = trialEndsAt { o["trialEndsAt"] = .int(v) }
        if let v = willRenew { o["willRenew"] = .bool(v) }
        if let v = store { o["store"] = .string(v.rawValue) }
        return .object(o)
    }
}

// A native button under a founder or AI message (PROTOCOL.md 3.9).
public enum ActionKind: String, Sendable {
    case restore, custom
    case manageSubscription = "manage_subscription"
    case redeemCode = "redeem_code"
    case changePlan = "change_plan"
    case requestRefund = "request_refund"
    case openUrl = "open_url"
    case writeReview = "write_review"
}

public struct SupportAction: Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: ActionKind
    public var label: String
    // redeem_code: the offer code; change_plan: the product id; open_url: an https URL; custom: the host's action id.
    public var value: String?

    public init(id: String, kind: ActionKind, label: String, value: String? = nil) {
        self.id = id
        self.kind = kind
        self.label = label
        self.value = value
    }

    public init?(json: JSON?) {
        guard let j = json, let kind = j["kind"]?.string.flatMap(ActionKind.init(rawValue:)), let label = j["label"]?.string else { return nil }
        self.init(id: j["id"]?.string ?? kind.rawValue, kind: kind, label: label, value: j["value"]?.string)
    }
}

public enum ActionResult: String, Sendable {
    case done, cancelled, failed
}

public enum CancelReason: String, Sendable {
    case bug, mistake, other
    case tooExpensive = "too_expensive"
    case notUsing = "not_using"
}

public enum OfferKind: String, Sendable {
    case chat
}

// A save offer as the device sees it: the founder's words only. askForOffer asks the founder, whose click sends the code
// or the plan change (nothing that touches money reaches the user without it).
public struct Offer: Sendable, Equatable {
    public var kind: OfferKind
    public var label: String

    init?(json: JSON) {
        guard let kind = json["kind"]?.string.flatMap(OfferKind.init(rawValue:)), let label = json["label"]?.string else { return nil }
        self.kind = kind
        self.label = label
    }
}

// When reviewMoment may ask for a review (PROTOCOL.md 3.11). Missing fields take the server's defaults.
public struct ReviewRules: Sendable, Equatable {
    // Successes of each moment needed before the first ask.
    public var moments: [String: Int] = [:]
    public var minDaysSinceInstall = 3
    public var maxPerYear = 3
    public var quietDaysAfterFriction = 7
    public var quietDaysAfterRefundOrCancel = 30

    init(json: JSON?) {
        for (k, v) in json?["moments"]?.object ?? JSONObject() { moments[k] = v.int ?? 0 }
        minDaysSinceInstall = json?["minDaysSinceInstall"]?.int ?? minDaysSinceInstall
        maxPerYear = json?["maxPerYear"]?.int ?? maxPerYear
        quietDaysAfterFriction = json?["quietDaysAfterFriction"]?.int ?? quietDaysAfterFriction
        quietDaysAfterRefundOrCancel = json?["quietDaysAfterRefundOrCancel"]?.int ?? quietDaysAfterRefundOrCancel
    }
}

public struct CustomAction: Sendable, Equatable {
    public var id: String
    public var label: String
}

// The founder's widget settings for this user (GET /support/v1/config): one save offer per cancel reason (empty while
// this user is inside the offer cooldown), review rules, screens where the friction chip stays quiet, custom actions.
public struct WidgetConfig: Sendable, Equatable {
    public var offers: [CancelReason: Offer] = [:]
    public var offerEligible: Bool
    public var review: ReviewRules
    public var quietScreens: [String]
    public var customActions: [CustomAction]

    init(json: JSON) {
        offerEligible = json["offerEligible"]?.bool ?? false
        review = ReviewRules(json: json["review"])
        quietScreens = (json["quietScreens"]?.array ?? []).compactMap(\.string)
        customActions = (json["customActions"]?.array ?? []).compactMap { (a: JSON) -> CustomAction? in
            guard let id = a["id"]?.string, let label = a["label"]?.string else { return nil }
            return CustomAction(id: id, label: label)
        }
        for (k, v) in json["offers"]?.object ?? JSONObject() {
            if let reason = CancelReason(rawValue: k), let offer = Offer(json: v) { offers[reason] = offer }
        }
    }
}

// What the friction chip offers help for (PROTOCOL.md 3.12).
public enum FrictionKind: String, Sendable {
    case rage, error
    case purchaseFail = "purchase_fail"
}

public struct Friction: Sendable, Equatable {
    public var kind: FrictionKind
    public var screen: String?
    public var element: String?

    public init(kind: FrictionKind, screen: String? = nil, element: String? = nil) {
        self.kind = kind
        self.screen = screen
        self.element = element
    }

    init?(json: JSON?) {
        guard let kind = json?["kind"]?.string.flatMap(FrictionKind.init(rawValue:)) else { return nil }
        self.init(kind: kind, screen: json?["screen"]?.string, element: json?["element"]?.string)
    }

    var json: JSON {
        var o: JSONObject = ["kind": .string(kind.rawValue)]
        if let v = screen { o["screen"] = .string(v) }
        if let v = element { o["element"] = .string(v) }
        return .object(o)
    }
}

// What deleteMyData resolves to: the server erased the install, or the request waits on the device for the network.
public enum EraseResult: String, Sendable {
    case done, pending
}

// Why a conversation started: the friction chip, or a save offer the user asked for (element = the cancel reason).
enum Trigger: Sendable, Equatable {
    case friction(Friction)
    case offer(CancelReason)

    init?(json: JSON?) {
        guard json?["kind"]?.string == "offer" else {
            guard let f = Friction(json: json) else { return nil }
            self = .friction(f)
            return
        }
        guard let r = json?["element"]?.string.flatMap(CancelReason.init(rawValue:)) else { return nil }
        self = .offer(r)
    }

    var json: JSON {
        switch self {
        case .friction(let f): return f.json
        case .offer(let r): return ["kind": "offer", "element": .string(r.rawValue)]
        }
    }
}

// What the widget reports through POST /support/v1/events.
public enum SupportEventKind: String, Sendable {
    case action
    case cancelStarted = "cancel_started"
    case cancelReason = "cancel_reason"
    case offerShown = "offer_shown"
    case offerAccepted = "offer_accepted"
    case cancelContinued = "cancel_continued"
    case refundHelp = "refund_help"
    case refundRequested = "refund_requested"
    case reviewPrompt = "review_prompt"
    case frictionShown = "friction_shown"
    case frictionOpened = "friction_opened"
    case frictionDismissed = "friction_dismissed"
}

// What the host app adds for v1.1 (PROTOCOL.md 3.7-3.11). On SupportClient the hooks run on the SDK queue; through
// ShotikSupport.configure they run on main, and the StoreKit built-ins fill in the ones left nil.
public struct SupportOptions {
    // Consent the host app already collected for AI-drafted replies (Apple 5.1.2(i)); the widget asks while it is nil.
    public var aiConsent: Bool?
    // The App Store id (numbers only), for the write-review and redeem-code links.
    public var appStoreId: String?
    // Read the subscription from StoreKit 2 on launch and on every return to the foreground, instead of setSubscription.
    public var storeKitSubscription: Bool
    // Runs an action tapped under a message. Call done with the outcome, or with nil to open the URL fallback.
    public var onAction: ((SupportAction, @escaping (ActionResult?) -> Void) -> Void)?
    public var openUrl: ((String) -> Void)?
    // The store's review prompt. Called only by reviewMoment when every rule passes.
    public var requestReview: (() -> Void)?
    // The install's analytics, erased with Delete my data (PROTOCOL.md 3.13). nil: ShotikAnalytics once it has started.
    public var analytics: ErasableAnalytics?

    public init(aiConsent: Bool? = nil, appStoreId: String? = nil, storeKitSubscription: Bool = false,
                onAction: ((SupportAction, @escaping (ActionResult?) -> Void) -> Void)? = nil, openUrl: ((String) -> Void)? = nil,
                requestReview: (() -> Void)? = nil, analytics: ErasableAnalytics? = nil)
    {
        self.analytics = analytics
        self.aiConsent = aiConsent
        self.appStoreId = appStoreId
        self.storeKitSubscription = storeKitSubscription
        self.onAction = onAction
        self.openUrl = openUrl
        self.requestReview = requestReview
    }
}

public struct UserInfo: Sendable, Equatable {
    public var userId: String?
    public var name: String?
    public var email: String?
    public var attributes: JSONObject?

    public init(userId: String? = nil, name: String? = nil, email: String? = nil, attributes: JSONObject? = nil) {
        self.userId = userId
        self.name = name
        self.email = email
        self.attributes = attributes
    }

    func merged(_ o: UserInfo) -> UserInfo {
        UserInfo(userId: o.userId ?? userId, name: o.name ?? name, email: o.email ?? email, attributes: o.attributes ?? attributes)
    }
}

public struct SupportState: Sendable, Equatable {
    public var status: SupportStatus = .idle
    public var userId: String?
    public var conversations: [Conversation] = []
    public var messages: [String: [Message]] = [:]
    public var unread = 0
    public var unreadBy: [String: Int] = [:]
    public var open = false
    public var activeConversationId: String?
    public var error: String?
    // Who is typing in each conversation right now (the AI drafting or the founder in Shotik).
    public var typing: [String: Typing] = [:]
    // AI-drafted replies: allowed, refused ("only a person"), or not asked yet (nil).
    public var aiConsent: Bool?
    public var subscription: SupportSubscription?
    public var widget: WidgetConfig?
    // The friction chip to show now, or nil.
    public var friction: Friction?

    public init() {}

    // Messages waiting for the network (the "Offline · n queued" status line).
    public var queuedCount: Int { messages.values.reduce(0) { $0 + $1.filter { $0.pending != nil && $0.pending != .failed }.count } }
}

// Receipt for one of your messages: sending -> sent -> delivered (reached Shotik) -> seen (the founder read it).
// queued = waiting to send: offline, or the last attempt hit a network error, 5xx or 429 (it goes out on its own).
public func receiptOf(_ m: Message, in list: [Message], conversation: Conversation?, offline: Bool = false) -> Receipt? {
    guard m.author == Author.user else { return nil }
    if m.pending == .failed { return .failed }
    if m.pending != nil { return offline || m.pending == .waiting ? .queued : .sending }
    if let unseen = conversation?.founderUnread {
        let mine = list.filter { $0.author == Author.user && $0.pending == nil }
        if let at = mine.firstIndex(where: { $0.id == m.id }), at < mine.count - unseen { return .seen }
    }
    return m.deliveredAt != nil ? .delivered : .sent
}

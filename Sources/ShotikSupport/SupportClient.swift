// Shotik Support client: a port of sdk/react-native/src/client.ts (PROTOCOL.md section 3). Identify (anonymous id
// persisted, merged on sign-in), conversations and messages over HTTP, live replies over /support/v1/stream with
// reconnect and backoff, an offline send queue with optimistic messages and local conversations, and a pull for
// anything missed. Every method runs on the SDK queue; the facade (ShotikSupport) hops there for you.

import Foundation
import ShotikCore

let LOCAL_CONV = "local_conv_"
let DAY = 86_400_000
let FRICTION_N = 3
let FRICTION_QUIET_MS = 7 * DAY

// Review prompt ledger, kept on the device (PROTOCOL.md 3.11).
struct ReviewLedger: Equatable {
    var installAt: Int
    var counts: [String: Int] = [:]
    var prompts: [Int] = []
    var versions: [String] = []
    var frictionAt = 0
    var refundOrCancelAt = 0
    var frictionDismissedAt = 0

    var json: JSON {
        var c = JSONObject()
        for k in counts.keys.sorted() { c[k] = .int(counts[k]!) }
        return ["installAt": .int(installAt), "counts": .object(c), "prompts": .array(prompts.map(JSON.int)), "versions": .array(versions.map(JSON.string)),
                "frictionAt": .int(frictionAt), "refundOrCancelAt": .int(refundOrCancelAt), "frictionDismissedAt": .int(frictionDismissedAt)]
    }

    init(installAt: Int) { self.installAt = installAt }

    init(json: JSON, installAt: Int) {
        self.installAt = json["installAt"]?.int ?? installAt
        for (k, v) in json["counts"]?.object ?? JSONObject() { counts[k] = v.int ?? 0 }
        prompts = (json["prompts"]?.array ?? []).compactMap(\.int)
        versions = (json["versions"]?.array ?? []).compactMap(\.string)
        frictionAt = json["frictionAt"]?.int ?? 0
        refundOrCancelAt = json["refundOrCancelAt"]?.int ?? 0
        frictionDismissedAt = json["frictionDismissedAt"]?.int ?? 0
    }
}

struct Session: Equatable {
    var userToken: String
    var userId: String
    var externalId: String?

    var json: JSON { ["userToken": .string(userToken), "userId": .string(userId), "externalId": externalId.map(JSON.string) ?? .null] }

    init(userToken: String, userId: String, externalId: String?) {
        self.userToken = userToken
        self.userId = userId
        self.externalId = externalId
    }

    init?(json: JSON?) {
        guard let t = json?["userToken"]?.string, let u = json?["userId"]?.string else { return nil }
        self.init(userToken: t, userId: u, externalId: json?["externalId"]?.string)
    }
}

struct QueueAttachment: Equatable {
    var local: LocalAttachment
    var remote: Attachment?

    var json: JSON {
        var o: JSONObject = ["uri": .string(local.uri)]
        if let v = local.type { o["type"] = .string(v) }
        if let v = local.name { o["name"] = .string(v) }
        if let v = local.width { o["width"] = .int(v) }
        if let v = local.height { o["height"] = .int(v) }
        if let r = remote { o["remote"] = r.json }
        return .object(o)
    }

    init(local: LocalAttachment, remote: Attachment? = nil) {
        self.local = local
        self.remote = remote
    }

    init?(json: JSON) {
        guard let uri = json["uri"]?.string else { return nil }
        local = LocalAttachment(uri: uri, type: json["type"]?.string, name: json["name"]?.string, width: json["width"]?.int, height: json["height"]?.int)
        remote = Attachment(json: json["remote"])
    }
}

struct QueueItem: Equatable {
    var localId: String
    var conversationId: String
    var body: String
    var createdAt: Int
    var attempts: Int
    var attachments: [QueueAttachment]?
    var trigger: Trigger?

    var json: JSON {
        var o: JSONObject = ["localId": .string(localId), "conversationId": .string(conversationId), "body": .string(body), "createdAt": .int(createdAt),
                             "attempts": .int(attempts)]
        if let a = attachments { o["attachments"] = .array(a.map(\.json)) }
        if let t = trigger { o["trigger"] = t.json }
        return .object(o)
    }

    init(localId: String, conversationId: String, body: String, createdAt: Int, attempts: Int = 0, attachments: [QueueAttachment]? = nil,
         trigger: Trigger? = nil)
    {
        self.localId = localId
        self.conversationId = conversationId
        self.body = body
        self.createdAt = createdAt
        self.attempts = attempts
        self.attachments = attachments
        self.trigger = trigger
    }

    init?(json: JSON) {
        guard let l = json["localId"]?.string, let c = json["conversationId"]?.string else { return nil }
        self.init(localId: l, conversationId: c, body: json["body"]?.string ?? "", createdAt: json["createdAt"]?.int ?? 0, attempts: json["attempts"]?.int ?? 0,
                  attachments: json["attachments"]?.array?.compactMap(QueueAttachment.init(json:)), trigger: Trigger(json: json["trigger"]))
    }
}

public final class SupportClient: @unchecked Sendable {
    public let appKey: String
    public let serverUrl: String
    private let storage: ShotikStorage
    private let transport: HTTPTransport
    private let sockets: WebSocketFactory
    private let scheduler: Scheduler
    private let identity: ShotikIdentity
    private let random: @Sendable () -> Double
    private let device: @Sendable () -> ShotikDevice?
    // Host hooks and settings (v1.1). Queue-confined like the rest of the client.
    public var options: SupportOptions

    public private(set) var state = SupportState()
    private var listeners: [Int: (SupportState) -> Void] = [:]
    private var nextListener = 0
    private var typingTimers: [String: Cancellable] = [:]
    private var session: Session?
    private var anonId: String?
    private var user = UserInfo()
    private var outbox: [QueueItem] = []
    private var readAt: [String: Int] = [:]
    private var pushToken: (token: String, platform: String)?
    private var ws: WebSocketConnection?
    private var backoffStep = 0
    private var reconnectTimer: Cancellable?
    private var flushTimer: Cancellable?
    private var ping: Cancellable?
    private var flushing = false
    private var identifyRunning = false
    private var identifyAgain = false
    private var identifyStarted = false
    private var loaded = false
    private var full = Set<String>()
    private var stopped = false
    private var subscriptionSet = false
    private var ledger: ReviewLedger
    private var frictionSession = (seen: false, chipShown: false, counts: [String: Int]())
    private var pendingTrigger: Trigger?
    // The reason whose offer the widget showed: showing it empties widget.offers for the cooldown, so it still counts.
    private var offerShown: CancelReason?
    private var eraseTimer: Cancellable?
    private var eraseStep = 0
    private var pendingEvents: [JSON] = []

    public init(appKey: String, serverUrl: String, storage: ShotikStorage = Shotik.storage, transport: HTTPTransport = Shotik.transport,
                sockets: WebSocketFactory = Shotik.sockets, scheduler: Scheduler = Shotik.scheduler, identity: ShotikIdentity = .shared,
                random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
                device: @escaping @Sendable () -> ShotikDevice? = { ShotikDevice.current }, options: SupportOptions = SupportOptions())
    {
        self.appKey = appKey
        var url = serverUrl
        while url.hasSuffix("/") { url.removeLast() }
        self.serverUrl = url
        self.storage = storage
        self.transport = transport
        self.sockets = sockets
        self.scheduler = scheduler
        self.identity = identity
        self.random = random
        self.device = device
        self.options = options
        ledger = ReviewLedger(installAt: scheduler.now())
    }

    @discardableResult
    public func subscribe(_ fn: @escaping (SupportState) -> Void) -> Int {
        nextListener += 1
        listeners[nextListener] = fn
        return nextListener
    }

    public func unsubscribe(_ token: Int) { listeners[token] = nil }

    private func set(_ change: (inout SupportState) -> Void = { _ in }) {
        var next = state
        change(&next)
        next.unreadBy = countUnread(next)
        next.unread = next.unreadBy.values.reduce(0, +)
        state = next
        for fn in listeners.values { fn(next) }
    }

    private func countUnread(_ s: SupportState) -> [String: Int] {
        var out: [String: Int] = [:]
        for c in s.conversations {
            let seen = readAt[c.id] ?? 0
            let n: Int
            if let msgs = s.messages[c.id] {
                n = msgs.filter { $0.author != Author.user && $0.createdAt > seen }.count
            } else {
                n = c.lastAuthor != nil && c.lastAuthor != Author.user && c.lastMessageAt > seen ? 1 : 0
            }
            if n > 0 { out[c.id] = n }
        }
        return out
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        anonId = identity.anonymousId(storage)
        session = Session(json: storage.get(StorageKey.session).flatMap(JSON.parse))
        // signed in until reset(): the launch's identify() before the app's own keeps the user
        if let ext = session?.externalId, user.userId == nil { user.userId = ext }
        outbox = (storage.get(StorageKey.supportQueue).flatMap(JSON.parse)?.array ?? []).compactMap(QueueItem.init(json:))
        readAt = [:]
        for (k, v) in storage.get(StorageKey.read).flatMap(JSON.parse)?.object ?? JSONObject() { readAt[k] = v.int ?? 0 }
        if let p = storage.get(StorageKey.push).flatMap(JSON.parse), let t = p["token"]?.string {
            pushToken = (t, p["platform"]?.string ?? "ios")
        }
        let consent = storage.get(StorageKey.aiConsent)
        let aiConsent: Bool? = consent == "true" ? true : consent == "false" ? false : options.aiConsent
        if aiConsent != state.aiConsent { set { $0.aiConsent = aiConsent } }
        if let l = storage.get(StorageKey.review).flatMap(JSON.parse) { ledger = ReviewLedger(json: l, installAt: ledger.installAt) } else { persist(StorageKey.review, ledger.json) }
        if !erasing().isEmpty { flushErase() }
        if !outbox.isEmpty {
            var messages = state.messages
            for q in outbox { messages[q.conversationId, default: []].append(optimistic(q, q.attempts > 0 ? .waiting : .sending)) }
            set {
                $0.messages = messages
                $0.conversations = withLocalConversations($0.conversations, messages)
            }
        }
    }

    private func persist(_ key: String, _ value: JSON) {
        storage.set(key, value.serialized())
    }

    private func persistQueue() { persist(StorageKey.supportQueue, .array(outbox.map(\.json))) }

    // No request before this (Unix ms): a 429 or 503 asked to wait (Retry-After).
    private var retryAt = 0

    private func persistRead() {
        var o = JSONObject()
        for k in readAt.keys.sorted() { o[k] = .int(readAt[k]!) }
        persist(StorageKey.read, .object(o))
    }

    func request(_ method: String, _ path: String, json body: JSON? = nil, form: Multipart? = nil, _ done: @escaping (Result<JSON, HTTPError>) -> Void) {
        guard Cloud.allowed(serverUrl) else { return done(.failure(HTTPError(status: 0, message: "server not allowed"))) }
        guard let url = URL(string: serverUrl + path) else { return done(.failure(HTTPError(status: 0, message: "bad url"))) }
        let wait = retryAt - scheduler.now()
        if wait > 0 { return done(.failure(HTTPError(status: 429, message: "retry later", retryAfterMs: wait))) }
        var headers = ["x-shotik-key": appKey]
        var data: Data?
        if var f = form {
            headers["content-type"] = f.contentType
            data = f.finish()
        } else {
            headers["content-type"] = "application/json"
            data = body?.data
        }
        if let s = session { headers["x-shotik-user"] = s.userToken }
        let cb = Unchecked(done)
        transport.send(HTTPRequest(method: method, url: url, headers: headers, body: data)) { [self] result in
            let done = cb.value
            if case .success(let r) = result, let ms = r.retryAfterMs { retryAt = scheduler.now() + ms }
            switch result {
            case .failure(let e):
                done(.failure(e as? HTTPError ?? HTTPError(status: 0, message: e.localizedDescription)))
            case .success(let r):
                let json = JSON.parse(r.body) ?? .object(JSONObject())
                if (200..<300).contains(r.status) { done(.success(json)) } else {
                    done(.failure(HTTPError(status: r.status, message: json["error"]?.string ?? "HTTP \(r.status)", retryAfterMs: r.retryAfterMs)))
                }
            }
        }
    }

    // Identify the app user. Without a userId the persisted anonymous id is used; with one, the anonymous user's
    // conversations move to the signed-in user on the server. Calls run one at a time, in order.
    public func identify(_ user: UserInfo = UserInfo()) {
        self.user = self.user.merged(user)
        identifyStarted = true
        if identifyRunning {
            identifyAgain = true
            return
        }
        runIdentify()
    }

    // Identify anonymously unless the app already did.
    public func ensureIdentified() {
        if !identifyStarted { identify() }
    }

    private func runIdentify() {
        identifyRunning = true
        load()
        set {
            $0.status = $0.status == .live ? .live : .identifying
            $0.error = nil
        }
        var body: JSONObject = ["anonymousId": .string(anonId ?? "")]
        if let v = user.userId { body["userId"] = .string(v) }
        if let v = user.name { body["name"] = .string(v) }
        if let v = user.email { body["email"] = .string(v) }
        if let v = user.attributes { body["attributes"] = .object(v) }
        if let d = device() {
            var o: JSONObject = ["platform": .string(d.platform), "osVersion": .string(d.osVersion), "model": .string(d.model)]
            if let v = d.appVersion { o["appVersion"] = .string(v) }
            if let v = d.build { o["build"] = .string(v) }
            o["locale"] = .string(d.locale)
            o["timezone"] = .string(d.timezone)
            body["device"] = .object(o)
            if let v = d.appVersion { body["appVersion"] = .string(v + (d.build.map { " (" + $0 + ")" } ?? "")) }
            body["locale"] = .string(d.locale)
        }
        if let v = state.aiConsent { body["aiConsent"] = .bool(v) }
        if subscriptionSet { body["subscription"] = state.subscription?.json ?? .null }
        request("POST", "/support/v1/identify", json: .object(body)) { [self] result in
            switch result {
            case .success(let r):
                guard let uid = r["user"]?["id"]?.string, let token = r["userToken"]?.string else {
                    set {
                        $0.status = .offline
                        $0.error = "bad identify answer"
                    }
                    break
                }
                let changed = session?.userId != uid
                session = Session(userToken: token, userId: uid, externalId: user.userId)
                persist(StorageKey.session, session!.json)
                let convs = (r["conversations"]?.array ?? []).compactMap(Conversation.init(json:))
                set {
                    $0.userId = uid
                    $0.conversations = withLocalConversations(convs, $0.messages)
                }
                if pushToken != nil { sendPushToken() }
                if changed || ws == nil { connect(resetBackoff: true) }
                scheduleFlush(0)
                sendEvents()
                loadWidget()
            case .failure(let e):
                if e.status == 401 {
                    set {
                        $0.status = .error
                        $0.error = e.message
                    }
                } else {
                    set {
                        $0.status = .offline
                        $0.error = e.message
                    }
                    scheduleReconnect(minMs: e.retryAfterMs ?? 0)
                }
            }
            identifyRunning = false
            if identifyAgain {
                identifyAgain = false
                runIdentify()
            }
        }
    }

    public func setPushToken(_ token: String?, platform: String = "ios") {
        load()
        pushToken = token.map { ($0, platform) }
        persist(StorageKey.push, pushToken.map { ["token": .string($0.token), "platform": .string($0.platform)] } ?? .null)
        if session != nil { sendPushToken() }
    }

    private func sendPushToken() {
        let body: JSON = pushToken.map { ["token": .string($0.token), "platform": .string($0.platform)] } ?? ["token": nil]
        request("POST", "/support/v1/push-token", json: body) { _ in }
    }

    // AI-drafted replies (Apple 5.1.2(i)): true lets the founder's AI draft answers, false keeps the chat person-only.
    public func setAiConsent(_ allowed: Bool) {
        storage.set(StorageKey.aiConsent, String(allowed))
        set { $0.aiConsent = allowed }
        if session != nil { identify() }
    }

    // The subscription the founder sees next to the chat and the widget's Subscription screen shows (nil: none).
    public func setSubscription(_ subscription: SupportSubscription?) {
        subscriptionSet = true
        set { $0.subscription = subscription }
        if session != nil { identify() }
    }

    private func loadWidget() {
        request("GET", "/support/v1/config") { [self] result in
            guard case .success(let r) = result else { return }
            set { $0.widget = WidgetConfig(json: r) }
        }
    }

    // Reports what the user did in the widget; with a conversation it shows in the founder's timeline. Best effort, held
    // until identify answers.
    public func track(_ kind: SupportEventKind, _ data: JSONObject = JSONObject(), conversationId: String? = nil) {
        if kind == .refundRequested || kind == .cancelContinued { updateLedger { $0.refundOrCancelAt = scheduler.now() } }
        if kind == .offerShown { offerShown = data["reason"]?.string.flatMap(CancelReason.init(rawValue:)) }
        if kind == .offerShown, state.widget != nil {
            set {
                $0.widget?.offers = [:]
                $0.widget?.offerEligible = false
            }
        }
        var body: JSONObject = ["kind": .string(kind.rawValue), "data": .object(data)]
        if let id = conversationId, !id.hasPrefix(LOCAL_CONV) { body["conversationId"] = .string(id) }
        pendingEvents.append(.object(body))
        if session != nil { sendEvents() } else { ensureIdentified() }
    }

    private func sendEvents() {
        let list = pendingEvents
        pendingEvents = []
        for e in list { request("POST", "/support/v1/events", json: e) { _ in } }
    }

    // Runs an action from a message: the host's onAction, else the store URL fallbacks. The founder sees the outcome.
    public func runAction(_ action: SupportAction, conversationId: String? = nil, _ done: ((ActionResult) -> Void)? = nil) {
        let finish = { [self] (r: ActionResult?) in
            let result = r ?? (options.onAction != nil && action.kind == .custom ? .done : openFallback(action))
            track(.action, ["actionId": .string(action.id), "action": .string(action.kind.rawValue), "label": .string(action.label), "result": .string(result.rawValue)],
                  conversationId: conversationId)
            done?(result)
        }
        guard let run = options.onAction else { return finish(nil) }
        run(action, finish)
    }

    // The store pages that do the job when the host has no handler.
    public func fallbackUrl(_ action: SupportAction) -> String? { Self.fallbackUrl(action, appStoreId: options.appStoreId) }

    static func fallbackUrl(_ action: SupportAction, appStoreId id: String?) -> String? {
        switch action.kind {
        case .manageSubscription:
            return "https://apps.apple.com/account/subscriptions"
        case .requestRefund:
            return "https://reportaproblem.apple.com"
        case .redeemCode:
            guard let id, let code = action.value else { return nil }
            return "https://apps.apple.com/redeem?ctx=offercodes&id=" + id + "&code=" + encodeURIComponent(code)
        case .writeReview:
            return id.map { "https://apps.apple.com/app/id" + $0 + "?action=write-review" }
        case .openUrl:
            return action.value.flatMap { $0.hasPrefix("https://") ? $0 : nil }
        case .restore, .changePlan, .custom:
            return nil
        }
    }

    private func openFallback(_ action: SupportAction) -> ActionResult {
        guard let url = fallbackUrl(action), let open = options.openUrl else { return .failed }
        open(url)
        return .done
    }

    // "Did this help?" on a resolved conversation (CSAT): 1 or -1 and an optional line.
    public func rate(_ conversationId: String, score: Int, comment: String? = nil, _ done: ((HTTPError?) -> Void)? = nil) {
        guard score == 1 || score == -1 else { return }
        set {
            $0.conversations = $0.conversations.map { c in
                var c = c
                if c.id == conversationId { c.csat = score }
                return c
            }
        }
        var body: JSONObject = ["score": .int(score)]
        if let v = comment { body["comment"] = .string(v) }
        request("POST", "/support/v1/conversations/" + conversationId + "/rating", json: .object(body)) { result in
            if case .failure(let e) = result { done?(e) } else { done?(nil) }
        }
    }

    // A success moment in the app (a goal reached, a streak, a finished lesson). Asks the store's review prompt only when
    // the founder's rules pass: enough of this moment, days since install, not yet in this version, under the yearly cap,
    // and no friction in this session or the quiet days after friction, a refund or a cancel. Returns whether it asked.
    @discardableResult
    public func reviewMoment(_ name: String) -> Bool {
        load()
        updateLedger { $0.counts[name, default: 0] += 1 }
        guard let rules = state.widget?.review, let need = rules.moments[name], need > 0, let ask = options.requestReview else { return false }
        let now = scheduler.now()
        let version = device()?.appVersion ?? ""
        guard ledger.counts[name, default: 0] >= need, now - ledger.installAt >= rules.minDaysSinceInstall * DAY, !ledger.versions.contains(version),
              ledger.prompts.filter({ now - $0 < 365 * DAY }).count < rules.maxPerYear, !frictionSession.seen,
              now - ledger.frictionAt >= rules.quietDaysAfterFriction * DAY, now - ledger.refundOrCancelAt >= rules.quietDaysAfterRefundOrCancel * DAY
        else { return false }
        updateLedger {
            $0.prompts = Array(($0.prompts + [now]).suffix(10))
            $0.versions = Array(($0.versions + [version]).suffix(20))
        }
        ask()
        track(.reviewPrompt, ["moment": .string(name), "version": .string(version)])
        return true
    }

    // Friction from the app: a failed purchase shows the help chip at once; rage taps on one element or the same error
    // three times in a session do too. Once per session, never on quiet screens, and not for a week after "Not now".
    public func friction(_ f: Friction) {
        load()
        let now = scheduler.now()
        frictionSession.seen = true
        updateLedger { $0.frictionAt = now }
        let key = f.kind.rawValue + "|" + (f.element ?? "") + "|" + (f.kind == .rage ? "" : (f.screen ?? ""))
        let n = frictionSession.counts[key, default: 0] + 1
        frictionSession.counts[key] = n
        if n < (f.kind == .error ? FRICTION_N : 1) { return }
        if frictionSession.chipShown || now - ledger.frictionDismissedAt < FRICTION_QUIET_MS { return }
        if let s = f.screen, state.widget?.quietScreens.contains(s) == true { return }
        frictionSession.chipShown = true
        set { $0.friction = f }
        track(.frictionShown, ["friction": .string(f.kind.rawValue), "screen": .string(f.screen ?? ""), "element": .string(f.element ?? "")])
    }

    // The user tapped the chip: the next message starts a conversation that carries what happened.
    public func openFriction() {
        guard let f = state.friction else { return }
        pendingTrigger = .friction(f)
        track(.frictionOpened, ["friction": .string(f.kind.rawValue)])
        set {
            $0.friction = nil
            $0.open = true
            $0.activeConversationId = nil
        }
    }

    // The user took the save offer for this cancel reason: the widget opens on a new conversation that goes to the founder
    // (meta.trigger { kind: offer, element: reason }; the AI never answers it).
    public func askForOffer(_ reason: CancelReason) {
        guard state.widget?.offers[reason] != nil || offerShown == reason else { return }
        pendingTrigger = .offer(reason)
        track(.offerAccepted, ["reason": .string(reason.rawValue)])
        set {
            $0.open = true
            $0.activeConversationId = nil
        }
    }

    public func dismissFriction() {
        guard let f = state.friction else { return }
        updateLedger { $0.frictionDismissedAt = scheduler.now() }
        track(.frictionDismissed, ["friction": .string(f.kind.rawValue)])
        set { $0.friction = nil }
    }

    private func updateLedger(_ change: (inout ReviewLedger) -> Void) {
        change(&ledger)
        persist(StorageKey.review, ledger.json)
    }

    // Show the widget, on one thread when an id is given (else where it was).
    public func open(_ conversationId: String? = nil) {
        set {
            $0.open = true
            if let id = conversationId { $0.activeConversationId = id }
        }
        if let id = conversationId { select(id) }
    }

    public func close() {
        set { $0.open = false }
    }

    // Show one thread (or the list with nil), load its messages and mark it read.
    public func select(_ conversationId: String?) {
        set { $0.activeConversationId = conversationId }
        guard let id = conversationId else { return }
        markRead(id)
        if !id.hasPrefix(LOCAL_CONV) { loadMessages(id) }
    }

    public func markRead(_ conversationId: String) {
        let msgs = state.messages[conversationId] ?? []
        let conv = state.conversations.first { $0.id == conversationId }
        readAt[conversationId] = msgs.filter { $0.pending == nil }.map(\.createdAt).reduce(conv?.lastMessageAt ?? 0, max)
        persistRead()
        set()
        if !conversationId.hasPrefix(LOCAL_CONV), state.userId != nil {
            request("POST", "/support/v1/conversations/" + conversationId + "/read", json: .object(JSONObject())) { _ in }
        }
    }

    public func loadMessages(_ conversationId: String, _ done: (() -> Void)? = nil) {
        let have = (state.messages[conversationId] ?? []).filter { $0.pending == nil }
        let after = full.contains(conversationId) && !have.isEmpty ? have[have.count - 1].createdAt - 1 : 0
        request("GET", "/support/v1/conversations/" + conversationId + "/messages?after=\(after)") { [self] result in
            if case .success(let r) = result {
                full.insert(conversationId)
                mergeMessages(conversationId, (r["messages"]?.array ?? []).compactMap(Message.init(json:)))
                if state.open && state.activeConversationId == conversationId { markRead(conversationId) }
            }
            done?()
        }
    }

    // Send a message. Without a conversation id (or with a local one) a new conversation is started. The message shows
    // at once; the queue delivers it now or once the server is reachable again.
    @discardableResult
    public func send(_ body: String, conversationId: String? = nil, attachments: [LocalAttachment] = []) -> Message? {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty && attachments.isEmpty { return nil }
        load()
        let convId = [conversationId, state.activeConversationId].compactMap { $0 }.first { !$0.isEmpty } ?? LOCAL_CONV + ShotikID.make("")
        let trigger = convId.hasPrefix(LOCAL_CONV) ? pendingTrigger : nil
        pendingTrigger = nil
        let item = QueueItem(localId: ShotikID.make("local_"), conversationId: convId, body: text, createdAt: scheduler.now(),
                             attachments: attachments.isEmpty ? nil : attachments.prefix(4).map { QueueAttachment(local: $0) }, trigger: trigger)
        outbox.append(item)
        persistQueue()
        let msg = optimistic(item, .sending)
        var messages = state.messages
        messages[convId, default: []].append(msg)
        set {
            $0.messages = messages
            $0.conversations = withLocalConversations($0.conversations, messages)
            if $0.open { $0.activeConversationId = convId }
        }
        scheduleFlush(0)
        return msg
    }

    // Retry a failed message now.
    public func retry(_ localMessageId: String) {
        var item: QueueItem
        if let at = outbox.firstIndex(where: { $0.localId == localMessageId }) {
            outbox[at].attempts = 0
            item = outbox[at]
        } else {
            guard let m = state.messages.values.joined().first(where: { $0.localId == localMessageId && $0.pending == .failed }) else { return }
            let atts = m.images.compactMap { a in a.uri.map { QueueAttachment(local: LocalAttachment(uri: $0, width: a.width, height: a.height)) } }
            item = QueueItem(localId: localMessageId, conversationId: m.conversationId, body: m.body, createdAt: m.createdAt, attachments: atts.isEmpty ? nil : atts)
            outbox.append(item)
        }
        persistQueue()
        markPending(item, .sending)
        scheduleFlush(0)
    }

    public var pendingCount: Int { outbox.count }

    // Deliver queued messages in order. Network errors, 5xx and 408 / 429 keep them queued as waiting with backoff; a 501 or another 4xx
    // fails that one message and the rest go on.
    public func flush() {
        guard !flushing else { return }
        flushing = true
        load()
        guard session != nil else {
            flushing = false
            return
        }
        step()
    }

    private func step() {
        guard let item = outbox.first, !stopped else {
            flushing = false
            return
        }
        deliver(item) { [self] error in
            guard let e = error else {
                if let at = outbox.firstIndex(where: { $0.localId == item.localId }) { outbox.remove(at: at) }
                persistQueue()
                return step()
            }
            if e.status == 401 {
                session = nil
                flushing = false
                identify()
                return
            }
            if e.status == 501 || (e.status >= 400 && e.status < 500 && e.status != 408 && e.status != 429) {
                if let at = outbox.firstIndex(where: { $0.localId == item.localId }) { outbox.remove(at: at) }
                persistQueue()
                markPending(item, .failed)
                return step()
            }
            var attempts = item.attempts + 1
            if let at = outbox.firstIndex(where: { $0.localId == item.localId }) {
                outbox[at].attempts += 1
                attempts = outbox[at].attempts
            }
            persistQueue()
            markPending(item, .waiting)
            set {
                $0.status = ws != nil ? $0.status : .offline
                $0.error = e.message
            }
            flushing = false
            scheduleFlush(max(Backoff.send(attempts), e.retryAfterMs ?? 0))
        }
    }

    private func scheduleFlush(_ ms: Int) {
        flushTimer?.cancel()
        flushTimer = scheduler.after(ms) { [weak self] in
            guard let self else { return }
            self.flushTimer = nil
            self.flush()
        }
    }

    // Uploads each picked image once: the result is kept on the queue item, so a retry does not upload again.
    private func upload(_ localId: String, _ index: Int = 0, _ out: [Attachment] = [], _ done: @escaping (Result<[Attachment], HTTPError>) -> Void) {
        guard let item = outbox.first(where: { $0.localId == localId }), let atts = item.attachments, index < atts.count else { return done(.success(out)) }
        if let r = atts[index].remote { return upload(localId, index + 1, out + [r], done) }
        let a = atts[index].local
        guard let url = URL(string: a.uri), let data = try? Data(contentsOf: url) else {
            return done(.failure(HTTPError(status: 400, message: "attachment missing")))
        }
        let type = a.type ?? "image/jpeg"
        var form = Multipart()
        form.file("file", filename: a.name ?? "image." + (type.split(separator: "/").last.map(String.init) ?? "jpg"), type: type, data: data)
        if let w = a.width { form.field("width", String(w)) }
        if let h = a.height { form.field("height", String(h)) }
        request("POST", "/support/v1/attachments", form: form) { [self] result in
            switch result {
            case .failure(let e): done(.failure(e))
            case .success(let r):
                guard let att = Attachment(json: r["attachment"]) else { return done(.failure(HTTPError(status: 500, message: "bad upload answer"))) }
                if let at = outbox.firstIndex(where: { $0.localId == localId }), index < (outbox[at].attachments?.count ?? 0) {
                    outbox[at].attachments![index].remote = att
                    persistQueue()
                }
                upload(localId, index + 1, out + [att], done)
            }
        }
    }

    // A server path (attachment) as a full URL.
    public func url(_ path: String) -> String {
        path.range(of: "^[a-zA-Z]+:", options: .regularExpression) != nil ? path : serverUrl + path
    }

    // "Talk to a person": the conversation goes to the founder's Needs-human list and the AI stops answering it.
    public func handoff(_ conversationId: String) {
        guard !conversationId.hasPrefix(LOCAL_CONV) else { return }
        request("POST", "/support/v1/conversations/" + conversationId + "/handoff", json: .object(JSONObject())) { [self] result in
            guard case .success(let r) = result, let conv = Conversation(json: r["conversation"]) else { return }
            upsertConversation(conv)
            loadMessages(conversationId)
        }
    }

    private func setTyping(_ conversationId: String, _ who: Typing?, ttl: Int = 0) {
        typingTimers.removeValue(forKey: conversationId)?.cancel()
        var typing = state.typing
        if let who, ttl > 0 {
            typing[conversationId] = who
            typingTimers[conversationId] = scheduler.after(ttl) { [weak self] in self?.setTyping(conversationId, nil) }
        } else {
            if typing[conversationId] == nil { return }
            typing[conversationId] = nil
        }
        set { $0.typing = typing }
    }

    private func deliver(_ item: QueueItem, _ done: @escaping (HTTPError?) -> Void) {
        let post = { [self] (atts: [Attachment]) in
            var meta: JSONObject = ["localId": .string(item.localId)]
            if item.attachments?.isEmpty == false { meta["attachments"] = .array(atts.map { ["id": .string($0.id)] }) }
            if let t = item.trigger { meta["trigger"] = t.json }
            let body: JSON = ["body": .string(item.body), "meta": .object(meta)]
            if item.conversationId.hasPrefix(LOCAL_CONV) {
                request("POST", "/support/v1/conversations", json: body) { [self] result in
                    switch result {
                    case .failure(let e): done(e)
                    case .success(let r):
                        guard let conv = Conversation(json: r["conversation"]) else { return done(HTTPError(status: 500, message: "bad answer")) }
                        remapConversation(item.conversationId, conv)
                        if let m = Message(json: r["message"]) { mergeMessages(conv.id, [m]) }
                        done(nil)
                    }
                }
                return
            }
            request("POST", "/support/v1/conversations/" + item.conversationId + "/messages", json: body) { [self] result in
                switch result {
                case .failure(let e): done(e)
                case .success(let r):
                    if let m = Message(json: r["message"]) { mergeMessages(item.conversationId, [m]) }
                    done(nil)
                }
            }
        }
        guard item.attachments?.isEmpty == false else { return post([]) }
        upload(item.localId) { result in
            switch result {
            case .failure(let e): done(e)
            case .success(let atts): post(atts)
            }
        }
    }

    private func remapConversation(_ from: String, _ conv: Conversation) {
        for i in outbox.indices where outbox[i].conversationId == from { outbox[i].conversationId = conv.id }
        persistQueue()
        var messages = state.messages
        messages[conv.id] = (messages[from] ?? []).map { m in
            var m = m
            m.conversationId = conv.id
            return m
        }
        messages[from] = nil
        full.insert(conv.id)
        readAt[conv.id] = conv.lastMessageAt
        let conversations = state.conversations.filter { $0.id != from && $0.id != conv.id }
        set {
            $0.messages = messages
            $0.conversations = sortConvs([conv] + conversations)
            if $0.activeConversationId == from { $0.activeConversationId = conv.id }
        }
    }

    private func optimistic(_ q: QueueItem, _ pending: Pending) -> Message {
        var meta: JSONObject?
        if let atts = q.attachments, !atts.isEmpty {
            meta = ["attachments": .array(atts.map { a in
                ["uri": .string(a.local.uri), "width": a.local.width.map(JSON.int) ?? .null, "height": a.local.height.map(JSON.int) ?? .null,
                 "type": .string(a.local.type ?? "image/jpeg")]
            })]
        }
        return Message(id: q.localId, conversationId: q.conversationId, author: Author.user, body: q.body, createdAt: q.createdAt, meta: meta,
                       localId: q.localId, pending: pending)
    }

    private func markPending(_ item: QueueItem, _ pending: Pending) {
        let convId = outbox.first(where: { $0.localId == item.localId })?.conversationId ?? item.conversationId
        guard let list = state.messages[convId] else { return }
        set {
            $0.messages[convId] = list.map { m in
                var m = m
                if m.localId == item.localId { m.pending = pending }
                return m
            }
        }
    }

    private func withLocalConversations(_ server: [Conversation], _ messages: [String: [Message]]) -> [Conversation] {
        let local = messages.keys.sorted().filter { id in id.hasPrefix(LOCAL_CONV) && !server.contains { $0.id == id } }.map { id -> Conversation in
            let msgs = messages[id] ?? []
            let now = scheduler.now()
            return Conversation(id: id, status: "open", subject: msgs.first.map { String($0.body.prefix(80)) }, lastMessageAt: msgs.last?.createdAt ?? now,
                                lastPreview: msgs.last?.body, lastAuthor: Author.user, createdAt: msgs.first?.createdAt ?? now)
        }
        return sortConvs(local + server)
    }

    private func sortConvs(_ list: [Conversation]) -> [Conversation] {
        list.enumerated().sorted { a, b in
            a.element.lastMessageAt != b.element.lastMessageAt ? a.element.lastMessageAt > b.element.lastMessageAt : a.offset < b.offset
        }.map(\.element)
    }

    private func mergeMessages(_ conversationId: String, _ incoming: [Message]) {
        guard !incoming.isEmpty else { return }
        var list = state.messages[conversationId] ?? []
        for m in incoming where m.author != Author.event {
            let lid = m.meta?["localId"]?.string
            let at = list.firstIndex { $0.id == m.id || (lid != nil && $0.localId == lid) }
            var msg = m
            if let lid { msg.localId = lid }
            let local = at.map { list[$0].images } ?? []
            if local.contains(where: { $0.uri != nil }), var meta = msg.meta {
                let remote = meta["attachments"]?.array ?? []
                meta["attachments"] = .array(remote.enumerated().map { i, a in
                    guard var o = a.object else { return a }
                    if i < local.count, let uri = local[i].uri { o["uri"] = .string(uri) }
                    return .object(o)
                })
                msg.meta = meta
            }
            if let at { list[at] = msg } else { list.append(msg) }
        }
        list = list.enumerated().sorted { a, b in
            a.element.createdAt != b.element.createdAt ? a.element.createdAt < b.element.createdAt : a.offset < b.offset
        }.map(\.element)
        set { $0.messages[conversationId] = list }
    }

    private func upsertConversation(_ conv: Conversation) {
        set { $0.conversations = sortConvs([conv] + $0.conversations.filter { $0.id != conv.id }) }
    }

    // Catch up after a reconnect or when the app comes to the foreground.
    public func pull(_ done: (() -> Void)? = nil) {
        guard session != nil else {
            done?()
            return
        }
        request("GET", "/support/v1/conversations") { [self] result in
            guard case .success(let r) = result else {
                done?()
                return
            }
            let convs = (r["conversations"]?.array ?? []).compactMap(Conversation.init(json:))
            set { $0.conversations = withLocalConversations(convs, $0.messages) }
            var ids = Set(state.messages.keys.filter { !$0.hasPrefix(LOCAL_CONV) })
            if let a = state.activeConversationId, !a.hasPrefix(LOCAL_CONV) { ids.insert(a) }
            guard !ids.isEmpty else {
                done?()
                return
            }
            var left = ids.count
            for id in ids.sorted() {
                loadMessages(id) {
                    left -= 1
                    if left == 0 { done?() }
                }
            }
        }
    }

    // App came back to the foreground: reconnect now, deliver the queue and fetch what was missed.
    public func foreground() {
        if eraseTimer != nil { flushErase() }
        if stopped || session == nil {
            if !stopped && state.status != .identifying { identify() }
            return
        }
        if ws == nil { connect(resetBackoff: true) } else { pull() }
        scheduleFlush(0)
    }

    private final class Box: @unchecked Sendable {
        weak var conn: WebSocketConnection?
    }

    private func connect(resetBackoff: Bool = false) {
        guard !stopped, let s = session else { return }
        if resetBackoff { backoffStep = 0 }
        reconnectTimer?.cancel()
        reconnectTimer = nil
        let old = ws
        ws = nil
        old?.close()
        guard Cloud.allowed(serverUrl) else {
            set { $0.status = .offline }
            return
        }
        let base = serverUrl.hasPrefix("http") ? "ws" + serverUrl.dropFirst(4) : serverUrl
        guard let url = URL(string: base + "/support/v1/stream?key=" + encodeURIComponent(appKey) + "&user=" + encodeURIComponent(s.userToken)) else {
            set {
                $0.status = .offline
                $0.error = "bad url"
            }
            return scheduleReconnect()
        }
        let box = Box()
        let conn = sockets.connect(url, onText: { [weak self] text in
            guard let self, let c = box.conn, self.ws === c else { return }
            self.onFrame(text, c)
        }, onClose: { [weak self] code in
            guard let self, let c = box.conn, self.ws === c else { return }
            self.onClose(code)
        })
        box.conn = conn
        ws = conn
        if state.status != .live { set { $0.status = .connecting } }
    }

    private func onFrame(_ text: String, _ conn: WebSocketConnection) {
        guard text != "pong", let m = JSON.parse(text), let t = m["t"]?.string else { return }
        switch t {
        case "ready":
            backoffStep = 0
            set {
                $0.status = .live
                $0.error = nil
            }
            startPing(conn)
            pull()
            scheduleFlush(0)
        case "typing":
            guard let id = m["conversationId"]?.string else { return }
            setTyping(id, Typing(rawValue: m["who"]?.string ?? "") ?? .founder, ttl: m["ttl"]?.int ?? 0)
        case "message":
            guard let msg = Message(json: m["message"]), msg.author != Author.event else { return }
            if msg.author != Author.user { setTyping(msg.conversationId, nil) }
            mergeMessages(msg.conversationId, [msg])
            if var conv = state.conversations.first(where: { $0.id == msg.conversationId }) {
                conv.lastMessageAt = max(conv.lastMessageAt, msg.createdAt)
                conv.lastPreview = String(msg.body.prefix(140))
                conv.lastAuthor = msg.author
                upsertConversation(conv)
            }
            if state.open && state.activeConversationId == msg.conversationId { markRead(msg.conversationId) }
        case "conversation":
            if let conv = Conversation(json: m["conversation"]) { upsertConversation(conv) }
        default:
            break
        }
    }

    private func startPing(_ conn: WebSocketConnection) {
        ping?.cancel()
        ping = scheduler.after(25_000) { [weak self, weak conn] in
            guard let self, let conn, self.ws === conn else { return }
            conn.send("ping")
            self.startPing(conn)
        }
    }

    private func onClose(_ code: Int) {
        ws = nil
        ping?.cancel()
        ping = nil
        if stopped { return }
        if code == 4003 {
            session = nil
            set {
                $0.status = .error
                $0.error = "unauthorized"
            }
            identify()
            return
        }
        set {
            $0.status = .offline
            if code == 1006 { $0.error = "cannot reach " + serverUrl }
        }
        scheduleReconnect()
    }

    private func scheduleReconnect(minMs: Int = 0) {
        guard !stopped, reconnectTimer == nil else { return }
        let delay = max(Backoff.reconnect(backoffStep, random: random()), minMs)
        backoffStep += 1
        reconnectTimer = scheduler.after(delay) { [weak self] in
            guard let self else { return }
            self.reconnectTimer = nil
            if self.session != nil { self.connect() } else { self.identify() }
        }
    }

    public var reconnectAttempts: Int { backoffStep }
    public var isConnected: Bool { ws != nil }
    public var hasSession: Bool { session != nil }
    public var anonymousId: String? { anonId }

    // Drop the live socket without stopping (the app going to the background).
    public func disconnect() {
        let old = ws
        ws = nil
        ping?.cancel()
        ping = nil
        old?.close()
        if !stopped { set { $0.status = .offline } }
    }

    public func stop() {
        stopped = true
        for t in [reconnectTimer, flushTimer, eraseTimer] + Array(typingTimers.values) { t?.cancel() }
        typingTimers.removeAll()
        reconnectTimer = nil
        flushTimer = nil
        eraseTimer = nil
        disconnect()
        set { $0.status = .idle }
    }

    // Delete my data (Apple 5.1.1(v), GDPR erase; PROTOCOL.md 3.13). The device forgets at once: conversations, queue,
    // ids, AI consent, the review ledger, the push token and the install's analytics (options.analytics, else
    // ShotikAnalytics). Then the server erases what this install's support and analytics recorded. Offline, the request
    // waits on the device under shotik.support.erase and is retried with backoff, after an app restart too. done gets
    // .done once the server confirmed, .pending while it waits to retry.
    public func deleteMyData(_ done: ((EraseResult) -> Void)? = nil) {
        load()
        if let token = session?.userToken {
            let list = erasing()
            if !list.contains(token) { persist(StorageKey.supportErase, .array((list + [token]).map(JSON.string))) }
        }
        reset()
        ledger = ReviewLedger(installAt: scheduler.now())
        pushToken = nil
        storage.remove(StorageKey.review)
        storage.remove(StorageKey.push)
        let finish = { [self] in
            anonId = identity.anonymousId(storage)
            flushErase(done)
        }
        guard let a = options.analytics ?? Shotik.analytics else { return finish() }
        a.forget { ok in
            if !ok { a.reset() }
            finish()
        }
    }

    private func erasing() -> [String] {
        (storage.get(StorageKey.supportErase).flatMap(JSON.parse)?.array ?? []).compactMap(\.string)
    }

    // One POST /support/v1/erase per waiting token, in turn. A network error, 429 or 5xx keeps the token for the next
    // try (2 s doubling to 5 min, at least Retry-After on a 429 or 503); any other answer drops it.
    private func flushErase(_ done: ((EraseResult) -> Void)? = nil) {
        eraseTimer?.cancel()
        eraseTimer = nil
        let tokens = erasing()
        var left = tokens
        var hold = 0
        func finish() {
            if left.isEmpty { storage.remove(StorageKey.supportErase) } else { persist(StorageKey.supportErase, .array(left.map(JSON.string))) }
            guard !left.isEmpty else {
                eraseStep = 0
                done?(.done)
                return
            }
            if !stopped {
                eraseTimer = scheduler.after(max(min(300_000, 2000 * (1 << min(eraseStep, 20))), hold)) { [weak self] in self?.flushErase() }
                eraseStep += 1
            }
            done?(.pending)
        }
        func next(_ i: Int) {
            guard i < tokens.count else { return finish() }
            guard Cloud.allowed(serverUrl), let url = URL(string: serverUrl + "/support/v1/erase") else { return next(i + 1) }
            let headers = ["x-shotik-key": appKey, "x-shotik-user": tokens[i], "content-type": "application/json"]
            let answered = Unchecked { (status: Int, wait: Int?) in
                hold = max(hold, wait ?? 0)
                if !(status == 0 || status == 429 || status >= 500) { left.removeAll { $0 == tokens[i] } }
                next(i + 1)
            }
            transport.send(HTTPRequest(method: "POST", url: url, headers: headers, body: Data("{}".utf8))) { result in
                let res = try? result.get()
                answered.value(res?.status ?? 0, res?.retryAfterMs)
            }
        }
        next(0)
    }

    // Sign-out: forget the identified user and start over as a new anonymous user.
    public func reset() {
        load()
        disconnect()
        session = nil
        user = UserInfo()
        outbox = []
        readAt = [:]
        full.removeAll()
        subscriptionSet = false
        pendingEvents = []
        let current = identity.anonymousId(storage)
        anonId = current == anonId ? identity.renew(storage) : current
        storage.remove(StorageKey.session)
        storage.remove(StorageKey.supportQueue)
        storage.remove(StorageKey.read)
        storage.remove(StorageKey.aiConsent)
        set {
            $0.userId = nil
            $0.conversations = []
            $0.messages = [:]
            $0.activeConversationId = nil
            $0.status = .idle
            $0.error = nil
            $0.typing = [:]
            $0.aiConsent = options.aiConsent
            $0.subscription = nil
            $0.friction = nil
        }
    }
}

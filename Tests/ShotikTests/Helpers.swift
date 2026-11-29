// Test doubles: a transport whose answers are delivered when the test drains it, sockets the test drives frame by frame,
// and a clock the test advances by hand. Everything runs on the test thread, in order, like the SDK queue would.

import Foundation
import XCTest
@testable import ShotikCore

final class ManualScheduler: Scheduler, @unchecked Sendable {
    var t: Int
    private var tasks: [(at: Int, id: Int, c: Cancellable, work: @Sendable () -> Void)] = []
    private var nextId = 0

    init(now: Int = 1_764_281_000_000) { t = now }

    func now() -> Int { t }

    @discardableResult
    func after(_ ms: Int, _ work: @escaping @Sendable () -> Void) -> Cancellable {
        nextId += 1
        let c = Cancellable()
        tasks.append((t + max(0, ms), nextId, c, work))
        return c
    }

    var armed: [Int] { tasks.filter { !$0.c.isCancelled }.map { $0.at - t }.sorted() }

    // Runs every timer due within ms, in time order, then sets the clock to now + ms.
    func advance(_ ms: Int) {
        let target = t + ms
        while true {
            tasks.removeAll { $0.c.isCancelled }
            guard let next = tasks.filter({ $0.at <= target }).min(by: { ($0.at, $0.id) < ($1.at, $1.id) }) else { break }
            tasks.removeAll { $0.id == next.id }
            t = max(t, next.at)
            next.work()
        }
        t = target
    }
}

final class FakeTransport: HTTPTransport, @unchecked Sendable {
    var handler: (HTTPRequest) -> Result<HTTPResponse, Error> = { _ in .success(HTTPResponse(status: 200, json: ["ok": true])) }
    private(set) var requests: [HTTPRequest] = []
    private var pending: [(HTTPRequest, @Sendable (Result<HTTPResponse, Error>) -> Void)] = []

    func send(_ request: HTTPRequest, _ done: @escaping @Sendable (Result<HTTPResponse, Error>) -> Void) {
        requests.append(request)
        pending.append((request, done))
    }

    var inFlight: Int { pending.count }

    func drain() {
        var n = 0
        while !pending.isEmpty && n < 1000 {
            let (r, d) = pending.removeFirst()
            d(handler(r))
            n += 1
        }
    }

    func paths(_ method: String? = nil) -> [String] {
        requests.filter { method == nil || $0.method == method }.map { $0.url.path + ($0.url.query.map { "?" + $0 } ?? "") }
    }

    func reset() { requests = [] }
}

final class FakeConn: WebSocketConnection, @unchecked Sendable {
    let url: URL
    let onText: @Sendable (String) -> Void
    let onClose: @Sendable (Int) -> Void
    var sent: [String] = []
    var closed = false

    init(url: URL, onText: @escaping @Sendable (String) -> Void, onClose: @escaping @Sendable (Int) -> Void) {
        self.url = url
        self.onText = onText
        self.onClose = onClose
    }

    func send(_ text: String) { sent.append(text) }
    func close() { closed = true }

    func receive(_ json: JSON) { onText(json.serialized()) }
    func serverClose(_ code: Int) {
        closed = true
        onClose(code)
    }
}

final class FakeSockets: WebSocketFactory, @unchecked Sendable {
    var conns: [FakeConn] = []
    var autoReady = true

    func connect(_ url: URL, onText: @escaping @Sendable (String) -> Void, onClose: @escaping @Sendable (Int) -> Void) -> WebSocketConnection {
        let c = FakeConn(url: url, onText: onText, onClose: onClose)
        conns.append(c)
        return c
    }

    var last: FakeConn? { conns.last }
    var open: [FakeConn] { conns.filter { !$0.closed } }
}

func ok(_ json: JSON) -> Result<HTTPResponse, Error> { .success(HTTPResponse(status: 200, json: json)) }
func status(_ code: Int, _ error: String = "err") -> Result<HTTPResponse, Error> { .success(HTTPResponse(status: code, json: ["error": .string(error)])) }
let networkDown: Result<HTTPResponse, Error> = .failure(HTTPError(status: 0, message: "offline"))

// Key-sorted serialization, for comparisons that ignore object key order.
func canonical(_ j: JSON) -> String {
    switch j {
    case .object(let o):
        return "{" + o.keys.sorted().map { k in JSON.string(k).serialized() + ":" + canonical(o[k]!) }.joined(separator: ",") + "}"
    case .array(let a):
        return "[" + a.map(canonical).joined(separator: ",") + "]"
    default:
        return j.serialized()
    }
}

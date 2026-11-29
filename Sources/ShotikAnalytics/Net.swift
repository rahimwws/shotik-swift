// Network capture for net events and tap responses (PROTOCOL.md 4.1), through a URLProtocol registered once at start. It
// sees URLSession.shared and the URL loading system's default path; sessions with their own configuration are not seen.
// A request it takes is re-issued with a marker on one inner session and streamed back to the caller as it arrives
// (response, data, completion); redirects are followed inside. Requests to the Shotik server are left alone. Only the
// method, URL (templated by netTarget in the core), status and duration leave this file.

import Foundation
import ShotikCore

enum Net {
    nonisolated(unsafe) static var skip = ""
    nonisolated(unsafe) static var forwarder = NetForwarder(configuration: .default)
    nonisolated(unsafe) static var started: @Sendable () -> Void = { AnalyticsHub.shared.run { $0.netStart() } }
    nonisolated(unsafe) static var finished: @Sendable (String, String, Int, Double) -> Void = { m, url, s, ms in
        AnalyticsHub.shared.run { $0.net(method: m, url: url, status: s, ms: ms) }
    }
    nonisolated(unsafe) private static var installed = false

    // On the SDK queue.
    static func install(skip serverUrl: String) {
        skip = serverUrl
        guard !installed else { return }
        installed = true
        URLProtocol.registerClass(NetProtocol.self)
    }
}

final class NetProtocol: URLProtocol {
    static let mark = "ai.shotik.net"
    private var dataTask: URLSessionDataTask?
    private var forwarder: NetForwarder?
    private var t0: UInt64 = 0
    var response: URLResponse?

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              URLProtocol.property(forKey: mark, in: request) == nil
        else { return false }
        return Net.skip.isEmpty || !url.absoluteString.hasPrefix(Net.skip)
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let r = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else { return }
        URLProtocol.setProperty(true, forKey: Self.mark, in: r)
        t0 = DispatchTime.now().uptimeNanoseconds
        Net.started()
        let f = Net.forwarder
        forwarder = f
        dataTask = f.start(r as URLRequest, for: self)
    }

    override func stopLoading() {
        if let dataTask { forwarder?.cancel(dataTask) }
        dataTask = nil
    }

    func finish(_ error: Error?) {
        if (error as? URLError)?.code != .cancelled {
            let status = error == nil ? (response as? HTTPURLResponse)?.statusCode ?? 0 : 0
            Net.finished(request.httpMethod ?? "GET", request.url?.absoluteString ?? "", status, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        }
        if let error { client?.urlProtocol(self, didFailWithError: error) } else { client?.urlProtocolDidFinishLoading(self) }
    }
}

// The inner session: one for every forwarded request, its callbacks routed back to the NetProtocol that started it.
final class NetForwarder: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var loads: [Int: NetProtocol] = [:]
    private var session: URLSession!

    init(configuration: URLSessionConfiguration) {
        super.init()
        let ops = OperationQueue()
        ops.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: ops)
    }

    func start(_ request: URLRequest, for p: NetProtocol) -> URLSessionDataTask {
        let t = session.dataTask(with: request)
        lock.lock()
        loads[t.taskIdentifier] = p
        lock.unlock()
        t.resume()
        return t
    }

    func cancel(_ t: URLSessionTask) {
        lock.lock()
        loads[t.taskIdentifier] = nil
        lock.unlock()
        t.cancel()
    }

    private func load(_ t: URLSessionTask, remove: Bool = false) -> NetProtocol? {
        lock.lock()
        defer { lock.unlock() }
        return remove ? loads.removeValue(forKey: t.taskIdentifier) : loads[t.taskIdentifier]
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void)
    {
        if let p = load(dataTask) {
            p.response = response
            p.client?.urlProtocol(p, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let p = load(dataTask) else { return }
        p.client?.urlProtocol(p, didLoad: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        load(task, remove: true)?.finish(error)
    }
}

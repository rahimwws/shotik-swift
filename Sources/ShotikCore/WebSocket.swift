// WebSocket on URLSessionWebSocketTask. One URLSession per connection, invalidated on close; every callback lands on the
// SDK queue. onClose fires once with the close code (1006 when the connection dropped without a close frame).

import Foundation

public protocol WebSocketConnection: AnyObject, Sendable {
    func send(_ text: String)
    func close()
}

public protocol WebSocketFactory: Sendable {
    func connect(_ url: URL, onText: @escaping @Sendable (String) -> Void, onClose: @escaping @Sendable (Int) -> Void) -> WebSocketConnection
}

public final class URLSessionWebSockets: WebSocketFactory, @unchecked Sendable {
    private let queue: DispatchQueue

    public init(queue: DispatchQueue) { self.queue = queue }

    public func connect(_ url: URL, onText: @escaping @Sendable (String) -> Void, onClose: @escaping @Sendable (Int) -> Void) -> WebSocketConnection {
        let c = Connection(queue: queue, onText: onText, onClose: onClose)
        c.start(url)
        return c
    }

    final class Connection: NSObject, WebSocketConnection, URLSessionWebSocketDelegate, @unchecked Sendable {
        private let queue: DispatchQueue
        private let onText: @Sendable (String) -> Void
        private let onClose: @Sendable (Int) -> Void
        private var session: URLSession?
        private var task: URLSessionWebSocketTask?
        private var closed = false

        init(queue: DispatchQueue, onText: @escaping @Sendable (String) -> Void, onClose: @escaping @Sendable (Int) -> Void) {
            self.queue = queue
            self.onText = onText
            self.onClose = onClose
        }

        func start(_ url: URL) {
            let ops = OperationQueue()
            ops.underlyingQueue = queue
            ops.maxConcurrentOperationCount = 1
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 20
            let s = URLSession(configuration: c, delegate: self, delegateQueue: ops)
            let t = s.webSocketTask(with: url)
            session = s
            task = t
            t.resume()
            receive()
        }

        private func receive() {
            task?.receive { [weak self] result in
                guard let self else { return }
                self.queue.async {
                    guard !self.closed else { return }
                    switch result {
                    case .success(.string(let s)): self.onText(s)
                    case .success(.data(let d)): self.onText(String(decoding: d, as: UTF8.self))
                    case .success: break
                    case .failure: return self.finish(self.code())
                    }
                    self.receive()
                }
            }
        }

        private func code() -> Int {
            let raw = task?.closeCode.rawValue ?? 0
            return raw == 0 ? 1006 : raw
        }

        private func finish(_ code: Int) {
            guard !closed else { return }
            closed = true
            task?.cancel()
            session?.invalidateAndCancel()
            session = nil
            onClose(code)
        }

        func send(_ text: String) {
            task?.send(.string(text)) { _ in }
        }

        func close() {
            guard !closed else { return }
            closed = true
            task?.cancel(with: .normalClosure, reason: nil)
            session?.invalidateAndCancel()
            session = nil
        }

        func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            finish(closeCode.rawValue == 0 ? 1006 : closeCode.rawValue)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finish(code())
        }
    }
}

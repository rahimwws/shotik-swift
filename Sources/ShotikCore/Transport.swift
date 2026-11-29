// HTTP on URLSession. Completions arrive on the SDK queue (the session's delegate queue runs on it). Tests replace the
// transport with a fake.

import Foundation

public struct HTTPRequest: Sendable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?

    public init(method: String, url: URL, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }

    public var json: JSON? { body.flatMap { JSON.parse($0) } }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var body: Data
    // Lowercased names.
    public var headers: [String: String]

    public init(status: Int, body: Data = Data(), headers: [String: String] = [:]) {
        self.status = status
        self.body = body
        self.headers = headers
    }

    public init(status: Int, json: JSON, headers: [String: String] = [:]) {
        self.init(status: status, body: json.data, headers: headers)
    }

    // The wait a 429 or 503 asks for (Retry-After), in ms.
    public var retryAfterMs: Int? {
        status == 429 || status == 503 ? Cloud.retryAfterMs(headers["retry-after"]) : nil
    }
}

public struct HTTPError: Error, Sendable, CustomStringConvertible {
    // 0 = network error.
    public var status: Int
    public var message: String
    // What Retry-After asked for on a 429 or 503, in ms.
    public var retryAfterMs: Int?

    public init(status: Int, message: String, retryAfterMs: Int? = nil) {
        self.status = status
        self.message = message
        self.retryAfterMs = retryAfterMs
    }

    public var description: String { message }
}

public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest, _ done: @escaping @Sendable (Result<HTTPResponse, Error>) -> Void)
}

public final class URLSessionTransport: HTTPTransport, @unchecked Sendable {
    private let queue: DispatchQueue
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        c.httpMaximumConnectionsPerHost = 2
        c.waitsForConnectivity = false
        let ops = OperationQueue()
        ops.underlyingQueue = queue
        ops.maxConcurrentOperationCount = 1
        return URLSession(configuration: c, delegate: nil, delegateQueue: ops)
    }()

    public init(queue: DispatchQueue) { self.queue = queue }

    public func send(_ request: HTTPRequest, _ done: @escaping @Sendable (Result<HTTPResponse, Error>) -> Void) {
        var r = URLRequest(url: request.url)
        r.httpMethod = request.method
        for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
        r.httpBody = request.body
        session.dataTask(with: r) { data, response, error in
            if let error {
                done(.failure(HTTPError(status: 0, message: error.localizedDescription)))
                return
            }
            let http = response as? HTTPURLResponse
            var headers: [String: String] = [:]
            for (k, v) in http?.allHeaderFields ?? [:] {
                if let k = k as? String, let v = v as? String { headers[k.lowercased()] = v }
            }
            done(.success(HTTPResponse(status: http?.statusCode ?? 0, body: data ?? Data(), headers: headers)))
        }.resume()
    }
}

// multipart/form-data body for the attachment upload.
public struct Multipart: Sendable {
    public let boundary = "shotik-" + ShotikID.chunk() + ShotikID.chunk()
    public private(set) var body = Data()

    public init() {}

    public var contentType: String { "multipart/form-data; boundary=" + boundary }

    public mutating func field(_ name: String, _ value: String) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
    }

    public mutating func file(_ name: String, filename: String, type: String, data: Data) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: \(type)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n".utf8))
    }

    public mutating func finish() -> Data {
        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }
}

// encodeURIComponent.
public func encodeURIComponent(_ s: String) -> String {
    var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)...Unicode.Scalar(127)))
    allowed.insert(charactersIn: "-_.!~*'()")
    return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
}

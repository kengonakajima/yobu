import Foundation
import Network

struct HTTPRequest {
    var method = ""
    var path = ""
    var query: [String: String] = [:]
    var headers: [String: String] = [:]   // keys lowercased
    var body = Data()
}

struct HTTPResponse {
    var status = 200
    var headers: [String: String] = [:]   // ASCII only
    var body = Data()

    static func text(_ status: Int, _ s: String, headers: [String: String] = [:]) -> HTTPResponse {
        HTTPResponse(status: status, headers: headers, body: Data(s.utf8))
    }
}

/// A tiny HTTP/1.1 server bound to 127.0.0.1 only. One request per connection.
final class HTTPServer {
    private let listener: NWListener
    private let handler: (HTTPRequest) async -> HTTPResponse
    private let queue = DispatchQueue(label: "yobu.http")
    var onFailure: ((String) -> Void)?

    init(port: UInt16, handler: @escaping (HTTPRequest) async -> HTTPResponse) throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
        listener = try NWListener(using: params)
        self.handler = handler
    }

    func start() {
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            conn.start(queue: self.queue)
            self.read(conn, Data())
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state { self?.onFailure?("\(error)") }
        }
        listener.start(queue: queue)
    }

    private func read(_ conn: NWConnection, _ soFar: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = soFar
            if let data { buf.append(data) }
            if let req = Self.parse(buf) {
                Task {
                    let res = await self.handler(req)
                    self.send(conn, res)
                }
                return
            }
            if done || error != nil || buf.count > 2_000_000 { conn.cancel(); return }
            self.read(conn, buf)
        }
    }

    /// nil while the request is still incomplete.
    private static func parse(_ buf: Data) -> HTTPRequest? {
        guard let sep = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buf[buf.startIndex..<sep.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return HTTPRequest() }
        var req = HTTPRequest()
        req.method = String(first[0]).uppercased()
        let target = String(first[1])
        if let comps = URLComponents(string: "http://l" + target) {
            req.path = comps.path
            for item in comps.queryItems ?? [] { req.query[item.name] = item.value ?? "" }
        } else {
            req.path = target
        }
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            req.headers[key] = value
        }
        let length = Int(req.headers["content-length"] ?? "") ?? 0
        let bodyStart = sep.upperBound
        guard buf.endIndex - bodyStart >= length else { return nil }
        req.body = Data(buf[bodyStart..<(bodyStart + length)])
        return req
    }

    private func send(_ conn: NWConnection, _ res: HTTPResponse) {
        let reason: String
        switch res.status {
        case 200: reason = "OK"
        case 202: reason = "Accepted"
        case 400: reason = "Bad Request"
        case 404: reason = "Not Found"
        case 410: reason = "Gone"
        default: reason = "Error"
        }
        var head = "HTTP/1.1 \(res.status) \(reason)\r\n"
        var headers = res.headers
        if headers["Content-Type"] == nil { headers["Content-Type"] = "text/plain; charset=utf-8" }
        headers["Content-Length"] = String(res.body.count)
        headers["Connection"] = "close"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(res.body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }
}

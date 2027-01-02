import Foundation

/// Parsed HTTP/1.1 response head.
public struct P2pHTTPResponseHead: Sendable, Equatable {
    public let statusCode: Int
    public let reason: String
    public let headers: [(name: String, value: String)]

    public static func == (lhs: P2pHTTPResponseHead, rhs: P2pHTTPResponseHead) -> Bool {
        guard lhs.statusCode == rhs.statusCode,
              lhs.reason == rhs.reason,
              lhs.headers.count == rhs.headers.count else { return false }
        for i in lhs.headers.indices {
            if lhs.headers[i].name != rhs.headers[i].name || lhs.headers[i].value != rhs.headers[i].value {
                return false
            }
        }
        return true
    }

    public var headerDictionary: [String: String] {
        var dict = [String: String]()
        for (name, value) in headers {
            if let existing = dict[name] {
                dict[name] = "\(existing), \(value)"
            } else {
                dict[name] = value
            }
        }
        return dict
    }

    public func headerValues(named target: String) -> [String] {
        let lower = target.lowercased()
        return headers.compactMap { $0.name.lowercased() == lower ? $0.value : nil }
    }
}

/// Minimal, streaming HTTP/1.1 serializer and incremental response parser over `P2pByteStream`.
public enum P2pHTTP1 {
    private static let maxHeaderBytes = 64 * 1024

    /// Serializes `request` headers (and body if buffered) into HTTP/1.1 bytes targeting `virtualHost`.
    /// Strips `Host`, `Connection`, `Accept-Encoding`, `Content-Length`, `Transfer-Encoding`,
    /// `Origin`, and `Sec-Fetch-*` so the tunnel sets canonical values.
    public static func encodeRequestHead(
        _ request: URLRequest,
        virtualHost: String,
        bodyLength: Int?
    ) throws -> [UInt8] {
        guard let url = request.url else {
            throw P2pError.invalidArgument("URLRequest missing URL")
        }
        let method = (request.httpMethod ?? "GET").uppercased()
        let target = requestTarget(for: url)
        var lines = ["\(method) \(target) HTTP/1.1"]
        lines.append("Host: \(virtualHost)")
        lines.append("Connection: close")
        lines.append("Accept-Encoding: identity")

        if let fields = request.allHTTPHeaderFields {
            for key in fields.keys.sorted() {
                let lower = key.lowercased()
                if lower == "host"
                    || lower == "connection"
                    || lower == "accept-encoding"
                    || lower == "content-length"
                    || lower == "transfer-encoding"
                    || lower == "origin"
                    || lower.hasPrefix("sec-fetch-")
                {
                    continue
                }
                guard let value = fields[key] else { continue }
                let cleanKey = sanitizeHeaderToken(key)
                let cleanVal = sanitizeHeaderValue(value)
                if !cleanKey.isEmpty {
                    lines.append("\(cleanKey): \(cleanVal)")
                }
            }
        }

        if let bodyLength {
            lines.append("Content-Length: \(bodyLength)")
        } else if method != "GET" && method != "HEAD" && method != "DELETE" {
            lines.append("Content-Length: 0")
        }
        let joined = lines.joined(separator: "\r\n") + "\r\n\r\n"
        return Array(joined.utf8)
    }

    public static func requestTarget(for url: URL) -> String {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "/"
        }
        var path = comps.percentEncodedPath
        if path.isEmpty { path = "/" }
        if let query = comps.percentEncodedQuery, !query.isEmpty {
            return "\(path)?\(query)"
        }
        return path
    }

    static func sanitizeHeaderToken(_ s: String) -> String {
        String(s.unicodeScalars.filter { $0 != "\r" && $0 != "\n" && $0 != ":" })
    }

    static func sanitizeHeaderValue(_ s: String) -> String {
        String(s.unicodeScalars.filter { $0 != "\r" && $0 != "\n" })
    }

    /// Reads the request body from `httpBody` or `httpBodyStream` (if present).
    public static func readRequestBody(_ request: URLRequest) throws -> [UInt8]? {
        if let data = request.httpBody {
            return Array(data)
        }
        guard let input = request.httpBodyStream else {
            return nil
        }
        input.open()
        defer { input.close() }
        var out = [UInt8]()
        var buf = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            let n = input.read(&buf, maxLength: buf.count)
            if n < 0 {
                throw P2pError.connectFailed("failed to read HTTP request body stream")
            }
            if n == 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        return out
    }

    /// Sends `request` over `stream` and streams the HTTP/1.1 response incrementally.
    public static func perform(
        request: URLRequest,
        virtualHost: String,
        over stream: P2pByteStream,
        readTimeout: TimeInterval? = nil,
        onResponse: (P2pHTTPResponseHead) -> Void,
        onData: (Data) -> Void
    ) throws {
        let method = (request.httpMethod ?? "GET").uppercased()
        let body = try readRequestBody(request)
        let head = try encodeRequestHead(request, virtualHost: virtualHost, bodyLength: body?.count)
        try stream.writeAll(head)
        if let body, !body.isEmpty {
            try stream.writeAll(body)
        }

        // Keep the write side open while reading the response; Content-Length and
        // Connection: close frame the request, and servers without httpAllowHalfOpen
        // abort the response on an early FIN.
        try readResponse(
            method: method,
            from: stream,
            readTimeout: readTimeout,
            onResponse: onResponse,
            onData: onData
        )
        stream.halfClose()
    }

    /// Incrementally reads and parses an HTTP/1.1 response from `stream`, delivering body chunks
    /// immediately (suitable for SSE).
    public static func readResponse(
        method: String,
        from stream: P2pByteStream,
        readTimeout: TimeInterval? = nil,
        onResponse: (P2pHTTPResponseHead) -> Void,
        onData: (Data) -> Void
    ) throws {
        var buffer = [UInt8]()
        var head: P2pHTTPResponseHead

        // Skip informational 1xx responses (except 101, which has no body here).
        while true {
            let headerEnd = try readUntilHeaderEnd(from: stream, buffer: &buffer, timeout: readTimeout)
            let headerBytes = Array(buffer[0..<headerEnd])
            buffer.removeFirst(headerEnd + 4)
            head = try parseResponseHead(headerBytes)
            if (100..<200).contains(head.statusCode) && head.statusCode != 101 {
                continue
            }
            break
        }

        onResponse(head)

        let noBody = method.uppercased() == "HEAD"
            || (100..<200).contains(head.statusCode)
            || head.statusCode == 204
            || head.statusCode == 304
        if noBody {
            return
        }

        let isChunked = head.headerValues(named: "transfer-encoding")
            .joined(separator: ",")
            .split(separator: ",")
            .contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == "chunked" }

        if isChunked {
            try readChunkedBody(from: stream, buffer: &buffer, timeout: readTimeout, onData: onData)
            return
        }

        if let clRaw = head.headerValues(named: "content-length").first?.trimmingCharacters(in: .whitespaces),
           let contentLength = Int(clRaw),
           contentLength >= 0
        {
            var remaining = contentLength
            if !buffer.isEmpty && remaining > 0 {
                let take = min(buffer.count, remaining)
                onData(Data(buffer[0..<take]))
                buffer.removeFirst(take)
                remaining -= take
            }
            while remaining > 0 {
                let chunk = try stream.read(maxBytes: min(65_536, remaining), timeout: readTimeout)
                if chunk.isEmpty {
                    throw P2pError.closed(reason: .remoteClose, retryable: true)
                }
                let take = min(chunk.count, remaining)
                onData(Data(chunk[0..<take]))
                remaining -= take
            }
            return
        }

        // EOF-delimited body (e.g. HTTP/1.1 with Connection: close).
        if !buffer.isEmpty {
            onData(Data(buffer))
            buffer.removeAll()
        }
        while true {
            let chunk = try stream.read(maxBytes: 65_536, timeout: readTimeout)
            if chunk.isEmpty { break }
            onData(Data(chunk))
        }
    }

    static func findCRLFCRLF(_ buf: [UInt8]) -> Int? {
        guard buf.count >= 4 else { return nil }
        for i in 0...(buf.count - 4) {
            if buf[i] == 0x0d && buf[i + 1] == 0x0a && buf[i + 2] == 0x0d && buf[i + 3] == 0x0a {
                return i
            }
        }
        return nil
    }

    private static func findCRLF(_ buf: [UInt8]) -> Int? {
        guard buf.count >= 2 else { return nil }
        for i in 0...(buf.count - 2) {
            if buf[i] == 0x0d && buf[i + 1] == 0x0a {
                return i
            }
        }
        return nil
    }

    private static func readUntilHeaderEnd(
        from stream: P2pByteStream,
        buffer: inout [UInt8],
        timeout: TimeInterval?
    ) throws -> Int {
        while true {
            if let idx = findCRLFCRLF(buffer) {
                return idx
            }
            if buffer.count > maxHeaderBytes {
                throw P2pError.invalidArgument("HTTP response headers exceed limit")
            }
            let chunk = try stream.read(maxBytes: 16 * 1024, timeout: timeout)
            if chunk.isEmpty {
                throw P2pError.closed(reason: .remoteClose, retryable: true)
            }
            buffer.append(contentsOf: chunk)
        }
    }

    public static func parseResponseHead(_ bytes: [UInt8]) throws -> P2pHTTPResponseHead {
        let text = String(decoding: bytes, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        guard let statusLine = lines.first, !statusLine.isEmpty else {
            throw P2pError.invalidArgument("empty HTTP status line")
        }
        let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2,
              parts[0].hasPrefix("HTTP/1."),
              let code = Int(parts[1]),
              (100...999).contains(code)
        else {
            throw P2pError.invalidArgument("malformed HTTP status line")
        }
        let reason = parts.count >= 3 ? String(parts[2]) : ""
        var headers = [(name: String, value: String)]()
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else {
                throw P2pError.invalidArgument("malformed HTTP header line")
            }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers.append((name, value))
        }
        return P2pHTTPResponseHead(statusCode: code, reason: reason, headers: headers)
    }

    private static func readLine(
        from stream: P2pByteStream,
        buffer: inout [UInt8],
        timeout: TimeInterval?
    ) throws -> String {
        while true {
            if let idx = findCRLF(buffer) {
                let line = String(decoding: buffer[0..<idx], as: UTF8.self)
                buffer.removeFirst(idx + 2)
                return line
            }
            if buffer.count > maxHeaderBytes {
                throw P2pError.invalidArgument("HTTP chunk line too long")
            }
            let chunk = try stream.read(maxBytes: 16 * 1024, timeout: timeout)
            if chunk.isEmpty {
                throw P2pError.closed(reason: .remoteClose, retryable: true)
            }
            buffer.append(contentsOf: chunk)
        }
    }

    private static func readChunkedBody(
        from stream: P2pByteStream,
        buffer: inout [UInt8],
        timeout: TimeInterval?,
        onData: (Data) -> Void
    ) throws {
        while true {
            let sizeLine = try readLine(from: stream, buffer: &buffer, timeout: timeout)
            let sizePart = sizeLine.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(sizePart, radix: 16), chunkSize >= 0 else {
                throw P2pError.invalidArgument("invalid HTTP chunk size")
            }
            if chunkSize == 0 {
                // Consume optional trailer lines until empty line.
                while true {
                    let trailer = try readLine(from: stream, buffer: &buffer, timeout: timeout)
                    if trailer.isEmpty { return }
                }
            }
            var remaining = chunkSize
            while remaining > 0 {
                if !buffer.isEmpty {
                    let take = min(buffer.count, remaining)
                    onData(Data(buffer[0..<take]))
                    buffer.removeFirst(take)
                    remaining -= take
                } else {
                    let chunk = try stream.read(maxBytes: min(65_536, remaining), timeout: timeout)
                    if chunk.isEmpty {
                        throw P2pError.closed(reason: .remoteClose, retryable: true)
                    }
                    let take = min(chunk.count, remaining)
                    onData(Data(chunk[0..<take]))
                    if chunk.count > take {
                        buffer.append(contentsOf: chunk[take..<chunk.count])
                    }
                    remaining -= take
                }
            }
            // Consume trailing CRLF after chunk payload.
            let crlf = try readLine(from: stream, buffer: &buffer, timeout: timeout)
            guard crlf.isEmpty else {
                throw P2pError.invalidArgument("missing CRLF after HTTP chunk")
            }
        }
    }
}

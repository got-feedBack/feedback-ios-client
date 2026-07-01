// HTTPProxyHandler.swift
// FeedbackClient

import Foundation
import Network

// MARK: - Supporting types

/// Errors produced during HTTP request proxying.
enum HTTPProxyHandlerError: Error, LocalizedError {
    /// The raw bytes from the client could not be parsed as an HTTP/1.1 request.
    case invalidRequest(String)
    /// A valid upstream URL could not be constructed from the request path and the configured base URL.
    case upstreamURLConstruction(String)
    /// The declared request body exceeds `HTTPProxyHandler.maxRequestBodyBytes`.
    case requestBodyTooLarge(limit: Int)

    var errorDescription: String? {
        switch self {
        case .invalidRequest(let reason):
            return "Invalid HTTP request: \(reason)"
        case .upstreamURLConstruction(let reason):
            return "Could not construct upstream URL: \(reason)"
        case .requestBodyTooLarge(let limit):
            return "Request body exceeds the \(limit)-byte limit"
        }
    }

    /// The downstream HTTP status to return for this error.
    var httpStatus: Int {
        switch self {
        case .requestBodyTooLarge:
            return 413   // Payload Too Large
        case .invalidRequest, .upstreamURLConstruction:
            return 400
        }
    }
}

/// A parsed HTTP/1.1 request: request line + headers + body.
///
/// `path` holds the full request-target as written in the request line
/// (e.g. `/api/songs?page=1`). It is not URL-decoded or otherwise interpreted.
struct ParsedHTTPRequest: Sendable {
    let method: String
    let path: String
    let headers: [(name: String, value: String)]
    let body: Data
}

// MARK: - Handler

/// Reverse-proxies a single HTTP/1.1 request from a TLS-terminated `NWConnection`
/// to the feedBack upstream server, then relays the response back.
///
/// One `HTTPProxyHandler` instance handles exactly one request/response cycle.
/// The connection is always closed when `handle(_:)` returns, whether or not
/// the request succeeded.
///
/// Upstream communication uses `URLSession`. `URLSession` de-chunks
/// `Transfer-Encoding: chunked` responses transparently (see PLAN.md Question H);
/// the handler does not attempt to preserve or re-emit raw chunk framing.
struct HTTPProxyHandler {
    /// Upper bound on a buffered request body (256 MiB). The body is held fully
    /// in memory before being forwarded upstream; this caps a runaway or
    /// mis-declared `Content-Length` so a single request cannot pin arbitrary
    /// memory on-device. A generous ceiling — it bounds abuse, not legitimate
    /// uploads. Shared by both request readers (this one and `ProxySession`'s
    /// routing reader) so the limit stays consistent.
    static let maxRequestBodyBytes = 256 * 1024 * 1024

    let upstreamBaseURL: URL

    /// Optional sink for non-fatal decode warnings — currently an OGG stem that
    /// truncated mid-stream and was silence-padded (see `OGGDecoder.StreamDecoder`).
    /// The stream is always completed cleanly first; this only reports that a
    /// dropout happened. Invoked off the main actor, so the receiver must hop to
    /// `@MainActor` for any UI update (mirrors the `NWConnection`/`URLSession`
    /// callback convention used elsewhere — see CLAUDE.md pitfall #3).
    let onDecodeWarning: (@Sendable (String) -> Void)?

    init(upstreamBaseURL: URL, onDecodeWarning: (@Sendable (String) -> Void)? = nil) {
        self.upstreamBaseURL = upstreamBaseURL
        self.onDecodeWarning = onDecodeWarning
    }

    /// Handle one HTTP request/response cycle on `connection`.
    ///
    /// Reads one HTTP/1.1 request, forwards it to `upstreamBaseURL`, and relays
    /// the response. Always cancels `connection` on return. On parse failure or
    /// upstream error, writes a best-effort HTTP error response (400 or 502) before
    /// closing.
    ///
    /// - Parameters:
    ///   - connection: An accepted, TLS-terminated `NWConnection` from `LocalHTTPSServer`.
    ///     Must not have been started yet — `handle` calls `connection.start()`.
    ///   - urlSession: The `URLSession` to use for the upstream request. Defaults to
    ///     `.shared`; inject a custom session in tests via a mock `URLProtocol`.
    func handle(_ connection: NWConnection, urlSession: URLSession = .shared) async {
        connection.start(queue: .global(qos: .userInitiated))
        defer { connection.cancel() }

        do {
            let rawRequest = try await readRawRequest(from: connection)
            try await processRequest(rawRequest, on: connection, urlSession: urlSession)
        } catch let error as HTTPProxyHandlerError {
            await writeErrorResponse(to: connection, status: error.httpStatus, message: error.localizedDescription)
        } catch {
            await writeErrorResponse(
                to: connection, status: 502,
                message: error.localizedDescription,
                urlErrorCode: (error as? URLError)?.code.rawValue
            )
        }
    }

    /// Handle one HTTP request/response cycle on a connection already started by
    /// the caller, with the raw request bytes already read for routing.
    ///
    /// Called from `ProxySession` after it reads the request to detect
    /// `Upgrade: websocket` before routing. The connection must already be started;
    /// this method does not call `connection.start()`. Always cancels `connection`
    /// on return, matching `handle(_:urlSession:)`'s per-connection lifecycle.
    func handle(_ connection: NWConnection, rawRequest: Data, urlSession: URLSession = .shared) async {
        defer { connection.cancel() }
        do {
            try await processRequest(rawRequest, on: connection, urlSession: urlSession)
        } catch let error as HTTPProxyHandlerError {
            await writeErrorResponse(to: connection, status: error.httpStatus, message: error.localizedDescription)
        } catch {
            await writeErrorResponse(
                to: connection, status: 502,
                message: error.localizedDescription,
                urlErrorCode: (error as? URLError)?.code.rawValue
            )
        }
    }

    private func processRequest(_ rawRequest: Data, on connection: NWConnection, urlSession: URLSession) async throws {
        let parsed = try HTTPProxyHandler.parseRequest(from: rawRequest)
        let urlRequest = try buildURLRequest(from: parsed)
        try await relayResponse(for: urlRequest, to: connection, urlSession: urlSession)
    }
}

// MARK: - Request reading and parsing

extension HTTPProxyHandler {

    /// Receive bytes from `connection` until the HTTP header block is complete,
    /// then read the body if `Content-Length` is present.
    private func readRawRequest(from connection: NWConnection) async throws -> Data {
        var buffer = Data()
        let headerTerminator = Data("\r\n\r\n".utf8)

        while !buffer.contains(headerTerminator) {
            let chunk = try await receiveChunk(from: connection)
            if chunk.isEmpty {
                break
            }
            buffer.append(chunk)
            // Guard against a client sending an enormous header block with no terminator.
            if buffer.count > 1_048_576 {
                throw HTTPProxyHandlerError.invalidRequest("Header block exceeds 1 MiB without terminator")
            }
        }

        guard let terminatorRange = buffer.range(of: headerTerminator) else {
            throw HTTPProxyHandlerError.invalidRequest("No \\r\\n\\r\\n header terminator found")
        }

        // Any bytes after the terminator that arrived in the same receive() call are
        // the beginning of the body — keep them in the buffer.
        let bodyStart = buffer[terminatorRange.upperBound...]
        let headerBlock = buffer[..<terminatorRange.lowerBound]

        // Parse Content-Length to know how many more body bytes to read.
        let headerString = String(data: headerBlock, encoding: .utf8) ?? ""
        let lines = headerString.components(separatedBy: "\r\n")
        let contentLength: Int = lines.dropFirst().compactMap { line -> Int? in
            let colonIdx = line.firstIndex(of: ":")
            guard let idx = colonIdx else { return nil }
            let name = line[..<idx].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
            guard name.lowercased() == "content-length" else { return nil }
            return Int(value)
        }.first ?? 0

        // Reject an oversized body before buffering any of it. The loop below is
        // bounded by contentLength, so capping the declared length here is what
        // prevents a runaway upload from pinning memory.
        guard contentLength <= HTTPProxyHandler.maxRequestBodyBytes else {
            throw HTTPProxyHandlerError.requestBodyTooLarge(limit: HTTPProxyHandler.maxRequestBodyBytes)
        }

        var body = Data(bodyStart)
        while body.count < contentLength {
            let chunk = try await receiveChunk(from: connection)
            if chunk.isEmpty { break }
            body.append(chunk)
        }

        // Reassemble headers + terminator + body as a single Data blob for parseRequest.
        var full = Data(headerBlock)
        full.append(headerTerminator)
        full.append(body)
        return full
    }

    /// Parse an HTTP/1.1 request from raw bytes.
    ///
    /// Exposed as `internal` (not `private`) so unit tests can call it directly
    /// with synthetic `Data` instead of requiring a real `NWConnection`.
    static func parseRequest(from data: Data) throws -> ParsedHTTPRequest {
        let headerTerminator = Data("\r\n\r\n".utf8)

        guard let terminatorRange = data.range(of: headerTerminator) else {
            throw HTTPProxyHandlerError.invalidRequest("No \\r\\n\\r\\n header terminator found")
        }

        let headerBlock = data[..<terminatorRange.lowerBound]
        let body = data[terminatorRange.upperBound...]

        guard let headerString = String(data: headerBlock, encoding: .utf8) else {
            throw HTTPProxyHandlerError.invalidRequest("Headers are not valid UTF-8")
        }

        var lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw HTTPProxyHandlerError.invalidRequest("Empty request")
        }
        lines.removeFirst()

        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            throw HTTPProxyHandlerError.invalidRequest("Malformed request line: \(requestLine)")
        }

        let method = String(parts[0])
        let path = String(parts[1])

        var headers: [(name: String, value: String)] = []
        for line in lines where !line.isEmpty {
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            headers.append((name: name, value: value))
        }

        // Honor Content-Length: the body slice already has the correct length since
        // readRawRequest read exactly contentLength bytes; here we just take what's present.
        return ParsedHTTPRequest(method: method, path: path, headers: headers, body: Data(body))
    }
}

// MARK: - URL request construction

extension HTTPProxyHandler {

    /// Build a `URLRequest` directed at the upstream feedBack server.
    ///
    /// Merges `request.path` (which may include a query string) onto `upstreamBaseURL`.
    /// Strips hop-by-hop headers; forwards everything else verbatim.
    ///
    /// Exposed as `internal` so unit tests can verify the header-stripping and
    /// URL-construction logic without a real network connection.
    func buildURLRequest(from request: ParsedHTTPRequest) throws -> URLRequest {
        guard var components = URLComponents(string: upstreamBaseURL.absoluteString) else {
            throw HTTPProxyHandlerError.upstreamURLConstruction(
                "Upstream base URL is not parseable: \(upstreamBaseURL)"
            )
        }

        // Parse the request-target. A plain path like "/foo" yields a valid
        // URLComponents with path="/foo" and nil query. A full-URL form (for
        // absolute-form requests, rare in a proxied context) is also handled.
        if let targetComponents = URLComponents(string: request.path) {
            components.path = targetComponents.path.isEmpty ? "/" : targetComponents.path
            components.query = targetComponents.query
        } else {
            // Fallback: treat the whole path as the percent-encoded path, no query.
            components.path = request.path
            components.query = nil
        }

        guard let url = components.url else {
            throw HTTPProxyHandlerError.upstreamURLConstruction(
                "Could not form URL from base \(upstreamBaseURL) and path \(request.path)"
            )
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method

        // Hop-by-hop headers must not be forwarded; URLSession sets Host automatically.
        let hopByHop: Set<String> = [
            "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
            "te", "trailers", "transfer-encoding", "upgrade", "host",
        ]

        for header in request.headers {
            guard !hopByHop.contains(header.name.lowercased()) else { continue }
            urlRequest.setValue(header.value, forHTTPHeaderField: header.name)
        }

        if !request.body.isEmpty {
            urlRequest.httpBody = request.body
        }

        return urlRequest
    }
}

// MARK: - Response relay

extension HTTPProxyHandler {

    /// Forward `request` to upstream and relay the response back over `connection`.
    ///
    /// Uses `URLSession.data(for:)` to load the full upstream body before writing
    /// any bytes to the client. This avoids the per-byte async overhead of
    /// `URLSession.bytes(for:)` (which was causing multi-second stalls on large OGG
    /// stem files). The trade-off is buffering the full body in memory; this is
    /// acceptable because WKWebView buffers audio anyway, and for the other response
    /// types this proxy handles (JSON, album art, static assets) the bodies are small.
    ///
    /// OGG audio is transcoded to WAV for WKWebView. The preferred path
    /// (`OGGDecoder.StreamDecoder`) decodes incrementally: it commits an exact
    /// `Content-Length` from the stream's up-front length, writes the WAV header,
    /// then pumps PCM blocks straight to the connection — so the full decoded PCM
    /// is never held in memory (see PLAN.md question O). If the stream's length
    /// can't be read up front it falls back to the whole-file `decodeToWAV`, and
    /// on any decode failure to serving the raw OGG body unchanged.
    ///
    /// `Content-Length` is always rewritten to `body.count` rather than forwarded
    /// verbatim, because `data(for:)` transparently decompresses gzip/br-encoded
    /// bodies, which makes the upstream `Content-Length` stale when the server uses
    /// content encoding. `Content-Encoding` is suppressed for the same reason.
    ///
    /// `Connection: close` is always appended. This proxy handles one request per
    /// NWConnection; without an explicit close signal the browser may attempt to
    /// pipeline a second request on the same connection before our `defer { cancel() }`
    /// fires, causing that request's bytes to land on a closing connection and be
    /// silently dropped.
    ///
    /// URLSession de-chunks `Transfer-Encoding: chunked` responses transparently
    /// (see PLAN.md Question H). `Transfer-Encoding` is never forwarded downstream.
    private func relayResponse(
        for request: URLRequest,
        to connection: NWConnection,
        urlSession: URLSession
    ) async throws {
        // OGG stems are transcoded to WAV (see below). stb_vorbis requires
        // the complete OGG bitstream — a partial range response cannot be
        // decoded. Strip Range so upstream returns a full 200 body.
        let pathIsOGG = request.url?.pathExtension.lowercased() == "ogg"
        let upstreamRequest: URLRequest
        if pathIsOGG {
            var r = request
            r.setValue(nil, forHTTPHeaderField: "Range")
            upstreamRequest = r
        } else {
            upstreamRequest = request
        }
        let (body, response) = try await urlSession.data(for: upstreamRequest)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        // Transcode OGG Vorbis → WAV for iOS WKWebView compatibility.
        // WKWebView does not support OGG Vorbis; stb_vorbis decodes to PCM
        // and we re-frame as WAV (RIFF/PCM), which iOS supports natively.
        let mimeIsOGG = ((httpResponse.allHeaderFields["Content-Type"] as? String) ?? "")
            .lowercased().contains("ogg")
        let isOGGAudio = pathIsOGG || mimeIsOGG

        // Preferred path: incremental decode. The decoded PCM is never fully
        // resident — the WAV header and exact Content-Length come from the
        // stream's up-front length, then PCM blocks are pumped one at a time.
        if isOGGAudio, let decoder = OGGDecoder.StreamDecoder(body) {
            let total = decoder.contentLength
            // Range/206 is only safe when we hold the WHOLE OGG. We strip the
            // client's upstream Range (so upstream returns a full body) ONLY for
            // `.ogg` paths; an OGG detected by MIME alone may have been fetched
            // as a partial Range response, so we must neither advertise nor serve
            // WAV byte ranges for it — transcode the full (possibly partial) body
            // and don't claim range support. `.ogg` paths (all our stems) get the
            // full O(1)-seek treatment.
            let canRange = pathIsOGG
            if canRange, let range = HTTPProxyHandler.parseByteRange(
                request.value(forHTTPHeaderField: "Range"), totalLength: total
            ) {
                // 206 + Content-Range over the virtual WAV (44-byte header +
                // linear PCM): stream only the requested slice, the decoder
                // seeking to the target sample instead of decoding from 0.
                let headerData = buildResponseHeader(
                    from: httpResponse,
                    overrideContentType: "audio/wav",
                    contentLength: range.end - range.start + 1,
                    statusOverride: 206,
                    contentRange: "bytes \(range.start)-\(range.end)/\(total)",
                    acceptRanges: true
                )
                try await send(data: headerData, to: connection)
                try await sendWavRange(decoder, from: range.start, to: range.end, on: connection)
            } else {
                // Full 200 — advertise Accept-Ranges only when we could actually
                // honour a follow-up range (a `.ogg` path we control end-to-end).
                let headerData = buildResponseHeader(
                    from: httpResponse,
                    overrideContentType: "audio/wav",
                    contentLength: total,
                    acceptRanges: canRange
                )
                try await send(data: headerData, to: connection)
                try await send(data: decoder.wavHeader, to: connection)
                while let chunk = decoder.nextChunk() {
                    try await send(data: chunk, to: connection)
                }
            }
            // The committed Content-Length has now been emitted (silence-padded if
            // the decode truncated). Report the dropout only after a clean
            // completion, so surfacing it never interferes with the response.
            if decoder.didTruncate {
                let name = request.url?.lastPathComponent ?? "an audio file"
                onDecodeWarning?("Audio dropout in \(name) — part of the file was corrupt and played as silence.")
            }
            return
        }

        // Fallback: whole-file decode when the stream length can't be read up
        // front, or raw passthrough on decode failure / oversized input
        // (serves unplayable audio rather than crashing).
        let overrideContentType: String?
        let finalBody: Data
        if isOGGAudio, let wav = OGGDecoder.decodeToWAV(body) {
            finalBody = wav
            overrideContentType = "audio/wav"
        } else {
            finalBody = body
            overrideContentType = nil
        }

        let headerData = buildResponseHeader(
            from: httpResponse,
            overrideContentType: overrideContentType,
            contentLength: finalBody.count
        )
        try await send(data: headerData, to: connection)

        // Relay the body in 64 KiB chunks. data(for:) has already buffered the full
        // response; chunking avoids passing a single very-large Data to NWConnection.
        var offset = finalBody.startIndex
        while offset < finalBody.endIndex {
            let chunkEnd = finalBody.index(
                offset,
                offsetBy: min(65536, finalBody.distance(from: offset, to: finalBody.endIndex))
            )
            try await send(data: finalBody[offset..<chunkEnd], to: connection)
            offset = chunkEnd
        }
    }

    /// Stream the bytes of the virtual WAV (44-byte header + linear PCM) over the
    /// inclusive byte range [start, end] to `connection`, decoding only the PCM
    /// the range needs. The decoder seeks to the first sample the range touches,
    /// so this never decodes the file from 0 and never materialises the whole PCM.
    private func sendWavRange(
        _ decoder: OGGDecoder.StreamDecoder,
        from start: Int, to end: Int,
        on connection: NWConnection
    ) async throws {
        // Header portion (bytes 0..<44), when the range reaches into it.
        if start < 44 {
            let hEnd = min(end + 1, 44)
            let header = decoder.wavHeader
            let lo = header.index(header.startIndex, offsetBy: start)
            let hi = header.index(header.startIndex, offsetBy: hEnd)
            try await send(data: header[lo..<hi], to: connection)
        }
        // PCM portion (virtual bytes >= 44).
        guard end >= 44 else { return }
        let pcmStart = max(start, 44) - 44                 // byte offset into PCM data
        var remaining = end - max(start, 44) + 1
        let blockAlign = max(1, decoder.channels * 2)
        decoder.seekToFrame(pcmStart / blockAlign)          // frame-align the seek
        var skip = pcmStart % blockAlign                    // sub-frame lead-in to drop
        while remaining > 0, let chunk = decoder.nextChunk() {
            var c = chunk
            if skip > 0 {
                let s = min(skip, c.count)
                c = c.dropFirst(s)
                skip -= s
                if c.isEmpty { continue }
            }
            if c.count > remaining { c = c.prefix(remaining) }
            try await send(data: c, to: connection)
            remaining -= c.count
        }
        // Pad if the decoder ended before the promised range (shouldn't happen —
        // Content-Length was committed from the up-front stream length). Send the
        // zero-fill in bounded chunks so a large shortfall can't balloon into one
        // huge allocation and undo the streaming/memory goals.
        if remaining > 0 {
            let padBlock = Data(count: min(remaining, 65536))
            while remaining > 0 {
                let n = min(remaining, padBlock.count)
                try await send(data: n == padBlock.count ? padBlock : padBlock.prefix(n), to: connection)
                remaining -= n
            }
        }
    }

    /// Parse a single HTTP byte-range request against a known total length.
    ///
    /// Returns the inclusive [start, end] byte range, or nil when the header is
    /// absent, malformed, multi-range, or unsatisfiable — in which case the
    /// caller serves the full 200 body. Supports `bytes=start-end`,
    /// `bytes=start-` (to EOF), and `bytes=-suffix` (final N bytes).
    static func parseByteRange(_ value: String?, totalLength: Int) -> (start: Int, end: Int)? {
        guard let value, totalLength > 0 else { return nil }
        let spec = value.trimmingCharacters(in: .whitespaces)
        guard spec.hasPrefix("bytes=") else { return nil }
        let body = spec.dropFirst("bytes=".count)
        guard body.firstIndex(of: ",") == nil else { return nil } // single range only
        guard let dash = body.firstIndex(of: "-") else { return nil }
        let startStr = body[body.startIndex..<dash].trimmingCharacters(in: .whitespaces)
        let endStr = body[body.index(after: dash)...].trimmingCharacters(in: .whitespaces)
        var start: Int
        var end: Int
        if startStr.isEmpty {
            guard let n = Int(endStr), n > 0 else { return nil } // suffix "bytes=-N"
            start = max(0, totalLength - n)
            end = totalLength - 1
        } else {
            guard let s = Int(startStr) else { return nil }
            start = s
            if endStr.isEmpty {
                end = totalLength - 1
            } else {
                guard let e = Int(endStr) else { return nil }
                end = min(e, totalLength - 1)
            }
        }
        guard start >= 0, start < totalLength, end >= start else { return nil }
        return (start, end)
    }

    /// Build the downstream HTTP/1.1 response header block from `httpResponse`.
    ///
    /// Headers suppressed and the reasons:
    /// - `transfer-encoding`: URLSession de-chunks; forwarding "Identity" misleads the client.
    /// - `content-encoding`: URLSession decompresses transparently; the upstream Content-Length
    ///   reflects the encoded size, not the body we actually relay.
    /// - `content-length`: rewritten to `contentLength` so the length is always accurate.
    /// - `connection`, `keep-alive`: hop-by-hop; replaced by our own Connection: close.
    /// - `content-type`: suppressed when `overrideContentType` is set (OGG→WAV) so we inject it.
    /// - `content-range` / `accept-ranges`: authored here for the WAV/range path; any
    ///   upstream copy is dropped so we control them.
    private func buildResponseHeader(
        from httpResponse: HTTPURLResponse,
        overrideContentType: String?,
        contentLength: Int,
        statusOverride: Int? = nil,
        contentRange: String? = nil,
        acceptRanges: Bool = false
    ) -> Data {
        var headerData = Data()
        let status = statusOverride ?? httpResponse.statusCode
        let statusText = HTTPURLResponse.localizedString(forStatusCode: status)
        headerData.append(Data("HTTP/1.1 \(status) \(statusText)\r\n".utf8))

        var suppressHeaders: Set<String> = [
            "transfer-encoding", "content-encoding", "content-length", "connection", "keep-alive",
        ]
        if overrideContentType != nil {
            suppressHeaders.insert("content-type")
            // Transcoding (OGG→WAV) replaces the byte space entirely, so ANY
            // upstream range metadata is meaningless and must never be forwarded
            // (a static origin advertising Accept-Ranges on the OGG would
            // otherwise tell the client the WAV supports byte ranges we don't
            // map). We author these ourselves below when applicable.
            suppressHeaders.insert("accept-ranges")
            suppressHeaders.insert("content-range")
        }

        for (rawKey, rawValue) in httpResponse.allHeaderFields {
            let key = "\(rawKey)"
            let value = "\(rawValue)"
            guard !suppressHeaders.contains(key.lowercased()) else { continue }
            headerData.append(Data("\(key): \(value)\r\n".utf8))
        }

        if let ct = overrideContentType {
            headerData.append(Data("Content-Type: \(ct)\r\n".utf8))
        }
        if acceptRanges {
            headerData.append(Data("Accept-Ranges: bytes\r\n".utf8))
        }
        if let cr = contentRange {
            headerData.append(Data("Content-Range: \(cr)\r\n".utf8))
        }
        headerData.append(Data("Content-Length: \(contentLength)\r\n".utf8))
        headerData.append(Data("Connection: close\r\n".utf8))
        headerData.append(Data("\r\n".utf8))
        return headerData
    }
}

// MARK: - NWConnection helpers

extension HTTPProxyHandler {

    /// Receive one chunk of data from `connection` (up to 64 KiB).
    ///
    /// Returns an empty `Data` on EOF (connection closed cleanly by the remote).
    private func receiveChunk(from connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
                data, _, isComplete, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    // isComplete == true with no data = clean EOF.
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    /// Write `data` to `connection`, waiting for the send to be processed.
    private func send(data: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    /// Write a minimal HTTP error response to `connection`.
    ///
    /// When `urlErrorCode` is provided it is emitted as `X-Proxy-Error-Code` so the
    /// WKWebView layer (`FeedbackNavigationDelegate.decidePolicyFor`) can classify the
    /// failure and show a friendly message instead of the raw 502 body.
    ///
    /// Errors here (e.g. the connection was already dropped) are silently swallowed —
    /// there is nothing to do if the error-response write itself fails.
    private func writeErrorResponse(
        to connection: NWConnection,
        status: Int,
        message: String,
        urlErrorCode: Int? = nil
    ) async {
        let body = Data(message.utf8)
        var response = Data()
        let statusText = HTTPURLResponse.localizedString(forStatusCode: status)
        response.append(Data("HTTP/1.1 \(status) \(statusText)\r\n".utf8))
        response.append(Data("Content-Type: text/plain; charset=utf-8\r\n".utf8))
        if let code = urlErrorCode {
            response.append(Data("X-Proxy-Error-Code: \(code)\r\n".utf8))
        }
        response.append(Data("Content-Length: \(body.count)\r\n".utf8))
        response.append(Data("Connection: close\r\n".utf8))
        response.append(Data("\r\n".utf8))
        response.append(body)
        try? await send(data: response, to: connection)
    }
}

// MARK: - Data helper

private extension Data {
    /// Returns true if the receiver contains `sequence` as a contiguous subsequence.
    func contains(_ sequence: Data) -> Bool {
        range(of: sequence) != nil
    }
}

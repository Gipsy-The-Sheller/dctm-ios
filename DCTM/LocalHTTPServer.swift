import Foundation
import Network

/// Minimal loopback-only HTTP/1.1 server used to serve the bundled/hot-updated
/// DCTM static site to WKWebView from a stable, secure-context origin.
/// Only GET and HEAD are implemented; every response closes the connection.
final class LocalHTTPServer {
    typealias FileResolver = (String) -> URL?

    private let queue = DispatchQueue(label: "org.gipsythesheller.dctm.local-http", qos: .userInitiated)
    private let resolveFile: FileResolver
    private var listener: NWListener?
    private var started = false

    private(set) var port: UInt16 = 0
    var onReady: ((UInt16) -> Void)?
    var onFailure: ((String) -> Void)?

    init(resolveFile: @escaping FileResolver) {
        self.resolveFile = resolveFile
    }

    deinit {
        stop()
    }

    func start(port requestedPort: UInt16) {
        stop()
        started = true
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let endpointPort = NWEndpoint.Port(rawValue: requestedPort) ?? .any
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: endpointPort)
            let newListener = try NWListener(using: params)
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    let assigned = newListener?.port?.rawValue ?? requestedPort
                    self.port = assigned
                    DispatchQueue.main.async { self.onReady?(assigned) }
                case .failed(let error):
                    DispatchQueue.main.async { self.onFailure?(error.localizedDescription) }
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener = newListener
            newListener.start(queue: queue)
        } catch {
            DispatchQueue.main.async { [weak self] in
                self?.onFailure?(error.localizedDescription)
            }
        }
    }

    func stop() {
        started = false
        listener?.cancel()
        listener = nil
    }

    // MARK: - Connection handling

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        readRequest(connection, buffer: Data())
    }

    private func readRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                connection.cancel()
                return
            }
            var next = buffer
            if let data = data, !data.isEmpty {
                next.append(data)
            }
            if let headerEnd = next.range(of: Data("\r\n\r\n".utf8)) {
                let head = next.subdata(in: 0..<headerEnd.lowerBound)
                self.respond(connection, requestHead: head)
                return
            }
            if next.count > 64 * 1024 {
                self.sendSimple(connection, status: "431 Request Header Fields Too Large", body: Data("Request header too large".utf8))
                return
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.readRequest(connection, buffer: next)
        }
    }

    private func respond(_ connection: NWConnection, requestHead: Data) {
        guard let text = String(data: requestHead, encoding: .utf8),
              let requestLine = text.components(separatedBy: "\r\n").first else {
            sendSimple(connection, status: "400 Bad Request", body: Data("Bad Request".utf8))
            return
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            sendSimple(connection, status: "400 Bad Request", body: Data("Bad Request".utf8))
            return
        }
        let method = String(parts[0]).uppercased()
        guard method == "GET" || method == "HEAD" else {
            sendSimple(connection, status: "405 Method Not Allowed", body: Data("Method Not Allowed".utf8))
            return
        }

        var target = String(parts[1])
        if let q = target.firstIndex(of: "?") {
            target = String(target[..<q])
        }
        if let h = target.firstIndex(of: "#") {
            target = String(target[..<h])
        }
        while target.hasPrefix("/") {
            target.removeFirst()
        }
        let decoded = target.removingPercentEncoding ?? target
        if decoded.contains("..") || decoded.contains("\\") || decoded.contains("\0") ||
            decoded.hasPrefix("/") || decoded.contains("//") {
            sendSimple(connection, status: "400 Bad Request", body: Data("Bad Request".utf8))
            return
        }

        var path = decoded
        if path.isEmpty || path.hasSuffix("/") {
            path += "index.html"
        }

        guard let fileURL = resolveFile(path),
              let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]) else {
            sendSimple(connection, status: "404 Not Found", body: Data("Not Found".utf8))
            return
        }
        let headOnly = method == "HEAD"
        send(connection, status: "200 OK", contentType: Self.mimeType(for: path), body: headOnly ? Data() : data, contentLength: data.count, headOnly: headOnly)
    }

    private func sendSimple(_ connection: NWConnection, status: String, body: Data) {
        send(connection, status: status, contentType: "text/plain; charset=utf-8", body: body, contentLength: body.count, headOnly: false)
    }

    private func send(_ connection: NWConnection, status: String, contentType: String, body: Data, contentLength: Int, headOnly: Bool) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(contentLength)\r\n"
        header += "Cache-Control: no-cache\r\n"
        header += "X-Content-Type-Options: nosniff\r\n"
        header += "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        if !headOnly {
            payload.append(body)
        }
        connection.send(content: payload, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func mimeType(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "jsonl": return "application/x-ndjson; charset=utf-8"
        case "svg": return "image/svg+xml; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "ico": return "image/x-icon"
        case "wasm": return "application/wasm"
        case "pdf": return "application/pdf"
        case "xml": return "application/xml; charset=utf-8"
        case "txt": return "text/plain; charset=utf-8"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "map": return "application/json; charset=utf-8"
        default: return "application/octet-stream"
        }
    }
}

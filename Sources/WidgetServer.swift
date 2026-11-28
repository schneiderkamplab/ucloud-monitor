import Foundation
import os

// MARK: - Loopback snapshot server
//
// The widget extension is sandboxed (WidgetKit refuses unsandboxed appexes)
// and, on current macOS, a profile-less build can share NOTHING with the
// host by file: app-group and temporary-exception entitlements are stripped
// without a provisioning profile, other apps' containers reject even reads,
// and ~/Library/Preferences is sandboxed off. What the sandbox DOES allow,
// with the unrestricted `com.apple.security.network.client` entitlement, is
// outbound HTTP. So the host serves the snapshot it already writes to disk,
// and the widget extension fetches it over 127.0.0.1 when WidgetKit builds
// a timeline (see SnapshotStore.loadFromApp in WidgetSnapshot.swift).

enum WidgetSnapshotServer {
    /// Fixed loopback ports; the appex probes them in the same order. The
    /// span lets a dev instance coexist with the real app (it takes the next
    /// port) instead of fighting over one socket.
    static let ports = [47801, 47802, 47803, 47804, 47805]

    private static let logger = Logger(subsystem: "dk.ucloud.monitor", category: "widget-server")
    private static let queue = DispatchQueue(label: "dk.ucloud.monitor.widget-server", qos: .utility)
    private static var started = false

    /// Called with (projectId, jobId, size, tab) when a widget reports its
    /// Edit-Widget choice or a tapped chart pill (nil = unset). Set by
    /// MonitorModel.
    static var configHandler: ((String?, String?, String?, String?) -> Void)?

    static func start(enabled: Bool) {
        guard enabled, !started else { return }
        started = true
        queue.async {
            // Tries each port in turn; the first successful bind blocks
            // forever in its accept loop, the taken ones return false and
            // move us to the next port.
            for port in ports {
                _ = listen(port: port)
            }
        }
    }

    /// Binds one port and serves it until the process dies. Returns false if
    /// the port was taken (caller tries the next one).
    private static func listen(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let bound = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketPointer in
                bind(fd, socketPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 8) == 0 else {
            close(fd)
            return false
        }
        logger.info("widget-server listening on 127.0.0.1:\(port)")

        while true {
            var client = sockaddr()
            var length = socklen_t(MemoryLayout<sockaddr>.size)
            let connection = accept(fd, &client, &length)
            guard connection >= 0 else { break } // listener shut down / error
            serve(connection: connection, port: port)
            close(connection)
        }
        close(fd)
        return false
    }

    private static func serve(connection: Int32, port: Int) {
        // Don't hang on clients that connect but never send.
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var buffer = [UInt8](repeating: 0, count: 4096)
        var received = 0
        while received < buffer.count {
            let n = buffer.withUnsafeMutableBytes { raw in
                recv(connection, raw.baseAddress!.advanced(by: received), raw.count - received, 0)
            }
            guard n > 0 else { return }
            received += n
            if hasHeaderTerminator(buffer, upTo: received) { break }
        }
        let head = String(decoding: buffer[..<received], as: UTF8.self)
        let requestLine = head.split(separator: "\r\n").first ?? ""
        let requestTarget = requestLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        // Split "/path?query" — job/project ids are UUIDs and numerals, so
        // no percent-decoding beyond the standard helper is needed.
        let path = String(requestTarget.split(separator: "?", maxSplits: 1).first ?? "")
        var query: [String: String] = [:]
        if let question = requestTarget.firstIndex(of: "?") {
            for pair in requestTarget[requestTarget.index(after: question)...].split(separator: "&") {
                let key = pair.split(separator: "=", maxSplits: 1).first.map(String.init) ?? ""
                let value = pair.split(separator: "=", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
                query[key.removingPercentEncoding ?? key] = value.removingPercentEncoding ?? value
            }
        }

        switch path {
        case "/ucloud-widget/snapshot":
            guard let data = try? Data(contentsOf: SnapshotStore.url) else {
                respond(connection: connection, status: "503 Service Unavailable", type: "text/plain", body: Data("no snapshot".utf8))
                return
            }
            logger.info("served snapshot (\(data.count) B) on port \(port)")
            respond(connection: connection, status: "200 OK", type: "application/json", body: data)
        case "/ucloud-widget/options":
            guard let data = try? Data(contentsOf: SnapshotStore.optionsURL) else {
                respond(connection: connection, status: "503 Service Unavailable", type: "text/plain", body: Data("no options".utf8))
                return
            }
            logger.info("served options (\(data.count) B) on port \(port)")
            respond(connection: connection, status: "200 OK", type: "application/json", body: data)
        case "/ucloud-widget/config":
            // The extension reports what its Edit Widget chose (job/project)
            // and which chart pill was tapped (size/tab); empty values mean
            // "follow the app again".
            // NOTE: not queue.async — the accept loop runs on that queue and
            // never yields, anything enqueued there would starve forever.
            let handler = configHandler
            let project = query["project"]
            let job = query["job"]
            let size = query["size"]
            let tab = query["tab"]
            DispatchQueue.global(qos: .utility).async {
                handler?(project?.isEmpty == true ? nil : project,
                         job?.isEmpty == true ? nil : job,
                         size?.isEmpty == true ? nil : size,
                         tab?.isEmpty == true ? nil : tab)
            }
            respond(connection: connection, status: "204 No Content", type: "text/plain", body: Data())
        case "/ucloud-widget/ping":
            respond(connection: connection, status: "200 OK", type: "text/plain", body: Data("ucloud-monitor".utf8))
        default:
            respond(connection: connection, status: "404 Not Found", type: "text/plain", body: Data())
        }
    }

    private static func respond(connection: Int32, status: String, type: String, body: Data) {
        var response = Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(body)
        response.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = send(connection, raw.baseAddress! + sent, raw.count - sent, 0)
                guard n > 0 else { return }
                sent += n
            }
        }
    }
}

private func hasHeaderTerminator(_ bytes: [UInt8], upTo: Int) -> Bool {
    guard upTo >= 4 else { return false }
    for index in 0...(upTo - 4) where bytes[index] == 0x0D && bytes[index + 1] == 0x0A
        && bytes[index + 2] == 0x0D && bytes[index + 3] == 0x0A {
        return true
    }
    return false
}

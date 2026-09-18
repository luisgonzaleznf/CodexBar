#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import CodexBarCore

/// Runs the production NaN Builders wire client — a real URLSession with the redirect-refusing delegate
/// and no cookie storage — against a loopback server that records every request it receives. Unlike the
/// transport stubs, this exercises URLSession's own redirect and cookie handling.
struct NanBuildersWireTransportLoopbackTests {
    @Test(arguments: ["/login", "/api/billing", "http://127.0.0.1:9/elsewhere"])
    func `the wire client surfaces redirects instead of following them`(location: String) async throws {
        let server = try LoopbackRecordingServer { path in
            path == "/api/usage/quota"
                ? "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                : "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
        }
        defer { server.stop() }
        var request = URLRequest(url: server.url(path: "/api/usage/quota"))
        request.setValue("nan_session=loopback", forHTTPHeaderField: "Cookie")
        request.timeoutInterval = 5

        let response = try await NanBuildersSessionTransport.wireTransport.response(for: request)

        #expect(response.statusCode == 302)
        #expect(response.response.value(forHTTPHeaderField: "Location") == location)
        let received = server.requests()
        #expect(received.map(\.path) == ["/api/usage/quota"])
        #expect(received.first?.headers["cookie"] == "nan_session=loopback")
    }

    /// The loopback server speaks plain HTTP, which the shared guard already refuses to follow; this pins
    /// the case only `refusesAllRedirects` covers — a same-origin HTTPS redirect.
    @Test(arguments: [
        "https://cloud-api.nan.builders/api/billing",
        "https://cloud-api.nan.builders/login",
        "https://cloud.nan.builders/login",
        "http://cloud-api.nan.builders/api/usage/quota",
    ])
    func `the wire session refuses every redirect including same origin HTTPS`(destination: String) async throws {
        let session = NanBuildersSessionTransport.wireSession
        let delegate = try #require(session.delegate as? ProviderHTTPRedirectGuardDelegate)
        let origin = try #require(URL(string: "https://cloud-api.nan.builders/api/usage/quota"))
        let target = try #require(URL(string: destination))
        let response = try #require(HTTPURLResponse(
            url: origin,
            statusCode: 302,
            httpVersion: nil,
            headerFields: ["Location": destination]))
        let task = session.dataTask(with: origin)
        defer { task.cancel() }

        let redirected: URLRequest? = await withCheckedContinuation { continuation in
            delegate.urlSession(
                session,
                task: task,
                willPerformHTTPRedirection: response,
                newRequest: URLRequest(url: target),
                completionHandler: { continuation.resume(returning: $0) })
        }

        #expect(redirected == nil)
        #expect(session.configuration.httpCookieStorage == nil)
        #expect(session.configuration.httpShouldSetCookies == false)
        #expect(session.configuration.urlCache == nil)
    }

    @Test
    func `the shared guard alone would follow a same origin HTTPS redirect`() throws {
        let origin = try #require(URL(string: "https://cloud-api.nan.builders/api/usage/quota"))
        let redirect = try URLRequest(url: #require(URL(string: "https://cloud-api.nan.builders/login")))

        #expect(ProviderHTTPRedirectGuardDelegate.guardedRedirectRequest(
            originalURL: origin,
            redirectRequest: redirect) != nil)
    }

    @Test
    func `the wire client neither stores nor replays server cookies`() async throws {
        let server = try LoopbackRecordingServer { _ in
            "HTTP/1.1 200 OK\r\nSet-Cookie: injected=1; Path=/\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
        }
        defer { server.stop() }
        var first = URLRequest(url: server.url(path: "/api/usage/quota"))
        first.setValue("nan_session=loopback", forHTTPHeaderField: "Cookie")
        first.timeoutInterval = 5
        var second = URLRequest(url: server.url(path: "/api/billing"))
        second.timeoutInterval = 5

        _ = try await NanBuildersSessionTransport.wireTransport.response(for: first)
        _ = try await NanBuildersSessionTransport.wireTransport.response(for: second)

        let received = server.requests()
        #expect(received.map(\.path) == ["/api/usage/quota", "/api/billing"])
        #expect(received.first?.headers["cookie"] == "nan_session=loopback")
        #expect(received.last?.headers["cookie"] == nil)
    }
}

/// Minimal HTTP/1.1 loopback server: one request per connection, recorded before the canned reply.
private final class LoopbackRecordingServer: @unchecked Sendable {
    struct Request {
        let path: String
        let headers: [String: String]
    }

    let port: UInt16
    private let socket: Int32
    private let respond: @Sendable (String) -> String
    private let lock = NSLock()
    private var recorded: [Request] = []

    init(respond: @escaping @Sendable (String) -> String) throws {
        self.respond = respond
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw URLError(.cannotConnectToHost) }
        var reuse: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(socket, 8) == 0 else {
            close(socket)
            throw URLError(.cannotConnectToHost)
        }
        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        self.socket = socket
        self.port = UInt16(bigEndian: assigned.sin_port)
        Thread.detachNewThread { [self] in self.acceptLoop() }
    }

    func url(path: String) -> URL {
        URL(string: "http://127.0.0.1:\(self.port)\(path)")!
    }

    func requests() -> [Request] {
        self.lock.withLock { self.recorded }
    }

    func stop() {
        shutdown(self.socket, SHUT_RDWR)
        close(self.socket)
    }

    private func acceptLoop() {
        while true {
            let client = accept(self.socket, nil, nil)
            guard client >= 0 else { return }
            self.handle(client)
            close(client)
        }
    }

    private func handle(_ client: Int32) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.range(of: Data("\r\n\r\n".utf8)) == nil, data.count < 65536 {
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        let text = String(bytes: data, encoding: .utf8) ?? ""
        let lines = text.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        let path = parts.count > 1 ? String(parts[1]) : ""
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let name = line[..<separator].lowercased()
            headers[name] = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
        }
        self.lock.withLock { self.recorded.append(Request(path: path, headers: headers)) }
        let reply = Array(self.respond(path).utf8)
        _ = reply.withUnsafeBytes { write(client, $0.baseAddress, reply.count) }
    }
}
#endif

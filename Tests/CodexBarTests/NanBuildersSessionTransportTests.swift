import Foundation
import Testing
@testable import CodexBarCore

/// The native credential boundary under the bundled script: origin lock, per-request cookie selection,
/// script-supplied Cookie replacement, and redirect reporting. The stub stands in for the wire client and
/// records exactly what would be handed to URLSession.
struct NanBuildersSessionTransportTests {
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []

        func append(_ line: String) {
            self.lock.withLock { self.stored.append(line) }
        }

        var all: [String] {
            self.lock.withLock { self.stored }
        }
    }

    private static let now = Date(timeIntervalSince1970: 1_788_998_400)
    private static let quotaURL = URL(string: "https://cloud-api.nan.builders/api/usage/quota")!
    private static let billingURL = URL(string: "https://cloud-api.nan.builders/api/billing")!

    @Test(arguments: [
        "https://cloud-api.helmcode.com/api/usage/quota",
        "http://cloud-api.nan.builders/api/usage/quota",
        "https://cloud-api.nan.builders:8443/api/usage/quota",
        "https://user:pass@cloud-api.nan.builders/api/usage/quota",
        "https://cloud.nan.builders/api/usage/quota",
        "https://cloud-api.nan.builders.evil.example/api/usage/quota",
    ])
    func `requests outside the API origin are refused before any I/O`(raw: String) async throws {
        let stub = Self.okStub()
        let lines = Lines()
        let transport = NanBuildersSessionTransport(
            credential: .header("nan_session=value"),
            base: stub,
            now: { Self.now },
            verbose: lines.append)

        await #expect(throws: NanBuildersSessionTransport.BoundaryError.outsideAPIOrigin) {
            _ = try await transport.data(for: URLRequest(url: #require(URL(string: raw))))
        }
        #expect(await stub.requests().isEmpty)
        #expect(lines.all == ["nanbuilders: refused request outside cloud-api.nan.builders"])
    }

    @Test
    func `cookie records are filtered per request path and expiry`() async throws {
        let stub = Self.okStub()
        let lines = Lines()
        let transport = NanBuildersSessionTransport(
            credential: .cookies(Self.cookies([
                ("nan_session", "root-value", "/", nil),
                ("usage_only", "usage-value", "/api/usage", nil),
                ("billing_only", "billing-value", "/api/billing", nil),
                ("stale", "stale-value", "/", Self.now.addingTimeInterval(-60)),
            ])),
            base: stub,
            now: { Self.now },
            verbose: lines.append)

        _ = try await transport.data(for: URLRequest(url: Self.quotaURL))
        _ = try await transport.data(for: URLRequest(url: Self.billingURL))

        let sent = await stub.requests().map { $0.value(forHTTPHeaderField: "Cookie") }
        #expect(sent == [
            "usage_only=usage-value; nan_session=root-value",
            "billing_only=billing-value; nan_session=root-value",
        ])
        #expect(lines.all == [
            "nanbuilders: GET cloud-api.nan.builders/api/usage/quota cookies=[usage_only, nan_session] " +
                "excluded-expired=[stale] excluded-path=[billing_only] excluded-host=[]",
            "nanbuilders: GET cloud-api.nan.builders/api/billing cookies=[billing_only, nan_session] " +
                "excluded-expired=[stale] excluded-path=[usage_only] excluded-host=[]",
        ])
        #expect(!lines.all.joined().contains("value"))
    }

    @Test
    func `cookies for another site never reach the API origin`() async throws {
        let stub = Self.okStub()
        let lines = Lines()
        let transport = NanBuildersSessionTransport(
            credential: .cookies(Self.cookies([
                ("nan_session", "nan-value", "/", nil),
            ]) + Self.cookies([("session", "helmcode-value", "/", nil)], domain: ".helmcode.com")),
            base: stub,
            now: { Self.now },
            verbose: lines.append)

        _ = try await transport.data(for: URLRequest(url: Self.quotaURL))

        #expect(await stub.requests().first?.value(forHTTPHeaderField: "Cookie") == "nan_session=nan-value")
        #expect(lines.all == [
            "nanbuilders: GET cloud-api.nan.builders/api/usage/quota cookies=[nan_session] " +
                "excluded-expired=[] excluded-path=[] excluded-host=[session]",
        ])
    }

    @Test
    func `a request with no applicable cookie is not sent`() async throws {
        let stub = Self.okStub()
        let lines = Lines()
        let transport = NanBuildersSessionTransport(
            credential: .cookies(Self.cookies([("usage_only", "usage-value", "/api/usage", nil)])),
            base: stub,
            now: { Self.now },
            verbose: lines.append)

        #expect(transport.hasCredential(for: Self.quotaURL))
        #expect(!transport.hasCredential(for: Self.billingURL))
        await #expect(throws: NanBuildersSessionTransport.BoundaryError.noCookieForRequest("/api/billing")) {
            _ = try await transport.data(for: URLRequest(url: Self.billingURL))
        }
        #expect(await stub.requests().isEmpty)
        #expect(lines.all.last == "nanbuilders: GET cloud-api.nan.builders/api/billing not sent (no cookie applies)")
    }

    @Test
    func `the transport replaces any cookie the script supplies`() async throws {
        let stub = Self.okStub()
        let transport = NanBuildersSessionTransport(
            credential: .header("Cookie: nan_session=pasted"),
            base: stub,
            now: { Self.now })
        var request = URLRequest(url: Self.quotaURL)
        request.setValue("injected=1", forHTTPHeaderField: "Cookie")

        _ = try await transport.data(for: request)

        #expect(await stub.requests().first?.value(forHTTPHeaderField: "Cookie") == "nan_session=pasted")
    }

    @Test
    func `header credentials are logged without their value`() async throws {
        let lines = Lines()
        let transport = NanBuildersSessionTransport(
            credential: .header("nan_session=secret-value"),
            base: Self.okStub(),
            now: { Self.now },
            verbose: lines.append)

        _ = try await transport.data(for: URLRequest(url: Self.quotaURL))

        #expect(lines.all == ["nanbuilders: GET cloud-api.nan.builders/api/usage/quota credential=header"])
    }

    @Test
    func `redirects surface to the script and are reported`() async throws {
        let stub = ProviderHTTPTransportStub { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: nil,
                headerFields: ["Location": "https://cloud.nan.builders/login?next=/dashboard"]))
            return (Data(), response)
        }
        let lines = Lines()
        let transport = NanBuildersSessionTransport(
            credential: .header("nan_session=value"),
            base: stub,
            now: { Self.now },
            verbose: lines.append)

        let (_, response) = try await transport.data(for: URLRequest(url: Self.quotaURL))

        #expect((response as? HTTPURLResponse)?.statusCode == 302)
        #expect(await stub.requests().count == 1)
        #expect(lines.all.last == "nanbuilders: redirect refused cloud-api.nan.builders/api/usage/quota -> " +
            "cloud.nan.builders/login")
    }

    // MARK: - Helpers

    private static func okStub() -> ProviderHTTPTransportStub {
        ProviderHTTPTransportStub { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data("{}".utf8), response)
        }
    }

    private static func cookies(
        _ specs: [(name: String, value: String, path: String, expires: Date?)],
        domain: String = ".nan.builders") -> [HTTPCookie]
    {
        specs.compactMap { spec in
            NanBuildersCachedCookie(
                name: spec.name,
                value: spec.value,
                domain: domain,
                path: spec.path,
                expires: spec.expires ?? Self.now.addingTimeInterval(86400),
                isSecure: true,
                isHTTPOnly: true).makeHTTPCookie()
        }
    }
}

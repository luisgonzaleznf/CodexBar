#if os(macOS)
import Foundation
import Testing
@testable import CodexBarCore

/// Opt-in live proof against the real NaN Builders dashboard API; skipped unless
/// `CODEXBAR_NANBUILDERS_LIVE_PROOF_DIR` is set, so it never runs in CI or `make test`. It reads the signed-in Chrome
/// session through the production importer (a Chrome Safe Storage prompt may appear), then drives the production
/// strategy and wire client — no transport override — and writes the boundary trace, cookie names only, to
/// `<dir>/trace.txt`. Cached sessions use the isolated test cache store, never the real cookie cache item.
@Suite(.serialized)
struct NanBuildersLiveProofTests {
    private static let proofDirectory = ProcessInfo.processInfo.environment["CODEXBAR_NANBUILDERS_LIVE_PROOF_DIR"]

    final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []

        func append(_ line: String) {
            self.lock.withLock { self.lines.append(line) }
        }

        var all: [String] {
            self.lock.withLock { self.lines }
        }
    }

    @Test(.enabled(if: Self.proofDirectory != nil))
    func `live boundary proof against the NaN Builders API`() async throws {
        let directory = try URL(fileURLWithPath: #require(Self.proofDirectory), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let trace = Trace()
        let sink: @Sendable (String) -> Void = { trace.append($0) }
        KeychainCacheStore.setTestStoreForTesting(true)
        CookieHeaderCache.clearAllScopes(provider: .nanbuilders)
        defer {
            CookieHeaderCache.clearAllScopes(provider: .nanbuilders)
            KeychainCacheStore.setTestStoreForTesting(false)
        }
        var secrets: [String] = []

        // 1. User-initiated app refresh: production Chrome import, validated against the real API, then cached.
        trace.append("# 1. user-initiated app refresh (empty cache): Chrome import -> validate -> cache")
        let imported = try await ProviderInteractionContext.$current.withValue(.userInitiated) {
            try await Self.fetch(runtime: .app, sink: sink)
        }
        trace.append("result: \(Self.summary(imported))")
        let cached = try #require(Self.cachedSession())
        secrets += cached.cookies.map(\.value)

        // 2. CLI refresh: the cached records are replayed; the browser is never read.
        trace.append("# 2. CLI refresh: cached records replayed, no browser read")
        let unexpectedImport: @Sendable () -> [NanBuildersCookieImporter.SessionInfo] = {
            trace.append("UNEXPECTED browser read")
            return []
        }
        let replayed = try await NanBuildersWebFetchStrategy.$sessionImporterOverrideForTesting
            .withValue(unexpectedImport) {
                try await Self.fetch(runtime: .cli, sink: sink)
            }
        trace.append("result: \(Self.summary(replayed))")

        // 3. The real session plus probe records: path-scoped, expired, and another site's cookie.
        trace.append("# 3. cached session + probe records (path-scoped, expired, other site)")
        let now = Date()
        let probes = [
            Self.probe("probe_usage_path", path: "/api/usage", expires: now.addingTimeInterval(3600)),
            Self.probe("probe_billing_path", path: "/api/billing", expires: now.addingTimeInterval(3600)),
            Self.probe("probe_expired", path: "/", expires: now.addingTimeInterval(-3600)),
            Self.probe("probe_other_site", domain: ".helmcode.com", path: "/", expires: now.addingTimeInterval(3600)),
        ]
        secrets += probes.map(\.value)
        Self.store(NanBuildersCachedSession(cookies: cached.cookies + probes))
        let scoped = try await Self.fetch(runtime: .cli, sink: sink)
        trace.append("result: \(Self.summary(scoped))")

        // 4. A rejected cached session is evicted, and the next refresh has nothing to replay.
        trace.append("# 4. rejected cached session: evicted, then never replayed")
        let revoked = Self.probe(cached.cookies[0].name, path: "/", expires: now.addingTimeInterval(3600))
        secrets.append(revoked.value)
        Self.store(NanBuildersCachedSession(cookies: [revoked]))
        do {
            _ = try await Self.fetch(runtime: .cli, sink: sink)
            Issue.record("A revoked session must be rejected")
        } catch {
            trace.append("result: \(error.localizedDescription)")
        }
        trace.append("cache after rejection: \(Self.cachedSession() == nil ? "empty" : "STILL PRESENT")")
        do {
            _ = try await Self.fetch(runtime: .cli, sink: sink)
            Issue.record("Nothing is left to replay")
        } catch {
            trace.append("next refresh: \(error.localizedDescription)")
        }

        // 5. Redirects on a real HTTPS origin: the wire client surfaces a same-origin redirect instead of following
        // it, and the session transport refuses any origin other than the NaN Builders API before I/O.
        trace.append("# 5. real HTTPS same-origin redirect (httpbin.org), dummy cookie only")
        let redirectURL = try #require(URL(string: "https://httpbin.org/redirect-to?url=%2Fcookies"))
        var redirectRequest = URLRequest(url: redirectURL)
        redirectRequest.setValue("probe=1", forHTTPHeaderField: "Cookie")
        redirectRequest.timeoutInterval = 15
        let redirect = try await NanBuildersSessionTransport.wireTransport.response(for: redirectRequest)
        trace.append(
            "wire GET httpbin.org/redirect-to -> HTTP \(redirect.statusCode) " +
                "Location=\(redirect.response.value(forHTTPHeaderField: "Location") ?? "-") (not followed)")
        do {
            _ = try await NanBuildersSessionTransport(credential: .header("probe=1"), verbose: sink)
                .data(for: redirectRequest)
        } catch {
            trace.append("session transport: \(error.localizedDescription)")
        }

        let text = trace.all.joined(separator: "\n") + "\n"
        for secret in secrets where !secret.isEmpty {
            #expect(!text.contains(secret), "The trace must never contain a cookie value")
        }
        try text.write(to: directory.appendingPathComponent("trace.txt"), atomically: true, encoding: .utf8)
        #expect(imported.usage.primary != nil)
        #expect(replayed.usage.primary != nil)
        #expect(scoped.usage.primary != nil)
        #expect(redirect.statusCode == 302)
        #expect(!trace.all.contains("UNEXPECTED browser read"))
    }

    private static func fetch(
        runtime: ProviderRuntime,
        sink: @escaping @Sendable (String) -> Void) async throws -> ProviderFetchResult
    {
        let browserDetection = BrowserDetection(cacheTTL: 0)
        let context = ProviderFetchContext(
            runtime: runtime,
            sourceMode: .web,
            includeCredits: false,
            includeOptionalUsage: false,
            webTimeout: 15,
            webDebugDumpHTML: false,
            verbose: false,
            env: [:],
            settings: ProviderSettingsSnapshot.make(nanbuilders: .init(cookieSource: .auto, manualCookieHeader: nil)),
            fetcher: UsageFetcher(),
            claudeFetcher: ClaudeUsageFetcher(browserDetection: browserDetection),
            browserDetection: browserDetection)
        return try await NanBuildersWebFetchStrategy.$verboseSinkForTesting.withValue(sink) {
            try await NanBuildersWebFetchStrategy().fetch(context)
        }
    }

    private static func summary(_ result: ProviderFetchResult) -> String {
        let windows = (result.usage.primary.map { [$0] } ?? []) + (result.usage.extraRateWindows ?? []).map(\.window)
        return "source=\(result.sourceLabel) windows=\(windows.count) primary=" +
            (result.usage.primary?.resetDescription ?? "-")
    }

    private static func probe(
        _ name: String,
        domain: String = ".nan.builders",
        path: String,
        expires: Date) -> NanBuildersCachedCookie
    {
        NanBuildersCachedCookie(
            name: name,
            value: "probe-\(UUID().uuidString)",
            domain: domain,
            path: path,
            expires: expires,
            isSecure: true,
            isHTTPOnly: true)
    }

    private static func store(_ session: NanBuildersCachedSession) {
        CookieHeaderCache.store(
            provider: .nanbuilders,
            scope: NanBuildersWebFetchStrategy.cacheScope,
            cookieHeader: session.encodedForStorage() ?? "",
            sourceLabel: "live proof")
    }

    private static func cachedSession() -> NanBuildersCachedSession? {
        CookieHeaderCache.load(provider: .nanbuilders, scope: NanBuildersWebFetchStrategy.cacheScope)
            .flatMap { NanBuildersCachedSession.decode($0.cookieHeader) }
    }
}
#endif

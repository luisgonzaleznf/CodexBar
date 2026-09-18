import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import CodexBarCore

/// Behavior of the bundled `nanbuilders` script on every engine: quota parsing and projection, premium
/// entitlement, window validation, and status classification. The native session transport is covered
/// separately; here the script runs against a plain transport and never sees a cookie.
struct NanBuildersPluginTests {
    #if canImport(JavaScriptCore)
    static let engines: [ProviderPluginEngineKind] = [.quickJS, .javaScriptCore]
    #else
    static let engines: [ProviderPluginEngineKind] = [.quickJS]
    #endif

    /// 2026-09-10T00:00:00Z.
    private static let now = Date(timeIntervalSince1970: 1_788_998_400)

    private static let quotaBody = #"""
    {"periodStart":"2026-09-01","models":[
      {"model":"glm5.3-flash","cap":2000000000,"tokensUsed":73854494,"remaining":1926145506,
       "periodEnd":"2026-10-01T00:00:00Z","updatedAt":"2026-09-05T01:30:34Z"},
      {"model":"glm5.2","cap":3000000000,"tokensUsed":0,"remaining":3000000000,
       "periodEnd":"2026-10-04T19:25:48Z","windowHours":4,"fullWindowTokens":400000000},
      {"model":"glm5.3","cap":3000000000,"tokensUsed":0,"remaining":3000000000,
       "periodEnd":"2026-10-04T19:25:48Z","windowHours":4,"fullWindowTokens":400000000},
      {"model":"deepseek-v4-flash","cap":3000000000,"tokensUsed":0,"periodEnd":"2026-10-01T00:00:00Z"},
      {"model":"qwen3.8-flash","cap":500000000,"tokensUsed":0,"periodEnd":"2026-10-01T00:00:00Z"},
      {"model":"mimo-v2.5","cap":1000000000,"tokensUsed":0,"periodEnd":"2026-10-01T00:00:00Z"}
    ]}
    """#
    private static let standardBilling = #"{"subscription":{"status":"active","premium":false,"currency":"eur"}}"#
    private static let premiumBilling = #"{"subscription":{"status":"active","premium":true,"currency":"eur"}}"#

    enum Billing: Sendable {
        case body(String, status: Int = 200)
        case failure
    }

    final class RequestLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [URLRequest] = []

        func append(_ request: URLRequest) {
            self.lock.withLock { self.stored.append(request) }
        }

        var all: [URLRequest] {
            self.lock.withLock { self.stored }
        }
    }

    // MARK: - Projection

    @Test(arguments: engines)
    func `quota maps to monthly model windows and hides premium tiers for a standard plan`(
        engine: ProviderPluginEngineKind) async throws
    {
        let snapshot = try await Self.fetch(engine: engine)

        #expect(snapshot.primary?.usedPercent == 73_854_494.0 / 2_000_000_000.0 * 100)
        #expect(snapshot.primary?.resetDescription == "glm5.3-flash · 73,854,494 / 2,000,000,000 tokens")
        #expect(snapshot.primary?.resetsAt == Self.date("2026-10-01T00:00:00Z"))
        #expect(snapshot.primary?.windowMinutes == nil)
        #expect(snapshot.extraRateWindows?.map(\.title) == ["deepseek-v4-flash", "mimo-v2.5", "qwen3.8-flash"])
        #expect(snapshot.extraRateWindows?.map(\.id) == [
            "nanbuilders-deepseek-v4-flash",
            "nanbuilders-mimo-v2.5",
            "nanbuilders-qwen3.8-flash",
        ])
        #expect(snapshot.providerCost == nil)
        #expect(snapshot.identity?.providerID == .nanbuilders)
        #expect(snapshot.identity?.loginMethod == "Dashboard session")
        #expect(snapshot.dataConfidence == .exact)
    }

    @Test(arguments: engines)
    func `premium subscription shows rolling window tiers with their window length`(
        engine: ProviderPluginEngineKind) async throws
    {
        let snapshot = try await Self.fetch(engine: engine, billing: .body(Self.premiumBilling))

        #expect(snapshot.extraRateWindows?.map(\.title) == [
            "deepseek-v4-flash", "glm5.2", "glm5.3", "mimo-v2.5", "qwen3.8-flash",
        ])
        let rolling = try #require(snapshot.extraRateWindows?.first { $0.title == "glm5.2" })
        #expect(rolling.window.windowMinutes == 240)
        #expect(rolling.window.resetsAt == Self.date("2026-10-04T19:25:48Z"))
        #expect(snapshot.primary?.windowMinutes == nil)
    }

    @Test(arguments: [
        Billing.body("{}", status: 500),
        .body("{}", status: 404),
        .body("{}", status: 302),
        .body("not json"),
        .body(#"{"subscription":null}"#),
        .body(#"{"subscription":{"status":"active"}}"#),
        .body(#"{"subscription":{"premium":"true"}}"#),
        .failure,
    ], engines)
    func `premium tiers stay hidden while entitlement is unknown`(
        billing: Billing,
        engine: ProviderPluginEngineKind) async throws
    {
        let snapshot = try await Self.fetch(engine: engine, billing: billing)

        #expect(snapshot.primary?.resetDescription?.hasPrefix("glm5.3-flash") == true)
        #expect(snapshot.extraRateWindows?.map(\.title) == ["deepseek-v4-flash", "mimo-v2.5", "qwen3.8-flash"])
        #expect(snapshot.extraRateWindows?.contains { $0.window.windowMinutes != nil } == false)
    }

    @Test(arguments: engines)
    func `credit funded tokens are named in the detail`(engine: ProviderPluginEngineKind) async throws {
        let snapshot = try await Self.fetch(
            engine: engine,
            quota: #"""
            {"periodStart":"2026-09-01","models":[
              {"model":"glm5.3-flash","cap":1000,"tokensUsed":400,"creditTokens":1500,
               "periodEnd":"2026-10-01T00:00:00Z"}
            ]}
            """#)

        #expect(snapshot.primary?.resetDescription == "glm5.3-flash · 400 / 1,000 tokens · 1,500 credit-funded")
    }

    @Test(arguments: engines)
    func `usage above the cap clamps and unlimited models are omitted`(engine: ProviderPluginEngineKind) async throws {
        let snapshot = try await Self.fetch(
            engine: engine,
            quota: #"""
            {"periodStart":"2026-09-01","models":[
              {"model":"mimo-v2.5","cap":0,"tokensUsed":900},
              {"model":"glm5.3-flash","cap":1000,"tokensUsed":2500,"periodEnd":"2026-10-01T00:00:00Z"}
            ]}
            """#)

        #expect(snapshot.primary?.usedPercent == 100)
        #expect(snapshot.primary?.resetDescription == "glm5.3-flash · 2,500 / 1,000 tokens")
        #expect(snapshot.extraRateWindows == nil)
    }

    @Test(arguments: engines)
    func `an all unlimited quota still reports the dashboard session`(engine: ProviderPluginEngineKind) async throws {
        let snapshot = try await Self.fetch(
            engine: engine,
            quota: #"{"periodStart":"2026-09-01","models":[{"model":"mimo-v2.5","cap":0,"tokensUsed":0}]}"#)

        #expect(snapshot.primary == nil)
        #expect(snapshot.extraRateWindows == nil)
        #expect(snapshot.identity?.loginMethod == "Dashboard session")
    }

    // MARK: - Reset dates

    @Test(arguments: engines)
    func `per model period end wins over the derived month start`(engine: ProviderPluginEngineKind) async throws {
        let snapshot = try await Self.fetch(
            engine: engine,
            quota: #"""
            {"periodStart":"2026-09-01","models":[
              {"model":"glm5.3-flash","cap":1000,"tokensUsed":10,"periodEnd":"2026-09-20T12:00:00Z"},
              {"model":"mimo-v2.5","cap":1000,"tokensUsed":5},
              {"model":"qwen3.8-flash","cap":1000,"tokensUsed":1,"periodEnd":"not a date"}
            ]}
            """#)

        #expect(snapshot.primary?.resetsAt == Self.date("2026-09-20T12:00:00Z"))
        #expect(snapshot.extraRateWindows?.map(\.window.resetsAt) == [
            Self.date("2026-10-01T00:00:00Z"),
            Self.date("2026-10-01T00:00:00Z"),
        ])
    }

    @Test(arguments: engines)
    func `month start fallback rolls december into january`(engine: ProviderPluginEngineKind) async throws {
        let snapshot = try await Self.fetch(
            engine: engine,
            quota: #"""
            {"periodStart":"2026-12-01T00:00:00Z","models":[{"model":"glm5.3-flash","cap":10,"tokensUsed":1}]}
            """#)

        #expect(snapshot.primary?.resetsAt == Self.date("2027-01-01T00:00:00Z"))
    }

    @Test(arguments: engines)
    func `malformed period start yields no fallback reset`(engine: ProviderPluginEngineKind) async throws {
        let snapshot = try await Self.fetch(
            engine: engine,
            quota: #"{"periodStart":"2026-13-01","models":[{"model":"glm5.3-flash","cap":10,"tokensUsed":1}]}"#)

        #expect(snapshot.primary?.usedPercent == 10)
        #expect(snapshot.primary?.resetsAt == nil)
    }

    // MARK: - Window validation

    @Test(arguments: ["1", "4", "8784"], engines)
    func `valid window hours project to exact minutes`(hours: String, engine: ProviderPluginEngineKind) async throws {
        let snapshot = try await Self.fetch(
            engine: engine,
            quota: Self.rollingQuota(windowHours: hours),
            billing: .body(Self.premiumBilling))

        #expect(snapshot.primary?.windowMinutes == Int(hours)! * 60)
    }

    @Test(arguments: [
        "0", "-4", "4.5", "8785", "1e300", "9007199254740993", #""4""#, "true", "{}",
    ], engines)
    func `window hours are validated before projection`(
        hours: String,
        engine: ProviderPluginEngineKind) async
    {
        await Self.expectFailure(.parseFailure, containing: "windowHours for glm5.2") {
            try await Self.fetch(
                engine: engine,
                quota: Self.rollingQuota(windowHours: hours),
                billing: .body(Self.premiumBilling))
        }
    }

    @Test(arguments: engines)
    func `invalid window hours fail even when premium tiers would be hidden`(engine: ProviderPluginEngineKind) async {
        await Self.expectFailure(.parseFailure, containing: "windowHours for glm5.2") {
            try await Self.fetch(engine: engine, quota: Self.rollingQuota(windowHours: "1e300"))
        }
    }

    // MARK: - Parse failures

    @Test(arguments: [
        #"{"periodStart":"2026-09-01T00:00:00Z","models":[{"model":"a","limit":1000000,"consumed":250000}]}"#,
        #"{"models":[]}"#,
        #"{"periodStart":"2026-09-01","models":{}}"#,
        #"{"periodStart":"2026-09-01","models":[{"model":"","cap":1,"tokensUsed":0}]}"#,
        #"{"periodStart":"2026-09-01","models":[{"model":"glm5.3-flash","cap":1.5,"tokensUsed":0}]}"#,
        #"[]"#,
        "<html>",
    ], engines)
    func `drifted quota payloads fail parsing visibly`(body: String, engine: ProviderPluginEngineKind) async {
        await Self.expectFailure(.parseFailure, containing: "Could not parse NaN Builders usage") {
            try await Self.fetch(engine: engine, quota: body)
        }
    }

    // MARK: - Status classification

    @Test(arguments: [
        (302, ProviderFetchClassifiedError.Kind.authenticationExpired),
        (401, .authenticationExpired),
        (403, .authenticationExpired),
        (429, .rateLimited),
        (500, .providerUnavailable),
        (503, .providerUnavailable),
        (404, .apiFailure),
    ], engines)
    func `quota statuses keep their classified surfaces`(
        argument: (Int, ProviderFetchClassifiedError.Kind),
        engine: ProviderPluginEngineKind) async
    {
        let (status, kind) = argument
        let message = switch kind {
        case .authenticationExpired: "NaN Builders dashboard session expired. Sign in again at cloud.nan.builders."
        case .rateLimited: "NaN Builders rate limit exceeded. Usage will refresh on the next cycle."
        default: "NaN Builders dashboard API returned HTTP \(status)."
        }
        await Self.expectFailure(kind, containing: message) {
            try await Self.fetch(engine: engine, quotaStatus: status)
        }
    }

    @Test(arguments: engines)
    func `a quota transport failure is a network failure`(engine: ProviderPluginEngineKind) async {
        await Self.expectFailure(.networkFailure, containing: "NaN Builders network error") {
            try await Self.fetch(engine: engine, quotaFails: true)
        }
    }

    // MARK: - Requests

    @Test(arguments: engines)
    func `requests carry dashboard headers and never a cookie`(engine: ProviderPluginEngineKind) async throws {
        let log = RequestLog()
        _ = try await Self.fetch(engine: engine, log: log)

        let requests = log.all
        #expect(requests.compactMap(\.url?.absoluteString) == [
            "https://cloud-api.nan.builders/api/usage/quota",
            "https://cloud-api.nan.builders/api/billing",
        ])
        for request in requests {
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
            #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
            #expect(request.value(forHTTPHeaderField: "Origin") == "https://cloud.nan.builders")
            #expect(request.value(forHTTPHeaderField: "Referer") == "https://cloud.nan.builders/dashboard")
            #expect(request.value(forHTTPHeaderField: "User-Agent")?.contains("Chrome/") == true)
        }
    }

    @Test(arguments: engines)
    func `manifest declares only the NaN Builders API origin`(engine: ProviderPluginEngineKind) throws {
        let runtime = try Self.runtime(engine: engine, transport: ProviderHTTPTransportHandler { _ in
            throw URLError(.badURL)
        })

        #expect(runtime.manifest.id == UsageProvider.nanbuilders.instanceID)
        #expect(runtime.manifest.capabilities.isEmpty)
        #expect(runtime.manifest.cookieDomains.isEmpty)
        #expect(runtime.manifest.auth == nil)
    }

    // MARK: - Helpers

    private static func rollingQuota(windowHours: String) -> String {
        """
        {"periodStart":"2026-09-01","models":[
          {"model":"glm5.2","cap":1000,"tokensUsed":900,"periodEnd":"2026-09-10T04:00:00Z","windowHours":\(windowHours)}
        ]}
        """
    }

    private static func fetch(
        engine: ProviderPluginEngineKind,
        quota: String = Self.quotaBody,
        quotaStatus: Int = 200,
        quotaFails: Bool = false,
        billing: Billing = .body(Self.standardBilling),
        log: RequestLog? = nil) async throws -> UsageSnapshot
    {
        let transport = ProviderHTTPTransportHandler { request in
            log?.append(request)
            let url = try #require(request.url)
            switch url.path {
            case "/api/usage/quota":
                if quotaFails { throw URLError(.networkConnectionLost) }
                return try Self.response(url: url, status: quotaStatus, body: quota)
            case "/api/billing":
                switch billing {
                case let .body(body, status):
                    return try Self.response(url: url, status: status, body: body)
                case .failure:
                    throw URLError(.timedOut)
                }
            default:
                Issue.record("Unexpected request path: \(url.path)")
                throw URLError(.badURL)
            }
        }
        return try await self.runtime(engine: engine, transport: transport).fetchUsage(now: Self.now)
    }

    private static func runtime(
        engine: ProviderPluginEngineKind,
        transport: any ProviderHTTPTransport) throws -> ProviderPluginRuntime
    {
        let bundle = try #require(CodexBarCoreResources.bundle)
        let sourceURL = try #require(bundle.url(forResource: "nanbuilders", withExtension: "js"))
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        try ProviderPluginSourceLint.validateBundled(source, name: "nanbuilders")
        return try ProviderPluginRuntime(source: source, transport: transport, engine: engine)
    }

    private static func response(url: URL, status: Int, body: String) throws -> (Data, URLResponse) {
        let response = try #require(HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]))
        return (Data(body.utf8), response)
    }

    private static func expectFailure(
        _ kind: ProviderFetchClassifiedError.Kind,
        containing message: String,
        _ operation: () async throws -> UsageSnapshot) async
    {
        do {
            _ = try await operation()
            Issue.record("Expected a \(kind.rawValue) failure")
        } catch let error as ProviderFetchClassifiedError {
            #expect(error.kind == kind)
            #expect(error.message.contains(message), "\(error.message)")
        } catch {
            Issue.record("Expected a classified failure, got \(error)")
        }
    }

    private static func date(_ text: String) -> Date? {
        ISO8601DateFormatter().date(from: text)
    }
}

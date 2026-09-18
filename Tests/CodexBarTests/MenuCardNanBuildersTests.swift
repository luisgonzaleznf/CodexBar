import Foundation
import Testing
@testable import CodexBar
@testable import CodexBarCore

struct MenuCardNanBuildersTests {
    private static let now = Date(timeIntervalSince1970: 1_788_998_400)

    @Test
    func `model shows the primary quota line and named model windows without a balance`() async throws {
        let snapshot = try await Self.pluginSnapshot()
        let metadata = try #require(ProviderDefaults.metadata[.nanbuilders])

        let model = UsageMenuCardView.Model.make(.init(
            provider: .nanbuilders,
            metadata: metadata,
            snapshot: snapshot,
            credits: nil,
            creditsError: nil,
            dashboardError: nil,
            tokenSnapshot: nil,
            tokenError: nil,
            account: AccountInfo(email: nil, plan: nil),
            isRefreshing: false,
            lastError: nil,
            usageBarsShowUsed: true,
            resetTimeDisplayStyle: .countdown,
            tokenCostUsageEnabled: false,
            showOptionalCreditsAndExtraUsage: true,
            hidePersonalInfo: false,
            now: Self.now))

        let primary = try #require(model.metrics.first)
        #expect(primary.title == "Monthly")
        #expect(primary.percent == 25)
        #expect(primary.detailText?.contains("glm5.3-flash · 500,000,000 / 2,000,000,000 tokens") == true)
        #expect(model.metrics.dropFirst().map(\.title) == ["deepseek-v4-flash", "mimo-v2.5"])
        #expect(model.providerCost == nil)
        #expect(model.creditsText == nil)
    }

    @Test
    func `descriptor presentation and app implementation are registered`() async throws {
        let descriptor = ProviderDescriptorRegistry.descriptor(for: .nanbuilders)
        let snapshot = try await Self.pluginSnapshot()

        #expect(descriptor.metadata.browserCookieOrder == [.chrome])
        #expect(try #require(ProviderCatalog.implementation(for: .nanbuilders)) is NanBuildersProviderImplementation)
        #expect(descriptor.presentation.extraRateWindows(snapshot: snapshot).map(\.title) == [
            "deepseek-v4-flash", "mimo-v2.5",
        ])
        #expect(descriptor.presentation.menu.usesPrimaryDescriptionAsDetail(snapshot: snapshot))
    }

    @Test @MainActor
    func `settings store feeds the cookie source and header into snapshots`() {
        let settings = testSettingsStore(suiteName: "MenuCardNanBuildersTests-settings")
        #expect(settings.nanbuildersCookieSource == .auto)

        settings.nanbuildersCookieSource = .manual
        settings.nanbuildersCookieHeader = "nan_session=pasted"
        let resolved: NanBuildersProviderSettings = settings.resolvedCookieSettings(
            provider: .nanbuilders,
            tokenOverride: nil)

        #expect(resolved.cookieSource == .manual)
        #expect(resolved.manualCookieHeader == "nan_session=pasted")
    }

    private static func pluginSnapshot() async throws -> UsageSnapshot {
        let quota = #"""
        {"periodStart":"2026-09-01","models":[
          {"model":"glm5.3-flash","cap":2000000000,"tokensUsed":500000000,"periodEnd":"2026-10-01T00:00:00Z"},
          {"model":"glm5.3","cap":3000000000,"tokensUsed":0,"periodEnd":"2026-10-04T19:25:48Z","windowHours":4},
          {"model":"mimo-v2.5","cap":1000000000,"tokensUsed":0,"periodEnd":"2026-10-01T00:00:00Z"},
          {"model":"deepseek-v4-flash","cap":3000000000,"tokensUsed":0,"periodEnd":"2026-10-01T00:00:00Z"}
        ]}
        """#
        let billing = #"{"subscription":{"status":"active","premium":false}}"#
        let transport = ProviderHTTPTransportHandler { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data((url.path == "/api/usage/quota" ? quota : billing).utf8), response)
        }
        return try await ProviderPluginRuntime(bundledPlugin: "nanbuilders", transport: transport)
            .fetchUsage(now: self.now)
    }
}

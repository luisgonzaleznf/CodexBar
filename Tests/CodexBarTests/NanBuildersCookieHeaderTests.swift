import Foundation
import SweetCookieKit
import Testing
@testable import CodexBarCore

struct NanBuildersCookieHeaderTests {
    @Test
    func `credential selection honors off manual and environment precedence`() {
        let environment = ["NAN_BUILDERS_COOKIE": "nan_session=from-env"]

        #expect(NanBuildersCookieHeader.selectCredential(
            cookieSource: .off,
            manualCookieHeader: "nan_session=pasted",
            environment: environment) == nil)
        #expect(NanBuildersCookieHeader.selectCredential(
            cookieSource: .manual,
            manualCookieHeader: "Cookie: nan_session=pasted",
            environment: environment)?.cookieHeader == "nan_session=pasted")
        #expect(NanBuildersCookieHeader.selectCredential(
            cookieSource: .manual,
            manualCookieHeader: "   ",
            environment: environment) == NanBuildersCredentialSelection(
            cookieHeader: "nan_session=from-env",
            rawCapture: "nan_session=from-env",
            origin: .environment))
        #expect(NanBuildersCookieHeader.selectCredential(
            cookieSource: .auto,
            manualCookieHeader: nil,
            environment: ["nan_builders_cookie": "nan_session=lowercase"])?.cookieHeader == "nan_session=lowercase")
        #expect(NanBuildersCookieHeader.selectCredential(
            cookieSource: .auto,
            manualCookieHeader: nil,
            environment: [:]) == nil)
        #expect(NanBuildersSettingsReader.cookieHeader(environment: environment) == "nan_session=from-env")
    }

    @Test
    func `captures from another site are identified by host`() {
        #expect(NanBuildersCookieHeader.foreignCaptureHost(
            in: "curl 'https://cloud-api.nan.builders/api/usage/quota' -H 'Cookie: nan_session=a'") == nil)
        #expect(NanBuildersCookieHeader.foreignCaptureHost(
            in: "curl \"https://cloud.nan.builders/dashboard\" -H \"Cookie: nan_session=a\"") == nil)
        #expect(NanBuildersCookieHeader.foreignCaptureHost(in: "nan_session=a; other=b") == nil)
        #expect(NanBuildersCookieHeader.foreignCaptureHost(
            in: "curl 'https://cloud-api.helmcode.com/api/usage/quota' -H 'Cookie: session=a'")
            == "cloud-api.helmcode.com")
        #expect(NanBuildersCookieHeader.foreignCaptureHost(
            in: "curl 'https://nan.builders.evil.example/api' -H 'Cookie: nan_session=a'")
            == "nan.builders.evil.example")
    }

    #if os(macOS)
    @Test
    func `imported domain scoped cookies reach the API host and round trip through the cache`() throws {
        let records = [
            BrowserCookieRecord(
                domain: "nan.builders",
                name: "nan_session",
                path: "/",
                value: "fixture",
                expires: Date(timeIntervalSince1970: 1_900_000_000),
                isSecure: true,
                isHTTPOnly: true,
                scope: .domain),
            BrowserCookieRecord(
                domain: "cloud.nan.builders",
                name: "dashboard_only",
                path: "/",
                value: "host-only",
                expires: nil,
                isSecure: true,
                isHTTPOnly: false,
                scope: .hostOnly),
        ]
        let cookies = NanBuildersCookieImporter.makeCookies(from: records)

        #expect(NanBuildersCookieHeader.header(from: cookies, for: NanBuildersEndpoints.quotaURL)
            == "nan_session=fixture")

        let stored = try #require(NanBuildersCachedSession.records(from: cookies)?.encodedForStorage())
        let restored = try #require(NanBuildersCachedSession.decode(stored))
        #expect(restored.cookies.map(\.domain).sorted() == [".nan.builders", "cloud.nan.builders"])
        #expect(NanBuildersCookieHeader.header(from: restored.makeHTTPCookies(), for: NanBuildersEndpoints.quotaURL)
            == "nan_session=fixture")
        #expect(NanBuildersCachedSession.decode("nan_session=flat") == nil)
    }
    #endif
}

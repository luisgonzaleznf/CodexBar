import Foundation
import SweetCookieKit

public enum NanBuildersProviderDescriptor {
    public static let descriptor: ProviderDescriptor = Self.makeDescriptor()
    private static let credentials = ProviderCredentialAdapter(
        environmentProjections: [
            .cookieHeader(NanBuildersSettingsReader.cookieHeaderEnvironmentKey, onlyWhenManual: true),
        ])

    private static var browserCookieOrder: BrowserCookieImportOrder? {
        #if os(macOS)
        [.chrome]
        #else
        nil
        #endif
    }

    static func makeDescriptor() -> ProviderDescriptor {
        ProviderDescriptor(
            id: .nanbuilders,
            settingsSection: .init(
                NanBuildersProviderSettingsKey.self,
                cookieSettings: NanBuildersProviderSettings.self),
            credentials: self.credentials,
            metadata: ProviderMetadata(
                id: .nanbuilders,
                displayName: "NaN Builders",
                sessionLabel: "Monthly",
                weeklyLabel: "Monthly",
                opusLabel: nil,
                supportsOpus: false,
                supportsCredits: false,
                creditsHint: "",
                toggleTitle: "Show NaN Builders usage",
                cliName: "nanbuilders",
                defaultEnabled: false,
                widgetSelectable: false,
                isPrimaryProvider: false,
                usesAccountFallback: false,
                debugLogUnavailableMessage: "NaN Builders debug log not yet implemented",
                browserCookieOrder: self.browserCookieOrder,
                dashboardURL: NanBuildersEndpoints.dashboardURL.absoluteString,
                statusPageURL: nil),
            branding: ProviderBranding(
                iconStyle: .init(provider: .nanbuilders),
                iconResourceName: "ProviderIcon-nanbuilders",
                color: ProviderColor(hex: 0x7ED17A),
                confettiPalette: [
                    ProviderColor(hex: 0x93DD55),
                    ProviderColor(hex: 0x7ED17A),
                    ProviderColor(hex: 0x8A7FD4),
                ]),
            tokenCost: ProviderTokenCostConfig(
                supportsTokenCost: false,
                noDataMessage: { "NaN Builders per-request cost history is not available in CodexBar." }),
            presentation: ProviderUsagePresentation(
                extraRateWindowSelector: { $0.extraRateWindows ?? [] },
                menuCard: ProviderMenuCardPresentation(showsPrimaryBalanceDescription: true),
                menu: ProviderMenuDescriptorPresentation(primaryDescriptionIsDetail: { _ in true })),
            fetchPlan: ProviderFetchPlan(
                sourceModes: [.auto, .web],
                pipeline: ProviderFetchPipeline(resolveStrategies: { _ in [NanBuildersWebFetchStrategy()] })),
            cli: ProviderCLIConfig(
                name: "nanbuilders",
                aliases: ["nan", "helmcode"],
                versionDetector: nil))
    }
}

public enum NanBuildersUsageError: LocalizedError, Equatable, Sendable {
    case missingCookies
    case invalidSession
    case foreignCapture(String)

    public var errorDescription: String? {
        switch self {
        case .missingCookies:
            "No NaN Builders dashboard session found. Sign in at cloud.nan.builders or paste a Cookie header."
        case .invalidSession:
            "NaN Builders dashboard session expired. Sign in again at cloud.nan.builders."
        case let .foreignCapture(host):
            "The pasted capture is from \(host), not cloud.nan.builders. Paste a Cookie header or cURL " +
                "capture from the NaN Builders dashboard."
        }
    }
}

/// Native adapter around the bundled `nanbuilders` script. The script owns the quota and billing HTTP
/// requests and parsing; this strategy owns the credential: it selects the one candidate session, runs
/// the script over a `NanBuildersSessionTransport` bound to that session, persists an imported session
/// only after its quota response succeeds, and evicts a cached session the server rejects.
struct NanBuildersWebFetchStrategy: ProviderFetchStrategy {
    static let bundledPlugin = "nanbuilders"

    /// Validated sessions live in their own scope as cookie records, never as a provider-wide flat header,
    /// so no generic cookie reader can replay them.
    static let cacheScope: CookieHeaderCache.Scope = .providerVariant("session-records")

    let id = "nanbuilders.web"
    let kind: ProviderFetchKind = .web

    func isAvailable(_ context: ProviderFetchContext) async -> Bool {
        if NanBuildersCookieHeader.selectCredential(context: context) != nil {
            return true
        }
        guard Self.automaticCookieMode(context) else { return false }
        if Self.cachedStoredSession() != nil {
            return true
        }
        #if os(macOS)
        if Self.allowsBrowserImport(context: context) {
            return Self.hasBrowserSession(context)
        }
        #endif
        return false
    }

    func fetch(_ context: ProviderFetchContext) async throws -> ProviderFetchResult {
        let verbose = Self.verboseLogger(context)

        // Manual and environment credentials keep precedence and never read or write the session cache.
        if let credential = NanBuildersCookieHeader.selectCredential(context: context) {
            if let host = NanBuildersCookieHeader.foreignCaptureHost(in: credential.rawCapture) {
                verbose?("nanbuilders: \(credential.origin.rawValue) capture from \(host) refused")
                throw NanBuildersUsageError.foreignCapture(host)
            }
            verbose?("nanbuilders: candidate \(credential.origin.rawValue) header")
            let usage = try await Self.runScript(credential: .header(credential.cookieHeader), verbose: verbose)
            return self.makeResult(usage: usage, sourceLabel: "web")
        }
        guard Self.automaticCookieMode(context) else {
            throw NanBuildersUsageError.missingCookies
        }
        return try await self.fetchAutomatic(context: context, verbose: verbose)
    }

    func shouldFallback(on _: Error, context _: ProviderFetchContext) -> Bool {
        false
    }

    /// Automatic mode tries the cached session first, then — only for a user-initiated app refresh —
    /// Chrome sessions in import order. A rejected cached session is evicted before the next candidate;
    /// an imported session is cached only after its quota response succeeds.
    private func fetchAutomatic(
        context: ProviderFetchContext,
        verbose: (@Sendable (String) -> Void)?) async throws -> ProviderFetchResult
    {
        var lastCredentialError: NanBuildersUsageError?

        if let stored = Self.cachedStoredSession() {
            verbose?("nanbuilders: candidate cache")
            if let session = stored.session {
                do {
                    let usage = try await Self.runScript(
                        credential: .cookies(session.makeHTTPCookies()),
                        verbose: verbose)
                    return self.makeResult(usage: usage, sourceLabel: "web")
                } catch let error as NanBuildersUsageError where error == .invalidSession || error == .missingCookies {
                    verbose?("nanbuilders: candidate cache rejected (\(Self.reason(error))), evicting cached session")
                    CookieHeaderCache.clear(provider: .nanbuilders, scope: Self.cacheScope)
                    lastCredentialError = error
                }
            } else {
                verbose?("nanbuilders: candidate cache unreadable, evicting cached session")
                CookieHeaderCache.clear(provider: .nanbuilders, scope: Self.cacheScope)
            }
        }

        #if os(macOS)
        if Self.allowsBrowserImport(context: context) {
            let sessions = (try? Self.importSessions(context: context)) ?? []
            for session in sessions {
                verbose?("nanbuilders: candidate import (\(session.sourceLabel))")
                do {
                    let usage = try await Self.runScript(credential: .cookies(session.cookies), verbose: verbose)
                    Self.storeValidatedSession(session, verbose: verbose)
                    return self.makeResult(usage: usage, sourceLabel: "web")
                } catch let error as NanBuildersUsageError where error == .invalidSession || error == .missingCookies {
                    verbose?(
                        "nanbuilders: candidate import (\(session.sourceLabel)) rejected " +
                            "(\(Self.reason(error))), trying next")
                    lastCredentialError = error
                }
            }
        }
        #endif

        verbose?("nanbuilders: no dashboard session accepted")
        throw lastCredentialError ?? NanBuildersUsageError.missingCookies
    }

    /// Runs the bundled script over a transport bound to one credential. A session with no cookie for the
    /// quota route is a missing credential; a script-classified authentication failure (401, 403, or a
    /// refused redirect) is a rejected session.
    static func runScript(
        credential: NanBuildersSessionTransport.Credential,
        verbose: (@Sendable (String) -> Void)?) async throws -> UsageSnapshot
    {
        let transport = NanBuildersSessionTransport(
            credential: credential,
            base: self.transportOverrideForTesting ?? NanBuildersSessionTransport.wireTransport,
            verbose: verbose)
        guard transport.hasCredential(for: NanBuildersEndpoints.quotaURL) else {
            verbose?("nanbuilders: no cookie applies to \(NanBuildersEndpoints.quotaURL.path)")
            throw NanBuildersUsageError.missingCookies
        }
        let runtime = try ProviderPluginRuntime(bundledPlugin: self.bundledPlugin, transport: transport)
        guard runtime.manifest.id == UsageProvider.nanbuilders.instanceID else {
            throw ProviderPluginError.invalidManifest(
                "bundled plugin id '\(runtime.manifest.id.rawValue)' does not match 'nanbuilders'")
        }
        do {
            return try await runtime.fetchUsage()
        } catch let error as ProviderFetchClassifiedError where error.kind == .authenticationExpired {
            throw NanBuildersUsageError.invalidSession
        }
    }

    static func automaticCookieMode(_ context: ProviderFetchContext) -> Bool {
        let source = context.settings?.nanbuilders?.cookieSource
        return source == nil || source == .auto
    }

    /// Loads and decodes the persisted session. An entry that is not session JSON decodes to nil and is
    /// evicted by the caller as a cache miss.
    static func cachedStoredSession() -> (stored: String, session: NanBuildersCachedSession?)? {
        guard let entry = CookieHeaderCache.load(provider: .nanbuilders, scope: self.cacheScope),
              !entry.cookieHeader.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return (entry.cookieHeader, NanBuildersCachedSession.decode(entry.cookieHeader))
    }

    static func verboseLogger(_ context: ProviderFetchContext) -> (@Sendable (String) -> Void)? {
        if let sink = verboseSinkForTesting {
            return sink
        }
        guard context.verbose else { return nil }
        return { @Sendable message in
            CodexBarLog.logger(LogCategories.provider(.nanbuilders)).verbose(message)
        }
    }

    private static func reason(_ error: NanBuildersUsageError) -> String {
        error == .missingCookies ? "no quota cookie" : "invalid session"
    }

    /// Test sink for boundary diagnostics: captures the verbose lines without the logging system.
    @TaskLocal static var verboseSinkForTesting: (@Sendable (String) -> Void)?

    /// Test seam for the wire client under the session transport; the session transport itself always runs.
    @TaskLocal static var transportOverrideForTesting: (any ProviderHTTPTransport)?

    static func allowsBrowserImport(context: ProviderFetchContext) -> Bool {
        let source = context.settings?.nanbuilders?.cookieSource
        return context.runtime == .app &&
            ProviderInteractionContext.current == .userInitiated &&
            (source == nil || source == .auto)
    }

    #if os(macOS)
    /// Persists an imported session as cookie records (path and expiry preserved) after it validated.
    static func storeValidatedSession(
        _ session: NanBuildersCookieImporter.SessionInfo,
        verbose: (@Sendable (String) -> Void)?)
    {
        guard let records = NanBuildersCachedSession.records(from: session.cookies),
              let encoded = records.encodedForStorage()
        else { return }
        CookieHeaderCache.store(
            provider: .nanbuilders,
            scope: self.cacheScope,
            cookieHeader: encoded,
            sourceLabel: session.sourceLabel)
        verbose?(
            "nanbuilders: cached validated session " +
                "cookies=[\(records.cookies.map(\.name).sorted().joined(separator: ", "))]")
    }

    /// Test seam for Chrome import: returns simulated sessions without touching Chrome.
    @TaskLocal static var sessionImporterOverrideForTesting:
        (@Sendable () -> [NanBuildersCookieImporter.SessionInfo])?

    static func importSessions(context: ProviderFetchContext) throws -> [NanBuildersCookieImporter.SessionInfo] {
        if let override = sessionImporterOverrideForTesting {
            return override()
        }
        return try NanBuildersCookieImporter.importSessions(browserDetection: context.browserDetection)
    }

    static func hasBrowserSession(_ context: ProviderFetchContext) -> Bool {
        if let override = sessionImporterOverrideForTesting {
            return !override().isEmpty
        }
        return NanBuildersCookieImporter.hasSession(browserDetection: context.browserDetection)
    }
    #endif
}

import Foundation

public struct NanBuildersProviderSettings: ProviderCookieSettings {
    public let cookieSource: ProviderCookieSource
    public let manualCookieHeader: String?

    public init(cookieSource: ProviderCookieSource, manualCookieHeader: String?) {
        self.cookieSource = cookieSource
        self.manualCookieHeader = manualCookieHeader
    }
}

public enum NanBuildersProviderSettingsKey: ProviderSettingsSectionKey {
    public static let providerID = ProviderInstanceID.nanbuilders
    public typealias Section = NanBuildersProviderSettings
}

extension ProviderSettingsSnapshot {
    public typealias NanBuildersProviderSettings = CodexBarCore.NanBuildersProviderSettings

    public var nanbuilders: NanBuildersProviderSettings? {
        self[NanBuildersProviderSettingsKey.self]
    }

    public static func make(nanbuilders: NanBuildersProviderSettings?) -> Self {
        self.make(nanbuilders, for: NanBuildersProviderSettingsKey.self)
    }
}

extension ProviderSettingsSnapshotContribution {
    public static func nanbuilders(_ section: NanBuildersProviderSettings) -> Self {
        Self(section, for: NanBuildersProviderSettingsKey.self)
    }
}

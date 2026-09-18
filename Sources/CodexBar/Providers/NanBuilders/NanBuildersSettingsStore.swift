import CodexBarCore
import Foundation

extension SettingsStore {
    var nanbuildersCookieHeader: String {
        get { self[providerConfig: .nanbuilders, field: .cookieHeader] }
        set { self[providerConfig: .nanbuilders, field: .cookieHeader] = newValue }
    }

    var nanbuildersCookieSource: ProviderCookieSource {
        get { self.resolvedCookieSource(provider: .nanbuilders, fallback: .auto) }
        set { self.setCookieSource(newValue, provider: .nanbuilders) }
    }
}

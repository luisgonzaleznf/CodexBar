import CodexBarCore
import Foundation

struct NanBuildersProviderImplementation: ProviderImplementation {
    let id: UsageProvider = .nanbuilders

    @MainActor
    func settingsPickers(context: ProviderSettingsContext) -> [ProviderSettingsPickerDescriptor] {
        [
            ProviderCookieSourceUI.picker(
                id: "nanbuilders-cookie-source",
                context: context,
                source: \.nanbuildersCookieSource,
                allowsOff: true,
                subtitles: {
                    .init(
                        auto: L("Automatic imports browser cookies."),
                        manual: L("Paste a Cookie header or cURL capture from %@.", "the NaN Builders dashboard"),
                        off: L("%@ cookies are disabled.", "NaN Builders"))
                }),
        ]
    }

    @MainActor
    func settingsFields(context: ProviderSettingsContext) -> [ProviderSettingsFieldDescriptor] {
        [
            ProviderSettingsFieldDescriptor(
                id: "nanbuilders-cookie",
                title: "",
                subtitle: "",
                kind: .secure,
                placeholder: "Cookie: \u{2026}\n\nor paste a cURL capture from the NaN Builders dashboard",
                binding: context.binding(\.nanbuildersCookieHeader),
                actions: [
                    ProviderSettingsActionDescriptor.openURL(
                        id: "nanbuilders-open-dashboard",
                        title: "Open Dashboard",
                        url: NanBuildersEndpoints.dashboardURL),
                ],
                isVisible: { context.settings.nanbuildersCookieSource == .manual }),
        ]
    }
}

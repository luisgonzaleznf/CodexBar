import Foundation

public enum NanBuildersSettingsReader {
    public static let cookieHeaderEnvironmentKey = "NAN_BUILDERS_COOKIE"

    public static func cookieHeader(
        environment: [String: String] = ProcessInfo.processInfo.environment) -> String?
    {
        let raw = environment[self.cookieHeaderEnvironmentKey] ?? environment["nan_builders_cookie"]
        return CookieHeaderNormalizer.normalize(raw)
    }
}

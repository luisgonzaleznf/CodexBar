import Foundation

/// NaN Builders dashboard endpoints. The community dashboard lives at `cloud.nan.builders` and reads
/// usage from `cloud-api.nan.builders`; the bundled script calls the same routes, and the native session
/// transport refuses to attach the dashboard session to any other origin.
public enum NanBuildersEndpoints {
    public static let apiHost = "cloud-api.nan.builders"
    public static let dashboardHost = "cloud.nan.builders"

    public static let dashboardURL = URL(string: "https://cloud.nan.builders/dashboard")!
    public static let quotaURL = URL(string: "https://cloud-api.nan.builders/api/usage/quota")!
    public static let billingURL = URL(string: "https://cloud-api.nan.builders/api/billing")!

    /// Browser cookie domains read for a dashboard session; cached records keep only these domains.
    public static let cookieDomains = ["cloud-api.nan.builders", "cloud.nan.builders", "nan.builders"]

    public static func isNanBuildersHost(_ host: String) -> Bool {
        let host = host.lowercased()
        return host == "nan.builders" || host.hasSuffix(".nan.builders")
    }

    /// The only request origin that may carry the dashboard session: HTTPS on the default port, the API
    /// host exactly, and no embedded user info.
    public static func isAPIOrigin(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https"
            && url.host?.lowercased() == self.apiHost
            && (url.port == nil || url.port == 443)
            && url.user == nil
            && url.password == nil
    }
}

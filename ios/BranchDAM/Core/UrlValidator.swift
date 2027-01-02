import Foundation

/// URL validation for server addresses, mirroring Android's `UrlValidator.kt`.
/// Release builds require HTTPS for every host, LAN addresses included.
/// Debug builds also allow cleartext HTTP to `devCleartextHosts`.
public enum UrlValidator {
    public static let devCleartextHosts: [String] = [
        "10.0.2.2",
        "localhost",
        "127.0.0.1",
        "192.168.1.100",
    ]

    public static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// Comma-separated form of `devCleartextHosts` suitable for the
    /// `devCleartextHosts` argument of `BranchDamCoreBridge.initialize`.
    /// Returns an empty string when `isDebug` is false so the engine
    /// rejects cleartext traffic in release.
    public static func cleartextHostsCsv(isDebug: Bool = isDebugBuild) -> String {
        isDebug ? devCleartextHosts.joined(separator: ",") : ""
    }

    /// Returns true if `url` is a valid HTTP(S) URL whose host is permitted
    /// for the given build type. In debug builds `devCleartextHosts` is
    /// checked for HTTP URLs. In release builds only HTTPS is accepted.
    ///
    /// Rejects `javascript:`, `file:`, `data:`, `ftp:`, and other non-network
    /// schemes, as well as missing hosts or unencoded whitespace.
    public static func isValidServerUrl(_ url: String, isDebug: Bool = isDebugBuild) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == url else { return false }
        guard let components = URLComponents(string: url),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        if scheme == "http" {
            guard isDebug, devCleartextHosts.contains(host) else { return false }
        }
        return true
    }

    /// Returns a user-facing validation error message if `url` is invalid,
    /// or nil when `url` is accepted.
    public static func validationError(for url: String, isDebug: Bool = isDebugBuild) -> String? {
        if url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(localized: "Server URL is required")
        }
        if !isValidServerUrl(url, isDebug: isDebug) {
            return isDebug
                ? String(localized: "URL must use HTTPS or a local development host")
                : String(localized: "URL must use HTTPS")
        }
        return nil
    }
}

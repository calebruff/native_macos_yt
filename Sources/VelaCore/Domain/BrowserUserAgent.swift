import Foundation

public enum BrowserUserAgent {
    public static func versionString(
        for version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        let major = max(0, version.majorVersion)
        let minor = max(0, version.minorVersion)
        let patch = max(0, version.patchVersion)
        if patch > 0 {
            return "\(major).\(minor).\(patch)"
        }
        return "\(major).\(minor)"
    }

    public static func safariApplicationName(
        for version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        "Version/\(versionString(for: version)) Safari/605.1.15"
    }

    public static func safariUserAgent(
        for version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) \(safariApplicationName(for: version))"
    }
}

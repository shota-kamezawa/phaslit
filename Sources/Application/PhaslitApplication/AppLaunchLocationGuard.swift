import Foundation

/// Reason why the current `.app` launch location is unsafe or unsupported for normal execution.
package enum AppLaunchLocationRestriction: Equatable, Sendable {
    /// App was launched directly from a read-only volume (for example, inside a mounted `.dmg`).
    case readOnlyVolume
    /// App is running under macOS App Translocation (for example, launched from an unmoved download).
    case appTranslocation
}

/// Result of inspecting the currently running app bundle's launch location.
package struct AppLaunchLocationInspection: Equatable, Sendable {
    package let bundleURL: URL
    package let restriction: AppLaunchLocationRestriction?

    package var isRestricted: Bool {
        restriction != nil
    }

    package init(bundleURL: URL, restriction: AppLaunchLocationRestriction?) {
        self.bundleURL = bundleURL
        self.restriction = restriction
    }
}

/// Abstraction for inspecting whether the app was launched from a restricted location.
package protocol AppLaunchLocationChecking: Sendable {
    func inspectCurrentLaunchLocation() -> AppLaunchLocationInspection
}

/// No-op checker used by default in unit tests and non-production harnesses.
package struct UnrestrictedAppLaunchLocationChecker: AppLaunchLocationChecking {
    package init() {}

    package func inspectCurrentLaunchLocation() -> AppLaunchLocationInspection {
        AppLaunchLocationInspection(
            bundleURL: Bundle.main.bundleURL.standardizedFileURL,
            restriction: nil
        )
    }
}

/// Public-API checker that detects read-only disk images (`.dmg`) and App Translocation launches.
package struct BundleAppLaunchLocationChecker: AppLaunchLocationChecking {
    package typealias BundleURLProvider = @Sendable () -> URL
    package typealias ReadOnlyVolumeProvider = @Sendable (URL) -> Bool

    private let bundleURLProvider: BundleURLProvider
    private let isReadOnlyVolumeProvider: ReadOnlyVolumeProvider

    package init(
        bundleURLProvider: @escaping BundleURLProvider = { Bundle.main.bundleURL },
        isReadOnlyVolumeProvider: @escaping ReadOnlyVolumeProvider = { url in
            (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true
        }
    ) {
        self.bundleURLProvider = bundleURLProvider
        self.isReadOnlyVolumeProvider = isReadOnlyVolumeProvider
    }

    package func inspectCurrentLaunchLocation() -> AppLaunchLocationInspection {
        let normalizedURL = bundleURLProvider().standardizedFileURL
        guard normalizedURL.pathExtension.lowercased() == "app" else {
            return AppLaunchLocationInspection(bundleURL: normalizedURL, restriction: nil)
        }
        if normalizedURL.path.contains("/AppTranslocation/") {
            return AppLaunchLocationInspection(bundleURL: normalizedURL, restriction: .appTranslocation)
        }
        if isReadOnlyVolumeProvider(normalizedURL) {
            return AppLaunchLocationInspection(bundleURL: normalizedURL, restriction: .readOnlyVolume)
        }
        return AppLaunchLocationInspection(bundleURL: normalizedURL, restriction: nil)
    }
}

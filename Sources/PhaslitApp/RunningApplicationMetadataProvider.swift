import AppKit
import Foundation
import PhaslitAudio

/// AppKit-backed implementation of `RunningApplicationMetadataProviding` using `NSRunningApplication`.
struct AppKitRunningApplicationMetadataProvider: RunningApplicationMetadataProviding {
    func metadata(for pid: pid_t) -> RunningApplicationMetadata? {
        guard let runningApp = NSRunningApplication(processIdentifier: pid) else {
            return nil
        }
        return RunningApplicationMetadata(
            bundleID: runningApp.bundleIdentifier,
            localizedName: runningApp.localizedName,
            isRegularApp: runningApp.activationPolicy == .regular
        )
    }
}

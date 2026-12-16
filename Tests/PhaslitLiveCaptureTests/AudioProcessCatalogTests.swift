import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import Testing

@testable import PhaslitLiveCapture

@Suite("AudioProcessCatalog Tests")
struct AudioProcessCatalogTests {
    @Test("Excludes self process and non-regular idle daemons while keeping active audio helpers")
    func filtersProcessesCorrectly() {
        let descriptors: [RawAudioProcessDescriptor] = [
            RawAudioProcessDescriptor(
                objectID: 10,
                pid: 100,
                bundleID: "io.github.shota-kamezawa.phaslit",
                localizedAppName: "Phaslit",
                processName: "Phaslit",
                isRegularApp: true,
                isRunning: true,
                isRunningOutput: true
            ),
            RawAudioProcessDescriptor(
                objectID: 11,
                pid: 200,
                bundleID: "com.apple.daemon",
                localizedAppName: nil,
                processName: "coreaudiod",
                isRegularApp: false,
                isRunning: false,
                isRunningOutput: false
            ),
            RawAudioProcessDescriptor(
                objectID: 12,
                pid: 300,
                bundleID: "com.google.Chrome.helper",
                localizedAppName: "Google Chrome Helper",
                processName: "Google Chrome Helper",
                isRegularApp: false,
                isRunning: true,
                isRunningOutput: true
            ),
            RawAudioProcessDescriptor(
                objectID: 13,
                pid: 400,
                bundleID: "com.apple.Music",
                localizedAppName: "Music",
                processName: "Music",
                isRegularApp: true,
                isRunning: false,
                isRunningOutput: false
            ),
        ]

        let result = AudioProcessCatalog.buildProcessList(from: descriptors, excludingPID: 100)
        #expect(result.map(\.pid) == [300, 400])
        #expect(result[0].isRunningOutput)
        #expect(!result[1].isRunningOutput)
    }

    @Test("Sorts actively playing processes first, then alphabetically by name and PID")
    func sortsByOutputActivityThenName() {
        let descriptors: [RawAudioProcessDescriptor] = [
            RawAudioProcessDescriptor(
                objectID: 1,
                pid: 50,
                bundleID: "com.example.alpha",
                localizedAppName: "Alpha",
                processName: nil,
                isRegularApp: true,
                isRunning: false,
                isRunningOutput: false
            ),
            RawAudioProcessDescriptor(
                objectID: 2,
                pid: 60,
                bundleID: "com.example.zeta",
                localizedAppName: "Zeta",
                processName: nil,
                isRegularApp: true,
                isRunning: true,
                isRunningOutput: true
            ),
            RawAudioProcessDescriptor(
                objectID: 3,
                pid: 40,
                bundleID: "com.example.beta",
                localizedAppName: "beta",
                processName: nil,
                isRegularApp: true,
                isRunning: true,
                isRunningOutput: true
            ),
            RawAudioProcessDescriptor(
                objectID: 4,
                pid: 30,
                bundleID: "com.example.beta",
                localizedAppName: "beta",
                processName: nil,
                isRegularApp: true,
                isRunning: true,
                isRunningOutput: true
            ),
        ]

        let result = AudioProcessCatalog.buildProcessList(from: descriptors, excludingPID: 999)
        #expect(result.map(\.pid) == [30, 40, 60, 50])
    }

    @Test("Resolves display names with deterministic fallbacks")
    func displayNameFallbacks() {
        let descriptors: [RawAudioProcessDescriptor] = [
            RawAudioProcessDescriptor(
                objectID: 1,
                pid: 10,
                bundleID: "com.example.bundle",
                localizedAppName: "  ",
                processName: "HelperProc",
                isRegularApp: false,
                isRunning: true,
                isRunningOutput: true
            ),
            RawAudioProcessDescriptor(
                objectID: 2,
                pid: 11,
                bundleID: "com.apple.WebKit.GPU",
                localizedAppName: nil,
                processName: "",
                isRegularApp: false,
                isRunning: true,
                isRunningOutput: true
            ),
            RawAudioProcessDescriptor(
                objectID: 3,
                pid: 12,
                bundleID: nil,
                localizedAppName: nil,
                processName: nil,
                isRegularApp: false,
                isRunning: true,
                isRunningOutput: true
            ),
        ]

        let result = AudioProcessCatalog.buildProcessList(from: descriptors, excludingPID: 999)
        let namesByPID = Dictionary(uniqueKeysWithValues: result.map { ($0.pid, $0.name) })
        #expect(namesByPID[10] == "HelperProc")
        #expect(namesByPID[11] == "com.apple.WebKit.GPU")
        #expect(namesByPID[12] == "Process 12")
    }

    @Test("Injects running application metadata and preserves HAL bundle ID precedence")
    func fetchProcessesUsesInjectedMetadataProvider() throws {
        struct StubMetadataProvider: RunningApplicationMetadataProviding {
            let entries: [pid_t: RunningApplicationMetadata]

            func metadata(for pid: pid_t) -> RunningApplicationMetadata? {
                entries[pid]
            }
        }

        let provider = StubMetadataProvider(entries: [
            100: RunningApplicationMetadata(
                bundleID: "com.example.fallback.music",
                localizedName: "Music App",
                isRegularApp: true
            ),
            200: RunningApplicationMetadata(
                bundleID: "com.example.browser",
                localizedName: "Browser",
                isRegularApp: true
            ),
            300: RunningApplicationMetadata(
                bundleID: "com.example.helper",
                localizedName: "Audio Helper",
                isRegularApp: false
            ),
            400: RunningApplicationMetadata(
                bundleID: "com.example.idle-daemon",
                localizedName: "Idle Daemon",
                isRegularApp: false
            ),
        ])

        let pidByObject: [AudioObjectID: pid_t] = [
            10: 100,
            20: 200,
            30: 300,
            40: 400,
            50: 500,  // excluded self PID
        ]
        let halBundleIDByObject: [AudioObjectID: String] = [
            10: "com.apple.hal.music",
            30: "com.example.hal.helper",
        ]
        let runningOutputObjects: Set<AudioObjectID> = [30]

        let result = try AudioProcessCatalog.fetchProcesses(
            excludingPID: 500,
            metadataProvider: provider,
            objectListProvider: { [10, 20, 30, 40, 50, 60] },
            pidProvider: { pidByObject[$0] },
            bundleIDProvider: { halBundleIDByObject[$0] },
            processNameProvider: { "proc-\($0)" },
            isRunningProvider: { $0 == 30 || $0 == 10 },
            isRunningOutputProvider: { runningOutputObjects.contains($0) }
        )

        #expect(result.map(\.pid) == [300, 200, 100])

        // Active helper process appears first and preserves HAL bundle ID over metadata bundle ID.
        #expect(result[0].name == "Audio Helper")
        #expect(result[0].bundleID == "com.example.hal.helper")
        #expect(result[0].isRunningOutput)

        // Idle regular app falls back to injected metadata bundle ID when HAL returns nil.
        #expect(result[1].name == "Browser")
        #expect(result[1].bundleID == "com.example.browser")
        #expect(!result[1].isRunningOutput)

        // HAL bundle ID takes precedence over metadata bundle ID while keeping localized name.
        #expect(result[2].name == "Music App")
        #expect(result[2].bundleID == "com.apple.hal.music")
    }

    @Test("NoOpRunningApplicationMetadataProvider excludes idle apps and keeps active audio output processes")
    func noOpMetadataProviderBehavior() throws {
        let provider = NoOpRunningApplicationMetadataProvider()
        #expect(provider.metadata(for: 123) == nil)

        let result = try AudioProcessCatalog.fetchProcesses(
            excludingPID: 999,
            metadataProvider: provider,
            objectListProvider: { [1, 2] },
            pidProvider: { $0 == 1 ? 101 : 102 },
            bundleIDProvider: { $0 == 1 ? "com.example.idle" : "com.example.active" },
            processNameProvider: { $0 == 101 ? "IdleProc" : "ActiveProc" },
            isRunningProvider: { $0 == 2 },
            isRunningOutputProvider: { $0 == 2 }
        )

        #expect(result.count == 1)
        #expect(result[0].pid == 102)
        #expect(result[0].name == "ActiveProc")
        #expect(result[0].bundleID == "com.example.active")
    }

    @Test("readProcessName resolves current process name and returns nil for invalid PIDs")
    func readProcessNameCurrentAndInvalid() {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let name = AudioProcessCatalog.readProcessName(for: currentPID)
        #expect(name != nil)
        #expect(name?.isEmpty == false)
        #expect(AudioProcessCatalog.readProcessName(for: 0) == nil)
        #expect(AudioProcessCatalog.readProcessName(for: -1) == nil)
        #expect(AudioProcessCatalog.readProcessName(for: pid_t.max) == nil)
    }

    @Test("AudioProcessListObserver registers once, forwards changes, handles failure, and cleans up on stop/deinit")
    func processListObserverLifecycle() {
        let backend = MockLiveCaptureHALListenerBackend()
        let counter = ProcessObserverCounter()

        do {
            let observer = AudioProcessListObserver(listenerBackend: backend) {
                counter.increment()
            }
            observer.start()
            observer.start()
            #expect(backend.activeCount == 1)
            #expect(
                backend.hasListener(
                    objectID: AudioObjectID(kAudioObjectSystemObject),
                    selector: kAudioHardwarePropertyProcessObjectList,
                    scope: kAudioObjectPropertyScopeGlobal
                )
            )

            backend.fire(
                objectID: AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyProcessObjectList
            )
            #expect(counter.value == 1)

            // Capture handler before stop to verify late callback suppression.
            let lateHandler = backend.handler(
                objectID: AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyProcessObjectList
            )
            observer.stop()
            observer.stop()
            #expect(backend.activeCount == 0)
            #expect(backend.removedCount == 1)

            lateHandler?()
            #expect(counter.value == 1)

            // Failed addListener must not leave observer in observing state.
            backend.shouldFailAdd = true
            observer.start()
            #expect(backend.activeCount == 0)
            backend.shouldFailAdd = false

            // Re-starting after failure succeeds, and deinit cleans up automatically.
            observer.start()
            #expect(backend.activeCount == 1)
        }

        #expect(backend.activeCount == 0)
        #expect(backend.removedCount == 2)
    }

    @Test("AudioProcessListObserver rolls back listener if stop races with start")
    func processListObserverStopDuringStartRollsBack() {
        let backend = MockLiveCaptureHALListenerBackend()
        let observer = AudioProcessListObserver(listenerBackend: backend) {}
        backend.onAddListener = { _ in
            observer.stop()
        }

        observer.start()
        #expect(backend.activeCount == 0)
        #expect(backend.removedCount == 1)
    }
}

private final class ProcessObserverCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

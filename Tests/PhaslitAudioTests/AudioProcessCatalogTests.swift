import CoreAudio
import Testing
@testable import PhaslitAudio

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
}

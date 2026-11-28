import Foundation
import Observation
import PhaslitAudio

@MainActor
@Observable
final class PassthroughViewModel {
    private(set) var processes: [AudioProcess] = []
    var selectedSource: AudioCaptureSource = .systemAudio
    private(set) var engineState: AudioEngineState = .stopped
    private(set) var errorMessage: String?

    private let engine: ProcessTapAudioEngine
    private var processObserver: AudioProcessListObserver?

    init(engine: ProcessTapAudioEngine = ProcessTapAudioEngine()) {
        self.engine = engine
    }

    var isRunning: Bool {
        engineState.isRunning
    }

    var activeOutputDeviceName: String? {
        switch engineState {
        case .stopped:
            return nil
        case .running(_, let outputDevice):
            return outputDevice.name
        }
    }

    var activeSourceName: String? {
        switch engineState {
        case .stopped:
            return nil
        case .running(let source, _):
            return source.displayName
        }
    }

    func startObservingProcesses() {
        refreshProcesses()
        guard processObserver == nil else {
            return
        }
        let observer = AudioProcessListObserver { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshProcesses()
            }
        }
        observer.start()
        processObserver = observer
    }

    func stopObservingProcesses() {
        processObserver?.stop()
        processObserver = nil
    }

    func refreshProcesses() {
        do {
            let fetched = try AudioProcessCatalog.fetchProcesses()
            processes = fetched

            if case .process(let selected) = selectedSource {
                if let updated = fetched.first(where: { $0.id == selected.id }) {
                    selectedSource = .process(updated)
                } else if !isRunning {
                    selectedSource = .systemAudio
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func selectSource(_ source: AudioCaptureSource) {
        let previous = selectedSource
        selectedSource = source
        if isRunning, previous != source {
            start()
        }
    }

    func start() {
        errorMessage = nil
        do {
            _ = try engine.start(source: selectedSource)
            engineState = engine.state
        } catch {
            engineState = engine.state
            errorMessage = error.localizedDescription
        }
    }

    func stop() {
        engine.stop()
        engineState = engine.state
    }

    func toggleCapture() {
        if isRunning {
            stop()
        } else {
            start()
        }
    }

    /// Synchronously stops capture and observers during application termination so no tap remains muted.
    func shutdown() {
        stopObservingProcesses()
        engine.stop()
        engineState = .stopped
    }
}

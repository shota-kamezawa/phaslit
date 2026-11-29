import Foundation
import Observation
import PhaslitAudio
import PhaslitDSP

/// High-level operational status displayed in the main window.
enum OperationalStatus: Equatable, Sendable {
    case stopped
    case active
    case bypassed

    var label: String {
        switch self {
        case .stopped:
            return "停止中"
        case .active:
            return "稼働中"
        case .bypassed:
            return "バイパス中"
        }
    }
}

/// Main window state and real-time DSP parameter coordinator.
///
/// All parameter mutations are sanitized via `SpatialParameters` and published lock-free
/// to `SpatialParameterStore` so the real-time audio IO thread picks them up without blocking.
@MainActor
@Observable
final class PhaslitViewModel {
    typealias ProcessListFetcher = @Sendable () throws -> [AudioProcess]
    typealias ProcessListObserverStarter = @MainActor (@escaping @Sendable () -> Void) -> () -> Void

    private static let centerSnapTolerance: Float = 0.005

    private(set) var processes: [AudioProcess] = []
    private(set) var selectedSource: AudioCaptureSource = .systemAudio
    private(set) var engineState: AudioEngineState = .stopped
    private(set) var errorMessage: String?
    private(set) var parameters: SpatialParameters

    let parameterStore: SpatialParameterStore

    private let engine: ProcessTapAudioEngine
    private let processFetcher: ProcessListFetcher
    private let observerStarter: ProcessListObserverStarter
    private var stopObserver: (() -> Void)?

    convenience init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        initialParameters: SpatialParameters = SpatialParameters()
    ) {
        let store = SpatialParameterStore(initial: initialParameters)
        let engine = ProcessTapAudioEngine(
            dspConfiguration: dspConfiguration,
            parameterStore: store
        )
        self.init(engine: engine, parameterStore: store)
    }

    init(
        engine: ProcessTapAudioEngine,
        parameterStore: SpatialParameterStore,
        processFetcher: @escaping ProcessListFetcher = { try AudioProcessCatalog.fetchProcesses() },
        observerStarter: @escaping ProcessListObserverStarter = PhaslitViewModel.defaultObserverStarter
    ) {
        self.engine = engine
        self.parameterStore = parameterStore
        self.parameters = parameterStore.load()
        self.engineState = engine.state
        self.processFetcher = processFetcher
        self.observerStarter = observerStarter
    }

    // MARK: - Derived Status

    var isRunning: Bool {
        engineState.isRunning
    }

    var operationalStatus: OperationalStatus {
        guard isRunning else {
            return .stopped
        }
        return parameters.bypass ? .bypassed : .active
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

    /// Returns the currently selected process if it is no longer present in `processes`
    /// so the source picker never loses its active selection tag.
    var orphanedSelectedProcess: AudioProcess? {
        guard case .process(let selected) = selectedSource else {
            return nil
        }
        if processes.contains(selected) {
            return nil
        }
        return selected
    }

    // MARK: - Real-Time DSP Parameters

    var pan: Float {
        get { parameters.pan }
        set { updateParameters { $0.pan = newValue } }
    }

    var width: Float {
        get { parameters.width }
        set { updateParameters { $0.width = newValue } }
    }

    var depth: Float {
        get { parameters.depth }
        set { updateParameters { $0.depth = newValue } }
    }

    var mode: SpatialIsolationMode {
        get { parameters.mode }
        set { updateParameters { $0.mode = newValue } }
    }

    var monoMonitor: Bool {
        get { parameters.monoMonitor }
        set { updateParameters { $0.monoMonitor = newValue } }
    }

    var bypass: Bool {
        get { parameters.bypass }
        set { updateParameters { $0.bypass = newValue } }
    }

    var isPanCentered: Bool {
        abs(parameters.pan) < Self.centerSnapTolerance
    }

    var formattedPan: String {
        Self.formatPan(parameters.pan)
    }

    var formattedWidth: String {
        Self.formatWidth(parameters.width)
    }

    var formattedDepth: String {
        Self.formatDepth(parameters.depth)
    }

    func resetPan() {
        pan = SpatialParameters.defaultPan
    }

    func toggleBypass() {
        bypass.toggle()
    }

    // MARK: - Process Discovery & Capture Lifecycle

    func startObservingProcesses() {
        refreshProcesses()
        guard stopObserver == nil else {
            return
        }
        stopObserver = observerStarter { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshProcesses()
            }
        }
    }

    func stopObservingProcesses() {
        stopObserver?()
        stopObserver = nil
    }

    func refreshProcesses() {
        do {
            let fetched = try processFetcher()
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
        // Ensure the latest UI parameters are visible to the newly created session immediately.
        parameterStore.store(parameters)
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

    func dismissError() {
        errorMessage = nil
    }

    /// Synchronously stops capture and observers during application termination so no tap remains muted.
    func shutdown() {
        stopObservingProcesses()
        engine.stop()
        engineState = .stopped
    }

    // MARK: - Formatting Helpers

    static func formatPan(_ pan: Float) -> String {
        if abs(pan) < centerSnapTolerance {
            return "C (0.00)"
        }
        if pan < 0 {
            return String(format: "L %.2f", abs(pan))
        }
        return String(format: "R %.2f", pan)
    }

    static func formatWidth(_ width: Float) -> String {
        String(format: "%.2f", width)
    }

    static func formatDepth(_ depth: Float) -> String {
        "\(Int((depth * 100.0).rounded()))%"
    }

    // MARK: - Private Helpers

    private func updateParameters(_ transform: (inout SpatialParameters) -> Void) {
        var next = parameters
        transform(&next)
        guard next != parameters else {
            return
        }
        parameters = next
        parameterStore.store(next)
    }

    private static func defaultObserverStarter(
        onChange: @escaping @Sendable () -> Void
    ) -> () -> Void {
        let observer = AudioProcessListObserver(onChange: onChange)
        observer.start()
        return {
            observer.stop()
        }
    }
}

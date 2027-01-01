import PhaslitApplication
import PhaslitLocalization
import SwiftUI

// MARK: - SurfaceCard

/// Unified card container providing consistent background fill, corner radius, 1 pt border, and inner padding.
struct SurfaceCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme

    let padding: EdgeInsets
    let alignment: Alignment
    let content: Content

    init(
        padding: EdgeInsets = EdgeInsets(
            top: DesignTokens.Spacing.md,
            leading: DesignTokens.Spacing.md,
            bottom: DesignTokens.Spacing.md,
            trailing: DesignTokens.Spacing.md
        ),
        alignment: Alignment = .topLeading,
        @ViewBuilder content: () -> Content
    ) {
        self.padding = padding
        self.alignment = alignment
        self.content = content()
    }

    init(
        horizontalPadding: CGFloat = DesignTokens.Spacing.md,
        verticalPadding: CGFloat = DesignTokens.Spacing.md,
        alignment: Alignment = .topLeading,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            padding: EdgeInsets(
                top: verticalPadding,
                leading: horizontalPadding,
                bottom: verticalPadding,
                trailing: horizontalPadding
            ),
            alignment: alignment,
            content: content
        )
    }

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: alignment)
            .background(
                DesignTokens.Surface.card(for: colorScheme),
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
            )
            .overlay {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                    .strokeBorder(
                        DesignTokens.Surface.borderSubtle(for: colorScheme),
                        lineWidth: DesignTokens.Radius.borderWidth
                    )
            }
    }
}

// MARK: - SectionHeader

/// Fixed-height card header row combining title, optional secondary subtitle, and a trailing action slot.
struct SectionHeader<Trailing: View>: View {
    let title: String
    let subtitle: String?
    let trailing: Trailing

    init(
        _ title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.xs) {
                Text(title)
                    .font(DesignTokens.Typography.sectionHeader)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(DesignTokens.Typography.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: DesignTokens.Spacing.xxs)
            trailing
        }
        .frame(minHeight: 22)
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(_ title: String, subtitle: String? = nil) {
        self.init(title, subtitle: subtitle) {
            EmptyView()
        }
    }
}

// MARK: - ParameterSliderRow

/// Standardized DSP/control slider row with monospaced numeric readout and an optional
/// always-allocated reset button that disables rather than disappearing at default values.
struct ParameterSliderRow<Value: BinaryFloatingPoint>: View where Value.Stride: BinaryFloatingPoint {
    let label: String
    @Binding var value: Value
    let range: ClosedRange<Value>
    let step: Value.Stride?
    let formattedValue: String
    let valueMinWidth: CGFloat
    let isDefault: Bool
    let resetTitle: String?
    let resetHelp: String?
    let onReset: (() -> Void)?
    let accessibilityLabel: String

    init(
        label: String,
        value: Binding<Value>,
        in range: ClosedRange<Value>,
        step: Value.Stride? = nil,
        formattedValue: String,
        valueMinWidth: CGFloat = DesignTokens.Typography.NumericMinWidth.pan,
        isDefault: Bool = true,
        resetTitle: String? = nil,
        resetHelp: String? = nil,
        onReset: (() -> Void)? = nil,
        accessibilityLabel: String? = nil
    ) {
        self.label = label
        self._value = value
        self.range = range
        self.step = step
        self.formattedValue = formattedValue
        self.valueMinWidth = valueMinWidth
        self.isDefault = isDefault
        self.resetTitle = resetTitle
        self.resetHelp = resetHelp
        self.onReset = onReset
        self.accessibilityLabel = accessibilityLabel ?? label
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text(label)
                    .font(DesignTokens.Typography.parameterLabel)
                    .lineLimit(1)
                Spacer(minLength: DesignTokens.Spacing.xxs)
                Text(formattedValue)
                    .font(DesignTokens.Typography.numericCaption)
                    .foregroundStyle(isDefault ? .secondary : .primary)
                    .lineLimit(1)
                    .frame(minWidth: valueMinWidth, alignment: .trailing)

                if let resetTitle, let onReset {
                    Button(resetTitle) {
                        onReset()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isDefault)
                    .help(resetHelp ?? PhaslitL10n.format("parameter.reset.defaultHelp", label))
                    .accessibilityLabel(resetHelp ?? PhaslitL10n.format("parameter.reset.defaultHelp", label))
                }
            }

            sliderControl
                .controlSize(.small)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityValue(formattedValue)
        }
    }

    @ViewBuilder
    private var sliderControl: some View {
        if let step, step > 0 {
            Slider(value: $value, in: range, step: step)
        } else {
            Slider(value: $value, in: range)
        }
    }
}

// MARK: - HorizontalAxisTicksView

/// Positions horizontal axis tick labels so intermediate ticks (including center `0`/`C`)
/// align strictly to their fractional plot coordinates even when edge labels have unequal widths.
struct HorizontalAxisTicksView: View {
    let labels: [String]

    var body: some View {
        Text(labels.first ?? "0")
            .lineLimit(1)
            .hidden()
            .frame(maxWidth: .infinity)
            .overlay {
                GeometryReader { proxy in
                    let width = proxy.size.width
                    let height = proxy.size.height
                    let count = labels.count
                    ForEach(Array(labels.enumerated()), id: \.offset) { index, label in
                        tickLabel(label, index: index, count: count, width: width, height: height)
                    }
                }
            }
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func tickLabel(_ label: String, index: Int, count: Int, width: CGFloat, height: CGFloat) -> some View {
        if count <= 1 {
            Text(label)
                .lineLimit(1)
                .position(x: width * 0.5, y: height * 0.5)
        } else if index == 0 {
            Text(label)
                .lineLimit(1)
                .frame(width: width, height: height, alignment: .leading)
        } else if index == count - 1 {
            Text(label)
                .lineLimit(1)
                .frame(width: width, height: height, alignment: .trailing)
        } else {
            let fraction = CGFloat(index) / CGFloat(count - 1)
            Text(label)
                .lineLimit(1)
                .position(x: width * fraction, y: height * 0.5)
        }
    }
}

// MARK: - StatusBadge

/// Fixed-width operational status badge pairing color, icon/shape, and unified text label
/// so header layout never shifts when status text changes.
struct StatusBadge: View {
    @Environment(\.colorScheme) private var colorScheme

    let status: OperationalStatus
    let fixedWidth: CGFloat

    init(
        status: OperationalStatus,
        fixedWidth: CGFloat = DesignTokens.Layout.statusBadgeWidth
    ) {
        self.status = status
        self.fixedWidth = fixedWidth
    }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            statusIndicator
                .frame(width: 12, height: 12, alignment: .center)
            Text(status.label)
                .font(.caption.weight(.medium))
                .foregroundStyle(status == .stopped ? .secondary : .primary)
                .lineLimit(1)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .frame(width: fixedWidth, height: 24, alignment: .center)
        .background(
            DesignTokens.Status.badgeBackground(for: status, colorScheme: colorScheme),
            in: Capsule()
        )
        .overlay {
            Capsule()
                .strokeBorder(
                    DesignTokens.Status.tint(for: status).opacity(status == .stopped ? 0.25 : 0.45),
                    lineWidth: DesignTokens.Radius.borderWidth
                )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(PhaslitL10n.string("status.accessibility"))
        .accessibilityValue(status.label)
    }

    @ViewBuilder
    private var statusIndicator: some View {
        let tint = DesignTokens.Status.tint(for: status)
        if status == .reconfiguring {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.7)
        } else {
            Image(systemName: DesignTokens.Status.symbolName(for: status))
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(tint)
        }
    }
}

// MARK: - FloatingNoticeOverlay

/// Priority level for VoiceOver announcements emitted by `FloatingNoticeOverlay`.
enum FloatingNoticeAnnouncementPriority: Equatable, Sendable {
    case `default`
    case high
}

/// Thread-safe one-shot main-run-loop timer that invalidates automatically on deinit.
private final class OneShotMainRunLoopTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: Timer?

    deinit {
        cancel()
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timer != nil
    }

    func schedule(after delay: TimeInterval, handler: @escaping @MainActor () -> Void) {
        cancel()
        guard delay.isFinite, delay > 0 else {
            return
        }
        let next = Timer(timeInterval: delay, repeats: false) { [weak self] firedTimer in
            self?.clearReference(matching: firedTimer)
            MainActor.assumeIsolated {
                handler()
            }
        }
        lock.lock()
        timer = next
        lock.unlock()
        RunLoop.main.add(next, forMode: .common)
    }

    func cancel() {
        lock.lock()
        let current = timer
        timer = nil
        lock.unlock()
        current?.invalidate()
    }

    private func clearReference(matching firedTimer: Timer) {
        lock.lock()
        if timer === firedTimer {
            timer = nil
        }
        lock.unlock()
    }
}

/// Observable UI state controlling `FloatingNoticeOverlay` popover visibility,
/// 4.0-second auto-dismiss scheduling (paused during hover or VoiceOver focus),
/// and VoiceOver announcements (`docs/design.md` Section 4).
@MainActor
@Observable
final class FloatingNoticeOverlayUIState {
    typealias AnnouncementPoster = @MainActor (String, FloatingNoticeAnnouncementPriority) -> Void

    static let defaultAutoDismissDuration: TimeInterval = 4.0

    var isErrorDetailPresented: Bool
    private(set) var isNoticeHovered: Bool = false
    private(set) var isNoticeAccessibilityFocused: Bool = false

    let autoDismissDuration: TimeInterval

    @ObservationIgnored private let announcementPoster: AnnouncementPoster
    @ObservationIgnored private let autoDismissTimer = OneShotMainRunLoopTimer()
    @ObservationIgnored private var currentStatusNotice: String?
    @ObservationIgnored private var currentErrorMessage: String?
    @ObservationIgnored private var currentUpdateTagName: String?
    @ObservationIgnored private var onAutoDismissNotice: (@MainActor () -> Void)?

    var isAutoDismissPaused: Bool {
        isNoticeHovered || isNoticeAccessibilityFocused
    }

    var isAutoDismissScheduled: Bool {
        autoDismissTimer.isActive
    }

    init(
        isErrorDetailPresented: Bool = false,
        autoDismissDuration: TimeInterval = FloatingNoticeOverlayUIState.defaultAutoDismissDuration,
        announcementPoster: @escaping AnnouncementPoster = FloatingNoticeOverlayUIState.defaultAnnouncementPoster
    ) {
        self.isErrorDetailPresented = isErrorDetailPresented
        self.autoDismissDuration = autoDismissDuration
        self.announcementPoster = announcementPoster
    }

    static func defaultAnnouncementPoster(
        _ message: String,
        priority: FloatingNoticeAnnouncementPriority
    ) {
        var attributed = AttributedString(message)
        attributed.accessibilitySpeechAnnouncementPriority = priority == .high ? .high : .default
        AccessibilityNotification.Announcement(attributed).post()
    }

    func syncStatusNotice(
        _ statusNotice: String?,
        onAutoDismiss: @escaping @MainActor () -> Void
    ) {
        let normalized = Self.normalize(statusNotice)
        onAutoDismissNotice = onAutoDismiss

        guard normalized != currentStatusNotice else {
            if normalized != nil, !isAutoDismissPaused, !autoDismissTimer.isActive {
                scheduleAutoDismiss()
            }
            return
        }

        currentStatusNotice = normalized
        autoDismissTimer.cancel()

        if let normalized {
            announcementPoster(normalized, .default)
            if !isAutoDismissPaused {
                scheduleAutoDismiss()
            }
        } else {
            isNoticeHovered = false
            isNoticeAccessibilityFocused = false
        }
    }

    func syncErrorMessage(_ errorMessage: String?) {
        let normalized = Self.normalize(errorMessage)
        guard normalized != currentErrorMessage else {
            return
        }

        currentErrorMessage = normalized
        if let normalized {
            announcementPoster(normalized, .high)
        } else {
            isErrorDetailPresented = false
        }
    }

    func syncAvailableUpdate(_ availableUpdate: AvailableAppUpdate?) {
        let nextTag = availableUpdate?.tagName
        guard nextTag != currentUpdateTagName else {
            return
        }
        currentUpdateTagName = nextTag
        if let nextTag {
            announcementPoster(
                PhaslitL10n.format("update.notice.available.message", nextTag),
                .default
            )
        }
    }

    func setNoticeHovered(_ hovering: Bool) {
        guard isNoticeHovered != hovering else {
            return
        }
        isNoticeHovered = hovering
        updateTimerForPauseState()
    }

    func setNoticeAccessibilityFocused(_ focused: Bool) {
        guard isNoticeAccessibilityFocused != focused else {
            return
        }
        isNoticeAccessibilityFocused = focused
        updateTimerForPauseState()
    }

    func cancelAutoDismiss() {
        autoDismissTimer.cancel()
    }

    private func updateTimerForPauseState() {
        if isAutoDismissPaused {
            autoDismissTimer.cancel()
        } else if currentStatusNotice != nil {
            scheduleAutoDismiss()
        }
    }

    private func scheduleAutoDismiss() {
        autoDismissTimer.schedule(after: autoDismissDuration) { [weak self] in
            guard let self, !self.isAutoDismissPaused, self.currentStatusNotice != nil else {
                return
            }
            self.onAutoDismissNotice?()
        }
    }

    private static func normalize(_ value: String?) -> String? {
        guard let value, !value.isEmpty else {
            return nil
        }
        return value
    }
}

/// Non-displacing bottom-right overlay stacking at most two notices with priority
/// error > update available > transient status notice.
struct FloatingNoticeOverlay: View {
    @Environment(\.colorScheme) private var colorScheme
    @AccessibilityFocusState private var isStatusNoticeAccessibilityFocused: Bool

    let statusNotice: String?
    let errorMessage: String?
    let errorRecoverySuggestion: String?
    let availableUpdate: AvailableAppUpdate?
    let maxWidth: CGFloat
    let isErrorDetailPresented: Binding<Bool>
    let onDismissNotice: @MainActor () -> Void
    let onDismissError: @MainActor () -> Void
    let onOpenUpdateReleasePage: @MainActor () -> Void
    let onDismissUpdateNotice: @MainActor () -> Void
    let onNoticeHoverChanged: ((Bool) -> Void)?
    private let uiState: FloatingNoticeOverlayUIState?

    init(
        statusNotice: String? = nil,
        errorMessage: String? = nil,
        errorRecoverySuggestion: String? = nil,
        availableUpdate: AvailableAppUpdate? = nil,
        maxWidth: CGFloat = DesignTokens.Layout.overlayMaxWidth,
        isErrorDetailPresented: Binding<Bool> = .constant(false),
        onDismissNotice: @escaping @MainActor () -> Void = {},
        onDismissError: @escaping @MainActor () -> Void = {},
        onOpenUpdateReleasePage: @escaping @MainActor () -> Void = {},
        onDismissUpdateNotice: @escaping @MainActor () -> Void = {},
        onNoticeHoverChanged: ((Bool) -> Void)? = nil
    ) {
        self.statusNotice = statusNotice
        self.errorMessage = errorMessage
        self.errorRecoverySuggestion = errorRecoverySuggestion
        self.availableUpdate = availableUpdate
        self.maxWidth = maxWidth
        self.isErrorDetailPresented = isErrorDetailPresented
        self.onDismissNotice = onDismissNotice
        self.onDismissError = onDismissError
        self.onOpenUpdateReleasePage = onOpenUpdateReleasePage
        self.onDismissUpdateNotice = onDismissUpdateNotice
        self.onNoticeHoverChanged = onNoticeHoverChanged
        self.uiState = nil
    }

    init(
        statusNotice: String? = nil,
        errorMessage: String? = nil,
        errorRecoverySuggestion: String? = nil,
        availableUpdate: AvailableAppUpdate? = nil,
        maxWidth: CGFloat = DesignTokens.Layout.overlayMaxWidth,
        uiState: FloatingNoticeOverlayUIState,
        onDismissNotice: @escaping @MainActor () -> Void = {},
        onDismissError: @escaping @MainActor () -> Void = {},
        onOpenUpdateReleasePage: @escaping @MainActor () -> Void = {},
        onDismissUpdateNotice: @escaping @MainActor () -> Void = {},
        onNoticeHoverChanged: ((Bool) -> Void)? = nil
    ) {
        self.statusNotice = statusNotice
        self.errorMessage = errorMessage
        self.errorRecoverySuggestion = errorRecoverySuggestion
        self.availableUpdate = availableUpdate
        self.maxWidth = maxWidth
        self.isErrorDetailPresented = Binding(
            get: { uiState.isErrorDetailPresented },
            set: { uiState.isErrorDetailPresented = $0 }
        )
        self.onDismissNotice = onDismissNotice
        self.onDismissError = onDismissError
        self.onOpenUpdateReleasePage = onOpenUpdateReleasePage
        self.onDismissUpdateNotice = onDismissUpdateNotice
        self.onNoticeHoverChanged = onNoticeHoverChanged
        self.uiState = uiState
    }

    /// Indicates whether at least one overlay item is currently visible.
    var hasVisibleItem: Bool {
        normalizedStatusNotice != nil || normalizedErrorMessage != nil || availableUpdate != nil
    }

    private var normalizedStatusNotice: String? {
        guard let statusNotice, !statusNotice.isEmpty else {
            return nil
        }
        return statusNotice
    }

    private var normalizedErrorMessage: String? {
        guard let errorMessage, !errorMessage.isEmpty else {
            return nil
        }
        return errorMessage
    }

    var body: some View {
        let showError = normalizedErrorMessage != nil
        let showUpdate = availableUpdate != nil
        let showStatus = normalizedStatusNotice != nil && !(showError && showUpdate)

        ZStack(alignment: .bottomTrailing) {
            Color.clear
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)

            if hasVisibleItem {
                VStack(alignment: .trailing, spacing: DesignTokens.Layout.overlayStackSpacing) {
                    if showUpdate, let update = availableUpdate {
                        updateNoticeToast(update: update)
                            .reportMainWindowLayoutFrame("updateNoticeBanner")
                    }
                    if showStatus, let notice = normalizedStatusNotice {
                        statusNoticeToast(message: notice)
                            .reportMainWindowLayoutFrame("statusNoticeBanner")
                    }
                    if showError, let error = normalizedErrorMessage {
                        errorToast(message: error, recoverySuggestion: errorRecoverySuggestion)
                            .reportMainWindowLayoutFrame("errorNoticeBanner")
                    }
                }
                .frame(maxWidth: maxWidth, alignment: .trailing)
            }
        }
        .allowsHitTesting(hasVisibleItem)
        .onAppear {
            uiState?.syncStatusNotice(normalizedStatusNotice, onAutoDismiss: onDismissNotice)
            uiState?.syncErrorMessage(normalizedErrorMessage)
            uiState?.syncAvailableUpdate(availableUpdate)
        }
        .onChange(of: normalizedStatusNotice) { _, nextNotice in
            uiState?.syncStatusNotice(nextNotice, onAutoDismiss: onDismissNotice)
        }
        .onChange(of: normalizedErrorMessage) { _, nextError in
            uiState?.syncErrorMessage(nextError)
            if nextError == nil {
                isErrorDetailPresented.wrappedValue = false
            }
        }
        .onChange(of: availableUpdate) { _, nextUpdate in
            uiState?.syncAvailableUpdate(nextUpdate)
        }
        .onDisappear {
            uiState?.cancelAutoDismiss()
        }
    }

    private func updateNoticeToast(update: AvailableAppUpdate) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(DesignTokens.Status.notice)
                .font(.subheadline)
            VStack(alignment: .leading, spacing: 2) {
                Text(PhaslitL10n.string("update.notice.available.title"))
                    .font(DesignTokens.Typography.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(PhaslitL10n.format("update.notice.available.message", update.tagName))
                    .font(DesignTokens.Typography.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: DesignTokens.Spacing.xxs)
            Button(PhaslitL10n.string("update.notice.openRelease")) {
                onOpenUpdateReleasePage()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
            .accessibilityLabel(PhaslitL10n.format("update.notice.openRelease.accessibility", update.tagName))
            Button {
                onDismissUpdateNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(PhaslitL10n.string("common.close"))
            .accessibilityLabel(PhaslitL10n.string("update.notice.dismiss.accessibility"))
        }
        .padding(DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            DesignTokens.Surface.elevatedMaterial,
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.overlay)
        )
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.overlay)
                .strokeBorder(
                    DesignTokens.Status.notice.opacity(colorScheme == .dark ? 0.65 : 0.45),
                    lineWidth: DesignTokens.Radius.borderWidth
                )
        }
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 8, y: 3)
    }

    private func statusNoticeToast(message: String) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(DesignTokens.Status.notice)
                .font(.subheadline)
            Text(message)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DesignTokens.Spacing.xxs)
            Button {
                onDismissNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(PhaslitL10n.string("common.close"))
            .accessibilityLabel(PhaslitL10n.string("notice.dismiss.accessibility"))
        }
        .padding(DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            DesignTokens.Surface.elevatedMaterial,
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.overlay)
        )
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.overlay)
                .strokeBorder(
                    DesignTokens.Status.notice.opacity(colorScheme == .dark ? 0.55 : 0.4),
                    lineWidth: DesignTokens.Radius.borderWidth
                )
        }
        .accessibilityFocused($isStatusNoticeAccessibilityFocused)
        .onChange(of: isStatusNoticeAccessibilityFocused) { _, focused in
            uiState?.setNoticeAccessibilityFocused(focused)
        }
        .onHover { isHovering in
            uiState?.setNoticeHovered(isHovering)
            onNoticeHoverChanged?(isHovering)
        }
        .onDisappear {
            uiState?.setNoticeHovered(false)
            uiState?.setNoticeAccessibilityFocused(false)
        }
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 8, y: 3)
    }

    private func errorToast(message: String, recoverySuggestion: String?) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DesignTokens.Status.error)
                .font(.subheadline)
            Text(message)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DesignTokens.Spacing.xxs)
            Button(PhaslitL10n.string("error.details.button")) {
                isErrorDetailPresented.wrappedValue.toggle()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .accessibilityLabel(PhaslitL10n.string("error.details.accessibility"))
            .popover(isPresented: isErrorDetailPresented, arrowEdge: .top) {
                errorDetailPopover(message: message, recoverySuggestion: recoverySuggestion)
            }
            Button {
                isErrorDetailPresented.wrappedValue = false
                onDismissError()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(PhaslitL10n.string("common.close"))
            .accessibilityLabel(PhaslitL10n.string("error.dismiss.accessibility"))
        }
        .padding(DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            DesignTokens.Surface.elevatedMaterial,
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.overlay)
        )
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.overlay)
                .strokeBorder(
                    DesignTokens.Status.error.opacity(colorScheme == .dark ? 0.65 : 0.45),
                    lineWidth: DesignTokens.Radius.borderWidth
                )
        }
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.4 : 0.14), radius: 10, y: 4)
    }

    private func errorDetailPopover(message: String, recoverySuggestion: String?) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Label(PhaslitL10n.string("error.details.title"), systemImage: "exclamationmark.triangle.fill")
                .font(DesignTokens.Typography.sectionHeader)
                .foregroundStyle(DesignTokens.Status.error)
            Text(message)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let recoverySuggestion, !recoverySuggestion.isEmpty {
                Divider()
                Text(recoverySuggestion)
                    .font(DesignTokens.Typography.caption2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(DesignTokens.Spacing.md)
        .frame(width: 320, alignment: .leading)
    }
}

// MARK: - SwiftUI Previews (Command Line Tools Compatible)

struct DesignComponents_Previews: PreviewProvider {
    static var previews: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                StatusBadge(status: .stopped)
                StatusBadge(status: .active)
                StatusBadge(status: .bypassed)
                StatusBadge(status: .reconfiguring)
                StatusBadge(status: .paused)
            }

            SurfaceCard {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    SectionHeader("Spatial DSP", subtitle: "24 dB/oct") {
                        Button("Reset") {}
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                    ParameterSliderRow(
                        label: "Pan",
                        value: .constant(-0.35),
                        in: -1.0...1.0,
                        formattedValue: "L35",
                        valueMinWidth: DesignTokens.Typography.NumericMinWidth.pan,
                        isDefault: false,
                        resetTitle: "Center",
                        onReset: {}
                    )
                    ParameterSliderRow(
                        label: "Gain",
                        value: .constant(3.5),
                        in: 0.0...12.0,
                        formattedValue: "+3.5 dB",
                        valueMinWidth: DesignTokens.Typography.NumericMinWidth.gain,
                        isDefault: false,
                        resetTitle: "0 dB",
                        onReset: {}
                    )
                }
            }

            FloatingNoticeOverlay(
                statusNotice: "Switched output to \"Studio Headphones\".",
                errorMessage: "Failed to reinitialize audio device.",
                errorRecoverySuggestion: "Check your output device connection and try again."
            )
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(width: 600)
    }
}

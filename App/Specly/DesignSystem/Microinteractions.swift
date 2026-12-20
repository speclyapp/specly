import AppKit
import Observation
import SwiftUI

// MARK: - Production Guard

/// Determines when a request requires hold-to-confirm protection (Production write methods).
enum ProductionGuard {
    private static let writeMethods: Set<String> = ["POST", "PUT", "PATCH", "DELETE"]

    static func isWriteMethod(_ method: String) -> Bool {
        writeMethods.contains(method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
    }

    static func isWriteMethod(_ method: HTTPMethod) -> Bool {
        switch method {
        case .POST, .PUT, .PATCH, .DELETE: true
        default: false
        }
    }

    @MainActor
    static func requiresHold(
        environment: EnvironmentKind,
        method: HTTPMethod,
        mode: AppSettings.ProductionGuardMode = AppSettings.shared.productionGuardMode
    ) -> Bool {
        guard mode != .off else { return false }
        return environment == .production && isWriteMethod(method)
    }

    static func requiresHold(baseURL: String, method: String) -> Bool {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return EnvironmentKind(baseURL: trimmed) == .production && isWriteMethod(method)
    }

    /// Evaluates whether a live request requires hold-to-send protection based on the user's
    /// Production Guard mode (`Smart`, `Strict`, or `Off`), the active environment name, and the
    /// resolved target URL.
    @MainActor
    static func requiresHold(
        environmentName: String?,
        targetURL: String,
        method: String,
        mode: AppSettings.ProductionGuardMode = AppSettings.shared.productionGuardMode
    ) -> Bool {
        let upper = method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard isWriteMethod(upper) else { return false }
        let envIsProd = environmentName?.lowercased().contains("prod") ?? false
        let trimmedURL = targetURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlIsProd = !trimmedURL.isEmpty && EnvironmentKind(baseURL: trimmedURL) == .production

        switch mode {
        case .off:
            return false
        case .strict:
            return envIsProd || urlIsProd
        case .smart:
            if envIsProd { return true }
            if upper == "DELETE" { return urlIsProd }
            return false
        }
    }
}

// MARK: - Hold-to-confirm button

/// Guarded action button for destructive or Production write operations.
///
/// Motion purpose & frequency (kn-motion): a few times a day / rare. Holding for
/// `Motion.holdConfirmDuration` (~0.55 s) sweeps a leading-edge meter fill across the button
/// without changing its layout frame (Zero-CLS). Releasing early retracts smoothly via `Motion.fill`.
/// Keyboard focus, VoiceOver activation, `shortcut`, and Reduce Motion quick-click fall back to a
/// safe native confirmation alert so no accidental single click or keypress fires the action.
struct HoldToConfirmButton: View {
    let title: String
    var systemImage: String = "exclamationmark.shield.fill"
    var size: SpeclyButtonStyle.Size = .regular
    /// Soft-blocked state (keeps tooltip readable, like the regular Send button).
    var isBlocked: Bool = false
    var confirmDialogTitle: String = String(localized: "Send write request to Production?")
    var confirmDialogMessage: String = String(localized: "This request modifies data in Production. Confirm to continue.")
    var confirmActionTitle: String = String(localized: "Send to Production")
    var helpText: String = ""
    var accessibilityHintText: String = ""
    var shortcut: KeyboardShortcut? = nil
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled

    @State private var isHolding = false
    @State private var fillProgress: CGFloat = 0
    @State private var activeHoldID: UUID?
    @State private var holdTask: Task<Void, Never>?
    @State private var confirmedNonce = 0
    @State private var recentlyConfirmed = false
    @State private var confirmResetTask: Task<Void, Never>?
    @State private var showingConfirmAlert = false
    @State private var controlSize: CGSize = .zero

    private var canInteract: Bool { isEnabled && !isBlocked }

    private var cornerRadius: CGFloat {
        size == .large ? Radius.m : Radius.s
    }

    private var minHeight: CGFloat {
        switch size {
        case .small: 24
        case .regular: 28
        case .large: 36
        }
    }

    private var horizontalPadding: CGFloat {
        switch size {
        case .small: Space.s
        case .regular: Space.m
        case .large: Space.l
        }
    }

    private var labelFont: Font {
        size == .small ? Typo.callout.weight(.medium) : Typo.body.weight(.medium)
    }

    private var iconSize: CGFloat {
        size == .small ? 10 : 11
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        baseButton(shape: shape)
            .highPriorityGesture(holdGesture)
            .opacity(canInteract ? 1 : 0.45)
            // Filled/outlined button press scale: 0.97 quick down, springy up (kn-motion rule 10).
            .scaleEffect(isHolding ? 0.97 : 1)
            .motion(isHolding ? Motion.fast : Motion.land, value: isHolding)
            .help(helpText)
            .accessibilityLabel(title)
            .accessibilityHint(accessibilityHintText.isEmpty
                               ? String(localized: "Protected Production write action. Press to confirm before sending.")
                               : accessibilityHintText)
            .alert(confirmDialogTitle, isPresented: $showingConfirmAlert) {
                Button(confirmActionTitle, role: .destructive) { commitAction() }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                Text(verbatim: confirmDialogMessage)
            }
            .onDisappear {
                holdTask?.cancel()
                confirmResetTask?.cancel()
            }
    }

    @ViewBuilder
    private func baseButton(shape: RoundedRectangle) -> some View {
        let button = Button {
            guard canInteract else { return }
            showingConfirmAlert = true
        } label: {
            surface(shape: shape)
        }
        .buttonStyle(.plain)

        if let shortcut {
            button.keyboardShortcut(shortcut)
        } else {
            button
        }
    }

    private func surface(shape: RoundedRectangle) -> some View {
        ZStack {
            // Base state: semantic badSoft surface with bad ink (> 4.5:1 across all four appearances).
            labelContent(foreground: Palette.bad.color)
                .background(Palette.badSoft.color, in: shape)

            // Leading-edge progress fill: contrast-matched inverted ink swept via transform mask only.
            // Per kn-motion section 4, a bar that grows from its leading edge is a meter, not a surface.
            labelContent(foreground: Palette.pane.color)
                .background(Palette.bad.color, in: shape)
                .mask {
                    Rectangle()
                        .scaleEffect(x: max(0.0001, fillProgress), y: 1, anchor: .leading)
                }
                .opacity(fillProgress > 0.001 ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                Palette.bad.color.opacity(contrast == .increased ? 0.8 : 0.35),
                lineWidth: contrast == .increased ? 1.5 : 1
            )
        }
        .contentShape(shape)
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { controlSize = proxy.size }
                    .onChange(of: proxy.size) { _, newSize in controlSize = newSize }
            }
        }
    }

    private func labelContent(foreground: Color) -> some View {
        HStack(spacing: Space.xs + Space.xxs) {
            iconView
                .frame(width: 12, height: 12)
            Text(verbatim: title)
                .lineLimit(1)
                .fixedSize()
        }
        .font(labelFont)
        .foregroundStyle(foreground)
        .padding(.horizontal, horizontalPadding)
        .frame(minHeight: minHeight)
    }

    @ViewBuilder
    private var iconView: some View {
        let symbolName = recentlyConfirmed ? "checkmark" : systemImage
        if reduceMotion {
            Image(systemName: symbolName)
                .font(.system(size: iconSize, weight: .semibold))
        } else {
            Image(systemName: symbolName)
                .font(.system(size: iconSize, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: confirmedNonce)
        }
    }

    private var holdGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard canInteract else { return }
                let inside = isInsideBounds(value.location)
                if activeHoldID == nil {
                    guard inside else { return }
                    beginHold()
                } else if !inside {
                    cancelHold()
                }
            }
            .onEnded { value in
                guard activeHoldID != nil else { return }
                let inside = isInsideBounds(value.location)
                cancelHold()
                // Under Reduce Motion, a quick click opens the safe confirmation dialog instead
                // of requiring a silent blind hold.
                if reduceMotion && inside && canInteract {
                    showingConfirmAlert = true
                }
            }
    }

    private func isInsideBounds(_ point: CGPoint) -> Bool {
        guard controlSize.width > 0, controlSize.height > 0 else { return true }
        let tolerance: CGFloat = 12
        let rect = CGRect(origin: .zero, size: controlSize).insetBy(dx: -tolerance, dy: -tolerance)
        return rect.contains(point)
    }

    private func beginHold() {
        holdTask?.cancel()
        let id = UUID()
        activeHoldID = id
        withMotion(Motion.fast) { isHolding = true }
        if !reduceMotion {
            withMotion(Motion.holdProgress) { fillProgress = 1 }
        }
        holdTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(Motion.holdConfirmDuration))
            guard !Task.isCancelled, activeHoldID == id else { return }
            activeHoldID = nil
            holdTask = nil
            withMotion(Motion.fast) { fillProgress = 0 }
            withMotion(Motion.land) { isHolding = false }
            commitAction()
        }
    }

    private func cancelHold() {
        activeHoldID = nil
        holdTask?.cancel()
        holdTask = nil
        withMotion(Motion.fill) { fillProgress = 0 }
        withMotion(Motion.land) { isHolding = false }
    }

    private func commitAction() {
        action()
        confirmedNonce += 1
        confirmResetTask?.cancel()
        withMotion(Motion.fast) { recentlyConfirmed = true }
        AccessibilityNotification.Announcement(String(localized: "Production request sent")).post()
        confirmResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(Motion.copyFeedbackDwell))
            guard !Task.isCancelled else { return }
            withMotion(Motion.fast) { recentlyConfirmed = false }
        }
    }
}

// MARK: - Copy action button

/// Spam-safe copy button that swaps its SF Symbol to a checkmark with a subtle bounce.
///
/// Motion purpose & frequency (kn-motion): rare confirm. Repeated clicks cancel and restart the
/// reset timer cleanly without getting stuck, and invoke `action` immediately at frame 0.
/// Width is locked across `title` and `copiedTitle` so neighboring toolbar controls never shift (Zero-CLS).
struct CopyActionButton: View {
    var title: String? = nil
    var copiedTitle: String = String(localized: "Copied")
    var symbol: String = "doc.on.doc"
    var kind: SpeclyButtonStyle.Kind = .ghost
    var size: SpeclyButtonStyle.Size = .small
    var helpText: String = ""
    var accessibilityLabelText: String
    var copiedAnnouncement: String = String(localized: "Copied")
    let action: () -> Bool

    init(
        title: String? = nil,
        copiedTitle: String = String(localized: "Copied"),
        symbol: String = "doc.on.doc",
        kind: SpeclyButtonStyle.Kind = .ghost,
        size: SpeclyButtonStyle.Size = .small,
        helpText: String = "",
        accessibilityLabel: String,
        copiedAnnouncement: String = String(localized: "Copied"),
        action: @escaping () -> Bool
    ) {
        self.title = title
        self.copiedTitle = copiedTitle
        self.symbol = symbol
        self.kind = kind
        self.size = size
        self.helpText = helpText
        self.accessibilityLabelText = accessibilityLabel
        self.copiedAnnouncement = copiedAnnouncement
        self.action = action
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false
    @State private var copyNonce = 0
    @State private var resetTask: Task<Void, Never>?

    private var iconSize: CGFloat {
        size == .small ? 11 : 12
    }

    var body: some View {
        Button {
            triggerCopy()
        } label: {
            HStack(spacing: Space.xs + Space.xxs) {
                symbolView
                    .frame(width: 12, height: 12)
                if let title {
                    // Both labels stay in the same ZStack so the button width never shifts.
                    ZStack {
                        Text(verbatim: title)
                            .opacity(copied ? 0 : 1)
                        Text(verbatim: copiedTitle)
                            .opacity(copied ? 1 : 0)
                    }
                    .lineLimit(1)
                    .fixedSize()
                    .motion(Motion.fast, value: copied)
                }
            }
        }
        .buttonStyle(.specly(kind, size: size))
        .help(helpText)
        .accessibilityLabel(copied ? copiedAnnouncement : accessibilityLabelText)
        .onDisappear { resetTask?.cancel() }
    }

    @ViewBuilder
    private var symbolView: some View {
        let name = copied ? "checkmark" : symbol
        if reduceMotion {
            iconImage(name: name)
        } else {
            iconImage(name: name)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: copyNonce)
        }
    }

    @ViewBuilder
    private func iconImage(name: String) -> some View {
        let image = Image(systemName: name)
            .font(.system(size: iconSize, weight: .medium))
        if copied {
            image.foregroundStyle(Palette.ok.color)
        } else {
            image
        }
    }

    private func triggerCopy() {
        // State and clipboard update immediately at frame 0 (kn-motion rule 11).
        guard action() else { return }
        SpeclyHaptics.levelChange()
        resetTask?.cancel()
        copyNonce += 1
        withMotion(Motion.fast) { copied = true }
        AccessibilityNotification.Announcement(copiedAnnouncement).post()
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(Motion.copyFeedbackDwell))
            guard !Task.isCancelled else { return }
            withMotion(Motion.fast) { copied = false }
        }
    }
}

// MARK: - State toast stack

/// One compact status notification in ``StateToastStack``.
struct StateToastItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let key: String
    var title: String
    var detail: String?
    var systemImage: String
    var tone: Tone
    var count: Int

    init(
        id: UUID = UUID(),
        key: String? = nil,
        title: String,
        detail: String? = nil,
        systemImage: String = "checkmark.circle.fill",
        tone: Tone = .ok,
        count: Int = 1
    ) {
        self.id = id
        self.key = key ?? title
        self.title = title
        self.detail = detail
        self.systemImage = systemImage
        self.tone = tone
        self.count = count
    }

    var accessibilityMessage: String {
        if let detail, !detail.isEmpty {
            return "\(title), \(detail)"
        }
        return title
    }
}

/// Manages a coalescing stack of transient status toasts without blocking interaction.
/// Hovering the deck fans out stacked cards and pauses auto-dismiss until the pointer leaves.
@MainActor
@Observable
final class StateToastCenter {
    private(set) var items: [StateToastItem] = []
    var isHovered = false
    private var dismissTasks: [UUID: Task<Void, Never>] = [:]
    let maxVisible: Int

    init(maxVisible: Int = 4) {
        self.maxVisible = max(1, maxVisible)
    }

    func push(
        _ title: String,
        detail: String? = nil,
        symbol: String = "checkmark.circle.fill",
        tone: Tone = .ok,
        key: String? = nil
    ) {
        let dedupeKey = key ?? title
        SpeclyHaptics.alignment()
        if let index = items.firstIndex(where: { $0.key == dedupeKey }) {
            let existingID = items[index].id
            var updated = items.remove(at: index)
            updated.title = title
            updated.detail = detail
            updated.systemImage = symbol
            updated.tone = tone
            updated.count += 1
            withAnimation(SpeclyTactileMotion.smooth) {
                items.insert(updated, at: 0)
            }
            scheduleDismiss(for: existingID)
            AccessibilityNotification.Announcement(updated.accessibilityMessage).post()
            return
        }

        let item = StateToastItem(key: dedupeKey, title: title, detail: detail, systemImage: symbol, tone: tone)
        withAnimation(SpeclyTactileMotion.smooth) {
            items.insert(item, at: 0)
            while items.count > maxVisible {
                let removed = items.removeLast()
                dismissTasks.removeValue(forKey: removed.id)?.cancel()
            }
        }
        scheduleDismiss(for: item.id)
        AccessibilityNotification.Announcement(item.accessibilityMessage).post()
    }

    func dismiss(_ id: UUID) {
        dismissTasks.removeValue(forKey: id)?.cancel()
        withAnimation(SpeclyTactileMotion.smooth) {
            items.removeAll { $0.id == id }
        }
    }

    func clearAll() {
        for task in dismissTasks.values { task.cancel() }
        dismissTasks.removeAll()
        withAnimation(SpeclyTactileMotion.smooth) {
            items.removeAll()
        }
    }

    private func scheduleDismiss(for id: UUID) {
        dismissTasks[id]?.cancel()
        dismissTasks[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Motion.toastDwell))
            guard let self, !Task.isCancelled else { return }
            while self.isHovered && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(350))
            }
            guard !Task.isCancelled else { return }
            self.dismiss(id)
        }
    }
}

/// Floating bottom-trailing stackable translucent macOS toast deck.
/// Compresses into a layered 3D card stack when idle, and fans out smoothly on pointer hover
/// while pausing auto-dismiss. Falls back to solid raised surfaces under Reduce Transparency.
struct StateToastStack: View {
    let items: [StateToastItem]
    var center: StateToastCenter? = nil
    var onDismiss: (UUID) -> Void = { _ in }

    @State private var localHovered = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(Theme.self) private var theme

    init(items: [StateToastItem], onDismiss: @escaping (UUID) -> Void = { _ in }) {
        self.items = items
        self.center = nil
        self.onDismiss = onDismiss
    }

    @MainActor
    init(center: StateToastCenter) {
        self.items = center.items
        self.center = center
        self.onDismiss = { center.dismiss($0) }
    }

    private var isExpanded: Bool {
        center?.isHovered ?? localHovered
    }

    private var toastTransition: AnyTransition {
        if reduceMotion { return .identity }
        return .asymmetric(
            insertion: .move(edge: .bottom).combined(with: .opacity).combined(with: .scale(scale: 0.94)),
            removal: .move(edge: .trailing).combined(with: .opacity)
        )
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let yOffset: CGFloat = isExpanded
                    ? -CGFloat(index) * 58
                    : -CGFloat(index) * 9
                let scale: CGFloat = isExpanded || reduceMotion
                    ? 1.0
                    : max(0.88, 1.0 - CGFloat(index) * 0.045)
                let opacity: Double = isExpanded
                    ? 1.0
                    : max(0.38, 1.0 - Double(index) * 0.24)

                toastCard(item)
                    .scaleEffect(scale, anchor: .bottom)
                    .offset(y: yOffset)
                    .opacity(opacity)
                    .zIndex(Double(items.count - index))
                    .transition(toastTransition)
            }
        }
        .padding(Space.l)
        .frame(minHeight: items.isEmpty ? 0 : (isExpanded ? CGFloat(items.count) * 58 + Space.xl : 64 + CGFloat(max(0, items.count - 1)) * 9), alignment: .bottomTrailing)
        .animation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.smooth, reduceMotion: reduceMotion), value: items)
        .animation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.smooth, reduceMotion: reduceMotion), value: isExpanded)
        .onHover { inside in
            withAnimation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.smooth, reduceMotion: reduceMotion)) {
                localHovered = inside
                center?.isHovered = inside
            }
        }
        .allowsHitTesting(!items.isEmpty)
    }

    private func toastCard(_ item: StateToastItem) -> some View {
        let solid = reduceTransparency || theme.simulateSolidSurfaces || theme.glassMode == .forceFallback
        return HStack(spacing: 10) {
            Image(systemName: item.systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(item.tone.foreground)
                .frame(width: 16, height: 16)
                .symbolEffect(.bounce, value: item.id)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: Space.xs) {
                    Text(verbatim: item.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Palette.ink.color)
                        .lineLimit(1)
                    if item.count > 1 {
                        Text(verbatim: "×\(item.count)")
                            .font(Typo.digits(10.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(Palette.muted.color)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Palette.selection.color, in: Capsule())
                    }
                }
                if let detail = item.detail, !detail.isEmpty {
                    Text(verbatim: detail)
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.muted.color)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: Space.s)

            Button {
                onDismiss(item.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Palette.faint.color)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help(String(localized: "Dismiss notification"))
            .accessibilityLabel(String(localized: "Dismiss \(item.title)"))
        }
        .padding(.horizontal, 13)
        .frame(width: 312, height: 50)
        .background {
            if solid {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Palette.raised.color)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Palette.line.color, lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.12), radius: 10, y: 4)
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.regularMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(
                                colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.09),
                                lineWidth: 0.75
                            )
                    )
                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.14), radius: 14, y: 6)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.accessibilityMessage)
    }
}

// MARK: - Action Morph Button (Knowns UI `action-button` + SpeclyHaptics)

/// Secondary morphing button (`idle -> working spinner -> done checkmark pop -> idle`) for Save / Validate / Format.
struct ActionMorphButton: View {
    enum Phase: Equatable {
        case idle, working, done
    }

    let title: String
    var doneTitle: String = String(localized: "Done")
    var systemImage: String
    var kind: SpeclyButtonStyle.Kind = .secondary
    var size: SpeclyButtonStyle.Size = .small
    var helpText: String = ""
    let action: () async -> Bool

    @State private var phase: Phase = .idle
    @State private var doneNonce = 0
    @State private var resetTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            guard phase != .working else { return }
            resetTask?.cancel()
            SpeclyHaptics.generic()
            withMotion(Motion.fast) { phase = .working }
            Task { @MainActor in
                let ok = await action()
                if ok {
                    doneNonce += 1
                    SpeclyHaptics.levelChange()
                    withMotion(Motion.snappySpring) { phase = .done }
                    resetTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(Motion.copyFeedbackDwell))
                        guard !Task.isCancelled else { return }
                        withMotion(Motion.fast) { phase = .idle }
                    }
                } else {
                    withMotion(Motion.fast) { phase = .idle }
                }
            }
        } label: {
            HStack(spacing: Space.xs) {
                Group {
                    switch phase {
                    case .idle:
                        Image(systemName: systemImage)
                            .font(.system(size: size == .small ? 11 : 12, weight: .medium))
                            .transition(.opacity)
                    case .working:
                        ProgressView()
                            .controlSize(.mini)
                            .transition(.opacity)
                    case .done:
                        Image(systemName: "checkmark")
                            .font(.system(size: size == .small ? 11 : 12, weight: .semibold))
                            .foregroundStyle(Palette.ok.color)
                            .symbolEffect(.bounce, value: doneNonce)
                            .transition(.opacity)
                    }
                }
                .frame(width: 12, height: 12)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))

                Text(verbatim: phase == .done ? doneTitle : title)
                    .contentTransition(reduceMotion ? .identity : .opacity)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .buttonStyle(.specly(kind, size: size))
        .help(helpText)
        .onDisappear { resetTask?.cancel() }
    }
}

// MARK: - Value Flash Modifier

/// One-shot 600ms background highlight when `trigger` changes after first render (disabled under Reduce Motion).
private struct ValueFlashModifier<Value: Equatable>: ViewModifier {
    let trigger: Value
    let tone: Tone
    let cornerRadius: CGFloat

    @State private var flashing = false
    @State private var hasMounted = false
    @State private var clearTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(tone.soft.opacity(flashing ? 0.85 : 0))
            }
            .onAppear { hasMounted = true }
            .onChange(of: trigger) { _, _ in
                guard hasMounted, !reduceMotion else { return }
                clearTask?.cancel()
                withMotion(Motion.fast) { flashing = true }
                clearTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(Motion.flashDuration))
                    guard !Task.isCancelled else { return }
                    withMotion(Motion.slow) { flashing = false }
                }
            }
            .onDisappear { clearTask?.cancel() }
    }
}

extension View {
    func valueFlash<Value: Equatable>(trigger: Value, tone: Tone = .accent, cornerRadius: CGFloat = Radius.xs) -> some View {
        modifier(ValueFlashModifier(trigger: trigger, tone: tone, cornerRadius: cornerRadius))
    }
}

import AppKit
import SwiftUI

/// Visual lifecycle state for ``TactileActionButton``.
enum TactileActionState: Equatable {
    case idle
    case loading(String)
    case success(String)
    case error(String)
}

/// Stateful macOS primary action button that smoothly morphs across Idle, Loading, Success, and Error
/// with spring width interpolation, symbol transitions, tactile press detent, Force Touch haptics,
/// horizontal `keyframeAnimator` shake on failure, and an optional integrated split-menu chevron.
///
/// Follows Apple macOS HIG: used for the single prominent primary CTA per pane (e.g. `Send ▾`).
struct TactileActionButton: View {
    enum ControlSize {
        case small
        case regular

        var height: CGFloat {
            switch self {
            case .small: 24
            case .regular: 32
            }
        }

        var horizontalPadding: CGFloat {
            switch self {
            case .small: 11
            case .regular: 15
            }
        }

        var fontSize: CGFloat {
            switch self {
            case .small: 12
            case .regular: 13
            }
        }

        var iconSize: CGFloat {
            switch self {
            case .small: 10.5
            case .regular: 12
            }
        }

        var minWidth: CGFloat {
            switch self {
            case .small: 68
            case .regular: 86
            }
        }
    }

    let title: String
    var systemImage: String = "paperplane.fill"
    let state: TactileActionState
    var size: ControlSize = .small
    var isBlocked: Bool = false
    var isSubdued: Bool = false
    var helpText: String = ""
    var accessibilityHintText: String = ""
    var onCancel: (() -> Void)? = nil
    var makeMenu: (() -> NSMenu)? = nil
    var menuHelpText: String = String(localized: "More actions")
    let action: () -> Void

    @State private var isHovered = false
    @State private var isMenuHovered = false
    @State private var isPressed = false
    @State private var shakeTrigger = 0
    @State private var menuAnchor = MenuAnchorBox()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(Theme.self) private var theme

    private var labelText: String {
        switch state {
        case .idle: title
        case .loading(let text): text
        case .success(let text): text
        case .error(let text): text
        }
    }

    private var isLoading: Bool {
        if case .loading = state { return true }
        return false
    }

    private var showsMenuSegment: Bool {
        makeMenu != nil && !isLoading
    }

    private var canTrigger: Bool {
        if isLoading { return onCancel != nil }
        return !isBlocked
    }

    private var anyHover: Bool {
        (isHovered || isMenuHovered) && canTrigger
    }

    private var fillColor: Color {
        switch state {
        case .idle, .loading:
            return isSubdued ? Palette.chrome.color : theme.accent.base.color
        case .success:
            return Color(nsColor: .systemGreen)
        case .error:
            return Color(nsColor: .systemRed)
        }
    }

    private var foregroundColor: Color {
        switch state {
        case .idle, .loading:
            return isSubdued ? Palette.ink.color : theme.accent.onAccent.color
        case .success, .error:
            return .white
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            Button {
                if isLoading {
                    if let onCancel {
                        SpeclyHaptics.alignment()
                        onCancel()
                    }
                    return
                }
                guard !isBlocked else { return }
                SpeclyHaptics.generic()
                action()
            } label: {
                HStack(spacing: 6) {
                    leadingIcon
                        .frame(width: size == .small ? 13 : 15, height: size == .small ? 13 : 15)

                    Text(verbatim: labelText)
                        .font(.system(size: size.fontSize, weight: .semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                        .contentTransition(reduceMotion ? .identity : .numericText())
                }
                .foregroundStyle(foregroundColor)
                .padding(.leading, size.horizontalPadding)
                .padding(.trailing, showsMenuSegment ? max(7, size.horizontalPadding - 3) : size.horizontalPadding)
                .frame(minWidth: showsMenuSegment ? max(56, size.minWidth - 10) : size.minWidth, minHeight: size.height, maxHeight: size.height)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(helpText)
            .accessibilityLabel(labelText)
            .accessibilityHint(accessibilityHintText)
            .onHover { inside in
                isHovered = inside
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in if canTrigger { isPressed = true } }
                    .onEnded { _ in isPressed = false }
            )

            if showsMenuSegment, let makeMenu {
                Rectangle()
                    .fill(foregroundColor.opacity(0.24))
                    .frame(width: 1, height: size.height - 10)
                    .transition(.opacity)

                Button {
                    guard !isBlocked else { return }
                    SpeclyHaptics.alignment()
                    menuAnchor.popUp(makeMenu())
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: size == .small ? 8.5 : 9.5, weight: .bold))
                        .foregroundStyle(foregroundColor.opacity(isMenuHovered ? 1.0 : 0.88))
                        .frame(width: size == .small ? 22 : 26, height: size.height)
                        .background(Color.white.opacity(isMenuHovered && !isBlocked ? 0.12 : 0))
                        .contentShape(Rectangle())
                        .background { MenuAnchor(box: menuAnchor) }
                }
                .buttonStyle(.plain)
                .disabled(isBlocked)
                .onHover { inside in
                    isMenuHovered = inside
                }
                .help(menuHelpText)
                .accessibilityLabel(menuHelpText)
                .transition(.opacity)
            }
        }
        .background {
            Capsule(style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            fillColor.opacity(anyHover ? 1.0 : 0.94),
                            fillColor.opacity(anyHover ? 0.90 : 0.84),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            isSubdued && state == .idle
                                ? Palette.line.color
                                : Color.white.opacity(colorScheme == .dark ? 0.22 : 0.28),
                            lineWidth: 0.75
                        )
                )
                .shadow(
                    color: isSubdued && state == .idle
                        ? .clear
                        : fillColor.opacity(anyHover ? 0.34 : 0.18),
                    radius: anyHover ? 7 : 3,
                    y: anyHover ? 2 : 1
                )
        }
        .clipShape(Capsule(style: .continuous))
        .opacity(isBlocked && !isLoading ? 0.45 : 1.0)
        .scaleEffect(reduceMotion ? 1.0 : (isPressed && canTrigger ? 0.96 : (anyHover ? 1.012 : 1.0)))
        .keyframeAnimator(initialValue: 0.0, trigger: shakeTrigger) { [skipMotion = reduceMotion] content, offset in
            content.offset(x: skipMotion ? 0 : offset)
        } keyframes: { _ in
            KeyframeTrack {
                LinearKeyframe(-6, duration: 0.05)
                LinearKeyframe(6, duration: 0.065)
                LinearKeyframe(-4.5, duration: 0.06)
                LinearKeyframe(3.5, duration: 0.055)
                LinearKeyframe(-1.5, duration: 0.05)
                SpringKeyframe(0, duration: 0.13, spring: .snappy)
            }
        }
        .animation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.bouncy, reduceMotion: reduceMotion), value: state)
        .animation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.hover, reduceMotion: reduceMotion), value: anyHover)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: isPressed)
        .fixedSize()
        .onChange(of: state) { _, newValue in
            switch newValue {
            case .success:
                SpeclyHaptics.levelChange()
            case .error:
                SpeclyHaptics.generic()
                shakeTrigger += 1
            default:
                break
            }
        }
    }

    @ViewBuilder
    private var leadingIcon: some View {
        switch state {
        case .idle:
            Image(systemName: systemImage)
                .font(.system(size: size.iconSize, weight: .semibold))
                .transition(reduceMotion ? .identity : .scale(scale: 0.65).combined(with: .opacity))
        case .loading:
            if isHovered && onCancel != nil {
                Image(systemName: "stop.fill")
                    .font(.system(size: size.iconSize - 0.5, weight: .bold))
                    .transition(reduceMotion ? .identity : .scale(scale: 0.65).combined(with: .opacity))
            } else {
                ProgressView()
                    .controlSize(.small)
                    .tint(foregroundColor)
                    .colorScheme(isSubdued ? colorScheme : .dark)
                    .scaleEffect(size == .small ? 0.65 : 0.78)
                    .transition(reduceMotion ? .identity : .scale(scale: 0.65).combined(with: .opacity))
            }
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: size.iconSize + 1.5, weight: .bold))
                .symbolEffect(.bounce, value: state)
                .transition(reduceMotion ? .identity : .scale(scale: 0.5).combined(with: .opacity))
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: size.iconSize + 1, weight: .bold))
                .transition(reduceMotion ? .identity : .scale(scale: 0.5).combined(with: .opacity))
        }
    }
}

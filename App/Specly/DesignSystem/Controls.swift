import SwiftUI

// MARK: - Buttons

/// Specly button styles. Primary is the single filled accent action in a view.
struct SpeclyButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, ghost, destructive }
    enum Size { case small, regular, large }

    var kind: Kind = .secondary
    var size: Size = .regular

    @Environment(Theme.self) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: size == .large ? Radius.m : Radius.s, style: .continuous)
        configuration.label
            .font(size == .small ? Typo.callout.weight(.medium) : Typo.body.weight(.medium))
            .padding(.horizontal, size == .small ? Space.s : size == .large ? Space.l : Space.m)
            .frame(minHeight: size == .small ? 24 : size == .large ? 36 : 28)
            .foregroundStyle(foreground)
            .background(background(pressed: configuration.isPressed), in: shape)
            .overlay {
                if kind == .secondary || contrast == .increased {
                    shape.strokeBorder(Palette.line.color, lineWidth: contrast == .increased ? 1.5 : 1)
                }
            }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.45)
            // Filled and outlined buttons press to 0.97; a ghost button does not scale (kn-motion).
            .scaleEffect(configuration.isPressed && kind != .ghost ? 0.97 : 1)
            .motion(configuration.isPressed ? Motion.fast : Motion.land, value: configuration.isPressed)
    }

    private var foreground: Color {
        switch kind {
        case .primary: theme.accent.onAccent.color
        case .secondary: Palette.ink.color
        case .ghost: theme.accent.base.color
        case .destructive: Palette.bad.color
        }
    }

    private func background(pressed: Bool) -> Color {
        switch kind {
        case .primary: theme.accent.base.color.opacity(pressed ? 0.85 : 1)
        case .secondary: Palette.raised.color.opacity(pressed ? 0.7 : 1)
        case .ghost: theme.accent.soft.color.opacity(pressed ? 1 : 0.0001)
        case .destructive: Palette.badSoft.color.opacity(pressed ? 1 : 0.6)
        }
    }
}

extension ButtonStyle where Self == SpeclyButtonStyle {
    static var speclyPrimary: SpeclyButtonStyle { SpeclyButtonStyle(kind: .primary) }
    static var speclySecondary: SpeclyButtonStyle { SpeclyButtonStyle(kind: .secondary) }
    static var speclyGhost: SpeclyButtonStyle { SpeclyButtonStyle(kind: .ghost, size: .small) }
    static func specly(_ kind: SpeclyButtonStyle.Kind, size: SpeclyButtonStyle.Size = .regular) -> SpeclyButtonStyle {
        SpeclyButtonStyle(kind: kind, size: size)
    }
}

// MARK: - Segmented control

/// A fluid macOS segmented control with a spring-gliding indicator, subtle hover affordance,
/// tactile press detent, SF Symbol bounce, and Force Touch alignment haptics.
/// Used consistently across request/response sub-tabs, mode toggles, and filters.
struct SpeclySegmented<Value: Hashable>: View {
    struct Item: Identifiable {
        let value: Value
        let title: String
        var systemImage: String? = nil
        var count: Int?
        var tone: Tone = .neutral
        /// The item carries a native menu (a chevron after its title): clicking it while it is
        /// selected, the chevron, or Down / Space on it opens the menu.
        var hasMenu = false
        var accessibilityLabel: String?
        var id: Value { value }
    }

    @Binding var selection: Value
    let items: [Item]
    var compact = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Builds the menu for an item with `hasMenu`.
    var menu: ((Value) -> NSMenu)?

    @Namespace private var indicator
    @State private var anchors: [Value: MenuAnchorBox] = [:]
    @State private var hovered: Value?
    @State private var pressed: Value?
    @Environment(Theme.self) private var theme

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                let selected = item.value == selection
                let isHovered = hovered == item.value
                let isPressed = pressed == item.value
                Button {
                    if selected && item.hasMenu {
                        openMenu(item.value)
                    } else if !selected {
                        SpeclyHaptics.alignment()
                        withAnimation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.snappy, reduceMotion: reduceMotion)) {
                            selection = item.value
                        }
                    }
                } label: {
                    HStack(spacing: Space.xs) {
                        if let icon = item.systemImage {
                            Image(systemName: icon)
                                .font(.system(size: compact ? 10.5 : 11.5, weight: selected ? .semibold : .medium))
                                .symbolEffect(.bounce, value: selected)
                        }
                        Text(item.title)
                            .lineLimit(1)
                        if item.hasMenu {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(Palette.faint.color)
                                .accessibilityHidden(true)
                        }
                        if let count = item.count {
                            Text(verbatim: "\(count)")
                                .font(Typo.digits(10.5, weight: .semibold))
                                .monospacedDigit()
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .foregroundStyle(item.tone == .neutral ? Palette.muted.color : item.tone.foreground)
                                .background(item.tone == .neutral ? Palette.selection.color : item.tone.soft, in: Capsule())
                        }
                    }
                    .font(compact ? Typo.callout.weight(selected ? .semibold : .regular) : Typo.callout.weight(selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Palette.ink.color : (isHovered ? Palette.ink.color.opacity(0.84) : Palette.muted.color))
                    .padding(.horizontal, Space.s + 2)
                    // Items 20 and 24 inside 2pt padding: the control is 24 (compact) or 28.
                    .frame(height: compact ? 20 : 24)
                    .background {
                        ZStack {
                            if selected {
                                RoundedRectangle(cornerRadius: Radius.s - 2, style: .continuous)
                                    .fill(Palette.segmentSelected.color)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: Radius.s - 2, style: .continuous)
                                            .strokeBorder(
                                                colorScheme == .dark ? Palette.segmentSelectedLine.color : Color.black.opacity(0.06),
                                                lineWidth: 0.75
                                            )
                                    }
                                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.24 : 0.08), radius: 2, y: 1)
                                    .matchedGeometryEffect(id: "indicator", in: indicator)
                            } else if isHovered {
                                RoundedRectangle(cornerRadius: Radius.s - 2, style: .continuous)
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.045))
                                    .transition(.opacity)
                            }
                        }
                    }
                    .scaleEffect(reduceMotion ? 1.0 : (isPressed ? 0.96 : 1.0))
                    .contentShape(Rectangle())
                    .background { if item.hasMenu { MenuAnchor(box: anchor(item.value)) } }
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    withAnimation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.hover, reduceMotion: reduceMotion)) {
                        hovered = inside ? item.value : (hovered == item.value ? nil : hovered)
                    }
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            if pressed != item.value {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.08)) { pressed = item.value }
                            }
                        }
                        .onEnded { _ in
                            withAnimation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.snappy, reduceMotion: reduceMotion)) { pressed = nil }
                        }
                )
                .onKeyPress(.downArrow) {
                    guard item.hasMenu else { return .ignored }
                    selection = item.value
                    openMenu(item.value)
                    return .handled
                }
                .accessibilityLabel(item.accessibilityLabel ?? item.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                .fill(Palette.selection.color.opacity(0.85))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                        .strokeBorder(Palette.line.color.opacity(0.55), lineWidth: 0.75)
                )
        )
    }

    private func anchor(_ value: Value) -> MenuAnchorBox {
        if let box = anchors[value] { return box }
        let box = MenuAnchorBox()
        DispatchQueue.main.async { anchors[value] = box }
        return box
    }

    private func openMenu(_ value: Value) {
        guard let menu else { return }
        anchors[value]?.popUp(menu(value))
    }
}

// MARK: - Tone

/// Semantic tone shared by pills, dots and strips.
enum Tone: Sendable, Equatable {
    case ok, warn, bad, accent, neutral

    @MainActor var foreground: Color {
        switch self {
        case .ok: Palette.ok.color
        case .warn: Palette.warn.color
        case .bad: Palette.bad.color
        case .accent: Theme.shared.accent.base.color
        case .neutral: Palette.muted.color
        }
    }

    @MainActor var soft: Color {
        switch self {
        case .ok: Palette.okSoft.color
        case .warn: Palette.warnSoft.color
        case .bad: Palette.badSoft.color
        case .accent: Theme.shared.accent.soft.color
        case .neutral: Palette.selection.color
        }
    }
}

// MARK: - Status pill

/// Rounded pill with a dot and a label: the spec sync pill, status codes, run results.
struct StatusPill: View {
    let tone: Tone
    let text: String
    var systemImage: String?
    var showsDot = true
    var monospacedDigits = false
    var capsule = false

    var body: some View {
        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage).font(.system(size: 10, weight: .bold))
            } else if showsDot {
                Circle().fill(tone.foreground).frame(width: 6, height: 6)
            }
            Text(text)
                .font(monospacedDigits ? Typo.digits(12, weight: .semibold) : Typo.callout.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(tone.foreground)
        .padding(.horizontal, capsule ? 12 : 10)
        .frame(height: capsule ? 26 : 24)
        .background {
            if capsule {
                Capsule().fill(tone.soft)
            } else {
                RoundedRectangle(cornerRadius: Radius.s, style: .continuous).fill(tone.soft)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Badges

/// Foreground for text drawn on an emphasized selection (a selected row in a key window).
/// The fill is the user's system accent, whatever it is, so text uses the system's
/// on-selection colour instead of semantic colours.
enum OnSelection {
    static let text = Color(nsColor: .alternateSelectedControlTextColor)
}

/// HTTP method label, coloured by method. `emphasized` switches to the on-selection colour.
struct MethodBadge: View {
    let method: HTTPMethod
    var width: CGFloat? = 44
    var emphasized = false

    var body: some View {
        Text(method.rawValue)
            .font(Typo.method)
            .foregroundStyle(emphasized ? OnSelection.text : method.color)
            .frame(width: width, alignment: .leading)
            .accessibilityLabel(method.rawValue)
    }
}

/// Small filled tag: NEW, PRO, PROD. `emphasized` draws it for an accent-coloured selection.
struct TagBadge: View {
    let text: String
    var tone: Tone = .ok
    var emphasized = false

    var body: some View {
        Text(text)
            .font(Typo.badge)
            .tracking(0.4)
            .foregroundStyle(emphasized ? OnSelection.text : tone.foreground)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(emphasized ? OnSelection.text.opacity(0.22) : tone.soft,
                        in: RoundedRectangle(cornerRadius: Radius.xs, style: .continuous))
            .overlay {
                if emphasized {
                    RoundedRectangle(cornerRadius: Radius.xs, style: .continuous)
                        .strokeBorder(OnSelection.text.opacity(0.6), lineWidth: 0.5)
                }
            }
    }
}

/// The spec-check status indicator in the sidebar and recents. Uses distinct SF Symbols
/// per state (Apple macOS HIG: Differentiate Without Color) so match, warning, and mismatch
/// are distinguishable by both shape and color.
struct SpecDot: View {
    let status: SpecStatus
    var emphasized = false

    private var symbolName: String? {
        switch status {
        case .ok: "checkmark.circle.fill"
        case .warn: "exclamationmark.triangle.fill"
        case .bad: "xmark.circle.fill"
        case .none: nil
        }
    }

    var body: some View {
        Group {
            if let symbolName {
                Image(systemName: symbolName)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(emphasized ? OnSelection.text : status.tone.foreground)
            } else {
                Circle()
                    .strokeBorder(emphasized ? OnSelection.text.opacity(0.8) : Palette.line.color, lineWidth: 1)
                    .frame(width: 6, height: 6)
            }
        }
        .frame(width: 12, height: 12)
        .accessibilityLabel(status.accessibilityLabel)
    }
}

/// Keyboard shortcut drawn as keycaps.
struct Keycaps: View {
    let keys: [String]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                Text(key)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(Palette.muted.color)
                    .frame(minWidth: 18, minHeight: 18)
                    .padding(.horizontal, 3)
                    .background(Palette.raised.color, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Palette.line.color, lineWidth: 1))
                    .shadow(color: .black.opacity(0.06), radius: 0, y: 1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(keys.joined(separator: " "))
    }
}

/// Uppercase small group heading, as in the sidebar.
struct SectionLabel: View {
    let text: String

    var body: some View {
        Text(text.uppercased())
            .font(Typo.captionStrong)
            .tracking(0.6)
            .foregroundStyle(Palette.faint.color)
    }
}

/// Compact native menu picker styled to match `CommitFieldBox` (`24pt` high, hairline border,
/// code surface). Unlike `Picker("", ...).labelsHidden().fixedSize()`, this keeps its full label
/// width next to expanding text fields on both macOS 14-15 and macOS 26 Liquid Glass.
struct FieldMenuPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, label: String)]
    var height: CGFloat = 24
    var font: Font = Typo.callout
    var foreground: Color? = nil
    var accessibilityLabel: String

    private var currentLabel: String {
        options.first(where: { $0.value == selection })?.label ?? ""
    }

    var body: some View {
        Menu {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    selection = option.value
                } label: {
                    if option.value == selection {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(verbatim: option.label)
                    }
                }
            }
        } label: {
            HStack(spacing: Space.xs) {
                Text(verbatim: currentLabel)
                    .font(font)
                    .foregroundStyle(foreground ?? Palette.ink.color)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Palette.muted.color)
            }
            .padding(.horizontal, Space.s)
            .frame(height: height)
            .background(Palette.codeBackground.color, in: RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                .strokeBorder(Palette.line.color, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(currentLabel)
    }
}

/// HTTP verb picker styled to align with `CommitFieldBox` / `TemplateFieldBox`, colored by verb.
struct HTTPMethodPicker: View {
    @Binding var method: String
    var methods: [String] = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
    var accessibilityLabel: String = String(localized: "HTTP method")

    private var methodColor: Color {
        HTTPMethod(rawValue: method.uppercased())?.color ?? Palette.ink.color
    }

    var body: some View {
        FieldMenuPicker(
            selection: $method,
            options: methods.map { ($0, $0) },
            font: Typo.method,
            foreground: methodColor,
            accessibilityLabel: accessibilityLabel
        )
    }
}

// MARK: - Unified filter field & tactile chip button

/// Compact macOS filter/search field shared across Sidebar Collections, History, and Response Console.
struct SpeclyFilterField: View {
    @Binding var text: String
    var placeholder: LocalizedStringKey
    var symbol: String = "line.3.horizontal.decrease.circle"
    var accessibilityLabel: LocalizedStringKey = "Filter"
    var font: Font = Typo.callout
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundStyle(text.isEmpty ? Palette.faint.color : Theme.shared.accent.base.color)
                .accessibilityHidden(true)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(font)
                .focused($focused)
                .noWritingTools()
                .accessibilityLabel(accessibilityLabel)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Palette.faint.color)
                .help("Clear filter")
                .accessibilityLabel("Clear filter")
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 22)
        .background(Palette.raised.color.opacity(0.75), in: RoundedRectangle(cornerRadius: Radius.s - 1, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.s - 1, style: .continuous)
                .strokeBorder(focused ? Theme.shared.accent.base.color : Palette.line.color, lineWidth: focused ? 1.5 : 1)
        )
    }
}

/// Tactile chip/pill toggle button style (`knowns/tactile-controls`: 0.94 press detent + alignment haptic).
struct SpeclyChipButtonStyle: ButtonStyle {
    var active: Bool = false

    @Environment(Theme.self) private var theme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(active ? theme.accent.base.color : Palette.muted.color)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(
                active ? theme.accent.soft.color : (configuration.isPressed ? Palette.selection.color : .clear),
                in: RoundedRectangle(cornerRadius: Radius.xs, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: Radius.xs, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .motion(configuration.isPressed ? Motion.fast : Motion.land, value: configuration.isPressed)
    }
}

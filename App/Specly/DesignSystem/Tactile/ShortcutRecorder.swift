import AppKit
import SwiftUI

/// Persistable macOS keyboard shortcut with crisp Apple symbol formatting and AppKit menu bridging.
struct SpeclyShortcut: Codable, Equatable, Hashable, Sendable {
    var key: String
    var modifiersRawValue: UInt

    init(key: String, modifiers: NSEvent.ModifierFlags) {
        self.key = Self.normalizeKey(key)
        self.modifiersRawValue = modifiers.intersection([.control, .option, .shift, .command]).rawValue
    }

    var modifiers: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: modifiersRawValue).intersection([.control, .option, .shift, .command])
    }

    /// Ordered keycap tokens matching Apple's standard modifier order: `⌃ ⌥ ⇧ ⌘ Key`.
    var keycaps: [String] {
        var result: [String] = []
        if modifiers.contains(.control) { result.append("⌃") }
        if modifiers.contains(.option) { result.append("⌥") }
        if modifiers.contains(.shift) { result.append("⇧") }
        if modifiers.contains(.command) { result.append("⌘") }
        result.append(key)
        return result
    }

    var displayString: String {
        keycaps.joined()
    }

    /// Value suitable for `NSMenuItem.keyEquivalent`.
    var menuKeyEquivalent: String {
        switch key {
        case "↩": "\r"
        case "⇥": "\t"
        case "Space": " "
        case "⌫": String(Character(UnicodeScalar(NSBackspaceCharacter)!))
        case "←": String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!))
        case "→": String(Character(UnicodeScalar(NSRightArrowFunctionKey)!))
        case "↑": String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
        case "↓": String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        default: key.lowercased()
        }
    }

    private static func normalizeKey(_ raw: String) -> String {
        switch raw {
        case "\r", "\n": "↩"
        case "\t": "⇥"
        case " ": "Space"
        default: raw.count == 1 ? raw.uppercased() : raw
        }
    }
}

/// Crisp physical macOS keycap pill (minimum 11pt legible label, subtle Light/Dark depth).
struct SpeclyKeycap: View {
    let symbol: String
    @Environment(\.colorScheme) private var colorScheme

    init(_ symbol: String) {
        self.symbol = symbol
    }

    var body: some View {
        Text(verbatim: symbol)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundStyle(Palette.ink.color)
            .padding(.horizontal, symbol.count > 1 ? 5 : 0)
            .frame(minWidth: 20, minHeight: 20)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.055))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(
                                colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.10),
                                lineWidth: 0.75
                            )
                    )
                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.24 : 0.05), radius: 1, y: 0.75)
            )
    }
}

/// Interactive macOS Keyboard Shortcut Recorder using real `NSEvent` capture.
/// Click to record (pulsing focus ring), press any modifier + key combo to capture,
/// Escape cancels, Delete clears, and Reset restores the default shortcut.
struct SpeclyShortcutRecorder: View {
    @Binding var shortcut: SpeclyShortcut?
    var defaultShortcut: SpeclyShortcut? = nil
    var placeholder: String = String(localized: "Record Shortcut")

    @State private var isRecording = false
    @State private var isHovered = false
    @State private var pulse = false
    @State private var captureVersion = 0
    @State private var eventMonitor: Any?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(Theme.self) private var theme

    private var canReset: Bool {
        guard let defaultShortcut else { return false }
        return shortcut != defaultShortcut
    }

    var body: some View {
        HStack(spacing: Space.xs) {
            Button {
                if isRecording {
                    stopRecording()
                } else {
                    startRecording()
                }
            } label: {
                HStack(spacing: 6) {
                    if isRecording {
                        Circle()
                            .fill(theme.accent.base.color)
                            .frame(width: 7, height: 7)
                            .scaleEffect(reduceMotion ? 1.0 : (pulse ? 1.25 : 0.78))
                            .opacity(reduceMotion ? 1.0 : (pulse ? 1.0 : 0.45))

                        Text("Press shortcut…")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(theme.accent.base.color)
                    } else if let shortcut {
                        HStack(spacing: 3) {
                            ForEach(Array(shortcut.keycaps.enumerated()), id: \.offset) { index, cap in
                                SpeclyKeycap(cap)
                                    .transition(reduceMotion ? .identity : .asymmetric(
                                        insertion: .scale(scale: 0.72).combined(with: .opacity),
                                        removal: .opacity
                                    ))
                                    .animation(
                                        SpeclyTactileMotion.resolve(
                                            SpeclyTactileMotion.bouncy.delay(Double(index) * 0.025),
                                            reduceMotion: reduceMotion
                                        ),
                                        value: captureVersion
                                    )
                            }
                        }
                    } else {
                        Image(systemName: "command")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Palette.faint.color)
                        Text(placeholder)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Palette.muted.color)
                    }
                }
                .padding(.horizontal, 10)
                .frame(minWidth: 140, minHeight: 28)
                .background {
                    RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                        .fill(
                            isRecording
                                ? theme.accent.base.color.opacity(colorScheme == .dark ? 0.16 : 0.09)
                                : Palette.codeBackground.color
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                                .strokeBorder(
                                    isRecording
                                        ? theme.accent.base.color
                                        : Palette.line.color.opacity(isHovered ? 1.0 : 0.85),
                                    lineWidth: isRecording ? 1.5 : 1
                                )
                        )
                        .shadow(
                            color: isRecording ? theme.accent.base.color.opacity(0.24) : .clear,
                            radius: isRecording ? 5 : 0
                        )
                }
                .contentShape(RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(isRecording ? String(localized: "Press a shortcut, Escape to cancel, or Delete to clear") : String(localized: "Click to record a new keyboard shortcut"))

            if !isRecording && shortcut != nil {
                Button {
                    SpeclyHaptics.alignment()
                    withAnimation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.snappy, reduceMotion: reduceMotion)) {
                        shortcut = nil
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.muted.color)
                        .opacity(isHovered ? 0.9 : 0.45)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Clear shortcut"))
                .accessibilityLabel(String(localized: "Clear shortcut"))
                .transition(reduceMotion ? .identity : .scale(scale: 0.75).combined(with: .opacity))
            }

            if !isRecording && canReset, let defaultShortcut {
                Button {
                    SpeclyHaptics.alignment()
                    withAnimation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.snappy, reduceMotion: reduceMotion)) {
                        shortcut = defaultShortcut
                        captureVersion += 1
                    }
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Palette.muted.color)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Reset to \(defaultShortcut.displayString)"))
                .accessibilityLabel(String(localized: "Reset shortcut to default"))
            }
        }
        .animation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.snappy, reduceMotion: reduceMotion), value: isRecording)
        .animation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.hover, reduceMotion: reduceMotion), value: isHovered)
        .onHover { inside in
            isHovered = inside
        }
        .onDisappear {
            stopRecording()
        }
    }

    private func startRecording() {
        SpeclyHaptics.alignment()
        isRecording = true
        if !reduceMotion {
            withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Escape cancels recording without changing the stored shortcut.
            if event.keyCode == 53 {
                stopRecording()
                return nil
            }
            let mods = event.modifierFlags.intersection([.control, .option, .shift, .command])
            // Backspace / Forward Delete without modifiers clears the shortcut.
            if (event.keyCode == 51 || event.keyCode == 117) && mods.isEmpty {
                withAnimation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.snappy, reduceMotion: reduceMotion)) {
                    shortcut = nil
                }
                SpeclyHaptics.alignment()
                stopRecording()
                return nil
            }
            // Require at least one Command, Control, or Option modifier for global-safe macOS shortcuts.
            guard !mods.intersection([.command, .control, .option]).isEmpty else {
                NSSound.beep()
                return nil
            }
            let keyLabel = Self.keySymbol(for: event)
            guard !keyLabel.isEmpty else { return nil }

            SpeclyHaptics.levelChange()
            withAnimation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.bouncy, reduceMotion: reduceMotion)) {
                shortcut = SpeclyShortcut(key: keyLabel, modifiers: mods)
                captureVersion += 1
            }
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        isRecording = false
        pulse = false
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    private static func keySymbol(for event: NSEvent) -> String {
        switch event.keyCode {
        case 36: return "↩"
        case 48: return "⇥"
        case 49: return "Space"
        case 51: return "⌫"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default:
            let chars = event.charactersIgnoringModifiers?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return chars.uppercased()
        }
    }
}

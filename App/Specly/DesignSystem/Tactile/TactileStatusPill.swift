import SwiftUI

/// Visual state for ``MorphingStatusPill`` (used in toolbar sync/server status chrome).
enum MorphingStatusKind: Equatable {
    case live
    case syncing
    case warning
    case offline

    var tint: Color {
        switch self {
        case .live: Color(nsColor: .systemGreen)
        case .syncing: Color(nsColor: .systemBlue)
        case .warning: Color(nsColor: .systemOrange)
        case .offline: Palette.muted.color
        }
    }
}

/// Live macOS status pill that morphs width smoothly between server/spec states,
/// pairing a calm breathing beacon (or rotating sync icon) with `.numericText()` transitions.
struct MorphingStatusPill: View {
    let kind: MorphingStatusKind
    let text: String
    var symbol: String? = nil

    @State private var breathe = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            ZStack {
                if !reduceMotion && (kind == .live || kind == .syncing) {
                    Circle()
                        .fill(kind.tint.opacity(0.30))
                        .frame(width: 12, height: 12)
                        .scaleEffect(breathe ? 1.32 : 0.72)
                        .opacity(breathe ? 0.0 : 0.80)
                }

                if kind == .syncing {
                    Image(systemName: symbol ?? "arrow.triangle.2.circlepath")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(kind.tint)
                        .rotationEffect(.degrees(!reduceMotion && breathe ? 360 : 0))
                } else if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(kind.tint)
                } else {
                    Circle()
                        .fill(kind.tint)
                        .frame(width: 6.5, height: 6.5)
                }
            }
            .frame(width: 12, height: 12)
            .accessibilityHidden(true)

            Text(verbatim: text)
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Palette.ink.color)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background {
            Capsule(style: .continuous)
                .fill(kind.tint.opacity(colorScheme == .dark ? 0.16 : 0.10))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(kind.tint.opacity(colorScheme == .dark ? 0.32 : 0.22), lineWidth: 0.75)
                )
        }
        .animation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.bouncy, reduceMotion: reduceMotion), value: kind)
        .animation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.snappy, reduceMotion: reduceMotion), value: text)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: false)) {
                breathe = true
            }
        }
    }
}

/// Compact rolling numeric metric readout (`Latency`, `Response Size`) with `.monospacedDigit()`
/// and `.contentTransition(.numericText(value:))` so values roll smoothly with zero horizontal jitter.
struct RollingMetricReadout: View {
    let symbol: String
    let valueText: String
    let numericValue: Double
    var minWidth: CGFloat = 62
    var accessibilityTitle: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: Space.xs) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Palette.faint.color)
                .frame(width: 11, height: 11)
                .accessibilityHidden(true)
            Text(verbatim: valueText)
                .font(Typo.digits(12, weight: .medium))
                .foregroundStyle(Palette.ink.color)
                .monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText(value: numericValue))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .frame(minWidth: minWidth, alignment: .leading)
        .animation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.bouncy, reduceMotion: reduceMotion), value: numericValue)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(accessibilityTitle) \(valueText)")
    }
}

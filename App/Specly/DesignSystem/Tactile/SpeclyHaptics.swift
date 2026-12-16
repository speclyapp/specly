import AppKit
import SwiftUI

/// Calibrated macOS tactile spring tokens used by interactive chrome controls.
/// Respects macOS Reduce Motion automatically via `animation(reduce:)`.
enum SpeclyTactileMotion {
    /// Fast, responsive spring for segmented pills, selection indicators, and toggles.
    static let snappy = Animation.spring(response: 0.28, dampingFraction: 0.82)
    /// Tactile micro-bounce for icon swaps, keycaps, status pills, and confirmations.
    static let bouncy = Animation.spring(response: 0.34, dampingFraction: 0.68)
    /// Calm, authoritative spring for floating panels, command palette, and stacked toasts.
    static let smooth = Animation.spring(response: 0.38, dampingFraction: 0.88)
    /// Subtle hover fade so pointer transitions feel immediate without lag.
    static let hover = Animation.easeOut(duration: 0.14)

    static func resolve(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }
}

/// Subtle Force Touch trackpad haptics for tactile desktop feedback.
@MainActor
enum SpeclyHaptics {
    static func alignment() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    static func levelChange() {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }

    static func generic() {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }
}

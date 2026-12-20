import AppKit
import SwiftUI

/// Motion tokens (rules in the kn-motion skill): one ease-out curve for enter, exit and colour,
/// one ease-in-out for things that move or fill, three durations. Everything collapses to no
/// animation under Reduce Motion.
enum Motion {
    /// Fast start, long gentle settle (control points 0.22, 1, 0.36, 1): for anything that
    /// enters, leaves, or changes colour or opacity.
    static func easeOut(_ duration: Double) -> Animation { .timingCurve(0.22, 1, 0.36, 1, duration: duration) }
    /// Slow start and end (0.65, 0, 0.35, 1): for something already on screen that moves,
    /// resizes or fills.
    static func easeInOut(_ duration: Double) -> Animation { .timingCurve(0.65, 0, 0.35, 1, duration: duration) }

    /// Base durations in seconds so timers and clock-driven progress derive from tokens.
    static let fastDuration: Double = 0.12
    static let baseDuration: Double = 0.18
    static let slowDuration: Double = 0.28
    /// Container-crossing glides and ambient cross-fades (kn-motion).
    static let travelDuration: Double = 0.42
    /// Total duration budget for a rare celebration told in beats (kn-motion).
    static let celebrateDuration: Double = 0.76
    /// Linear rotation period for decorative hero illustrations (paused under Reduce Motion).
    static let dialPeriod: Double = 40.0
    /// Gentle breathing period for the rare completion halo (paused under Reduce Motion).
    static let haloBreathePeriod: Double = 3.4
    /// Subtle living aurora drift period on Step 1 hero (paused under Reduce Motion).
    static let auroraPeriod: Double = 14.0
    /// Arc flight duration when the Hero AppMark docks into the top-left chrome (rare first-run).
    static let dockFlightDuration: Double = 0.46
    /// Single optical hairline ring expansion right as the logo docks.
    static let dockRingDuration: Double = 0.36
    /// Crisp completion framing beat before handing off to the main app window.
    static let finaleBeatDuration: Double = 0.20
    /// Hold-to-confirm clock duration for guarded Production write actions.
    static let holdConfirmDuration: Double = 0.55
    /// Dwell time before a copy confirmation checkmark reverts to the copy icon.
    static let copyFeedbackDwell: Double = 1.6
    /// Dwell time before a status toast auto-dismisses.
    static let toastDwell: Double = 2.4
    /// One-shot value-change background flash duration (`ValueFlash`).
    static let flashDuration: Double = 0.60

    /// 120 ms: press, hover, tab switch, a response arriving (many times a day).
    static let fast = easeOut(fastDuration)
    /// 180 ms: rows and regions appearing (a few times a day).
    static let base = easeOut(baseDuration)
    /// 280 ms: fill bars and meters (Timeline bars), with ease-in-out.
    static let fill = easeInOut(slowDuration)
    /// 280 ms: rolling number counts and streamed fills, with ease-out (kn-motion).
    static let slow = easeOut(slowDuration)
    /// 420 ms: container-crossing glides and ambient shifts, with ease-out (kn-motion).
    static let travel = easeOut(travelDuration)
    /// Clock-driven linear progress for hold-to-confirm fills (kn-motion section 3).
    static let holdProgress = Animation.linear(duration: holdConfirmDuration)
    /// Rare completion outer halo breathe (kn-motion illustration exemption).
    static let haloBreathe = easeInOut(haloBreathePeriod / 2).repeatForever(autoreverses: true)
    /// Smooth ease-out curve for the rare Hero-to-chrome Logo Dock flight.
    static let dockFlight = easeOut(dockFlightDuration)
    /// Crisp ease-out curve for the single dock arrival hairline ring.
    static let dockRing = easeOut(dockRingDuration)

    /// Older names, kept so call sites read the same; they now point at the tokens above.
    static let snappy = base
    static let gentle = base
    /// Rare moments only (a collection built, spec changes applied): a small settle.
    static let land = Animation.spring(response: 0.3, dampingFraction: 0.86)
    /// Knowns UI `native-motion` Glide spring: sheets, shared indicators, rail & tab glides.
    static let glide = Animation.spring(duration: 0.36, bounce: 0.08)
    /// Knowns UI `native-motion` Snappy spring: tactile toggles and quick state switches.
    static let snappySpring = Animation.snappy(duration: 0.24, extraBounce: 0.0)
    /// Rare confirm pop with small overshoot (kn-motion).
    static let pop = Animation.spring(response: 0.3, dampingFraction: 0.6)

    /// One stagger step (14 to 55 ms); a whole stagger stays within 240 ms.
    static func staggerStep(count: Int) -> Double { min(0.055, max(0.014, 0.24 / Double(max(count, 1)))) }

    /// Simulated network latency between mock probe rows (not an animation).
    static let stagger: Double = 0.28

    /// AppKit-side Reduce Motion flag.
    @MainActor static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
}

private struct MotionAware<V: Equatable>: ViewModifier {
    let animation: Animation
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : animation, value: value)
    }
}

extension View {
    /// `.animation(_:value:)` that turns itself off under Reduce Motion.
    func motion<V: Equatable>(_ animation: Animation, value: V) -> some View {
        modifier(MotionAware(animation: animation, value: value))
    }

    /// `.animation(_:value:)` with a token-derived delay, off under Reduce Motion.
    func motion<V: Equatable>(_ animation: Animation, delay: Double, value: V) -> some View {
        modifier(MotionAware(animation: delay > 0 ? animation.delay(delay) : animation, value: value))
    }
}

/// `withAnimation` that respects Reduce Motion.
@MainActor
func withMotion<Result>(_ animation: Animation = Motion.snappy, _ body: () throws -> Result) rethrows -> Result {
    if Motion.reduceMotion { return try body() }
    return try withAnimation(animation, body)
}

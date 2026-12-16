import SwiftUI

/// Morphing toolbar status pill: displays Sample/Mock Server live status or OpenAPI spec sync state
/// ("In sync with openapi.json · 2 min ago", "Checking…", "Spec changed · 3 changes") with a calm
/// breathing beacon and smooth spring width morphing.
struct SpecSyncPill: View {
    @Bindable var model: AppModel
    var onOpenChanges: () -> Void = {}

    var body: some View {
        Button {
            if case .changed = model.specSync {
                SpeclyHaptics.alignment()
                onOpenChanges()
            } else if model.isSampleServerRunning {
                SpeclyHaptics.alignment()
                NSApp.sendAction(#selector(AppDelegate.toggleSampleServer(_:)), to: nil, from: nil)
            }
        } label: {
            if model.isSampleServerRunning {
                MorphingStatusPill(
                    kind: .live,
                    text: String(localized: "Sample API · Running")
                )
            } else {
                switch model.specSync {
                case _ where model.isLive && model.live == nil:
                    MorphingStatusPill(
                        kind: .offline,
                        text: String(localized: "No spec connected"),
                        symbol: "wifi.slash"
                    )
                case let .inSync(ago):
                    MorphingStatusPill(
                        kind: .live,
                        text: String(localized: "In sync · \(fileName) · \(ago)")
                    )
                case .checking:
                    MorphingStatusPill(
                        kind: .syncing,
                        text: String(localized: "Checking \(fileName)…")
                    )
                case let .checked(at):
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        MorphingStatusPill(
                            kind: .live,
                            text: String(localized: "In sync · \(fileName) · \(Self.ago(at, now: context.date))")
                        )
                    }
                case let .changed(count):
                    MorphingStatusPill(
                        kind: .warning,
                        text: count == 1
                            ? String(localized: "Spec changed · 1 change")
                            : String(localized: "Spec changed · \(count) changes"),
                        symbol: "arrow.triangle.2.circlepath"
                    )
                case .notChecked:
                    MorphingStatusPill(
                        kind: .offline,
                        text: String(localized: "Spec offline"),
                        symbol: "exclamationmark.circle"
                    )
                }
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(model.isSampleServerRunning
              ? String(localized: "Built-in Sample API server is running on localhost. Click to stop.")
              : (model.isLive && model.live == nil ? String(localized: "Open an API to follow its spec") : syncHelp))
        .accessibilityLabel("Server and spec status")
    }

    private var fileName: String { model.live?.specFileName ?? MockData.specFile }

    /// "just now" under a minute, then "2 min ago", "1 hr ago" (the system's short relative style).
    static func ago(_ date: Date, now: Date) -> String {
        if now.timeIntervalSince(date) < 60 { return String(localized: "just now") }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: now)
    }

    /// Where the spec comes from (the docs page when one led to it) and what the pill means.
    private var syncHelp: String {
        if case let .notChecked(reason) = model.specSync {
            return String(localized: "Could not check the spec: \(reason)") + "\n" + String(localized: "Specly tries again on the interval set in Settings.")
        }
        let meaning = String(localized: "Whether this collection matches the latest spec; click to review changes")
        guard let live = model.live else { return meaning }
        if let page = live.pageURL {
            return String(localized: "From \(page.absoluteString) (spec read from \(live.specURL.absoluteString))") + "\n" + meaning
        }
        return String(localized: "From \(live.specURL.absoluteString)") + "\n" + meaning
    }
}

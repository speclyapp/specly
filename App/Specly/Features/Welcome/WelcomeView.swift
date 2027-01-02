import AppKit
import SwiftUI

/// Welcome window: four ways to start on the left, recent collections with their last
/// spec-check result on the right.
struct WelcomeView: View {
    var onOpenServer: () -> Void = {}
    var onQuickRequest: () -> Void = {}
    var onOpenFolder: () -> Void = {}
    var onImport: () -> Void = {}
    var onNewCollection: () -> Void = {}
    var onTrySample: () -> Void = {}
    /// Fixed recent entries for mock mode and snapshots; when nil, live persisted recents are shown.
    var recents: [RecentCollection]? = nil
    var recentsStore: RecentsStore = .shared
    var onOpenRecent: (RecentCollection) -> Void = { _ in }
    var onOpenICloudCollection: (String) -> Void = { _ in }

    @Environment(Theme.self) private var theme
    @Bindable private var sync = CloudSyncCoordinator.shared
    @Bindable private var settings = AppSettings.shared
    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shownRecents: [RecentCollection] {
        recents ?? recentsStore.recents
    }

    private var shownICloudCollections: [SyncedCollectionSummary] {
        guard canEditRecents, settings.iCloudSyncEnabled, sync.isEligibleForICloudSync else { return [] }
        return sync.syncedCollections
    }

    var body: some View {
        HStack(spacing: 0) {
            left
                .frame(width: 420)
            right
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.sidebar.color.opacity(0.55))
        }
        .frame(width: 780, height: 524)
        .background(Palette.window.color)
        .onAppear { withMotion(Motion.gentle) { appeared = true } }
    }

    private var left: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.m) {
                AppMark(size: 56)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Specly").font(.system(size: 26, weight: .bold, design: .rounded))
                    Text("The API client that knows your spec")
                        .font(Typo.callout)
                        .foregroundStyle(Palette.muted.color)
                    Text(verbatim: "Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.6.2")")
                        .font(Typo.digits(11))
                        .foregroundStyle(Palette.faint.color)
                }
            }
            .padding(.bottom, Space.xl)
            .entrance(appeared, beat: 0, reduce: reduceMotion)

            VStack(spacing: Space.xs) {
                StartAction(symbol: "bolt.horizontal.circle", title: String(localized: "Open server…"), detail: String(localized: "Paste localhost:3000 or choose a local OpenAPI file"), keys: ["⌘", "O"], prominent: true, action: onOpenServer)
                StartAction(symbol: "paperplane", title: String(localized: "Quick request"), detail: String(localized: "Test any URL or paste cURL right away in Scratchpad"), keys: ["⌥", "⌘", "N"], action: onQuickRequest)
                StartAction(symbol: "folder", title: String(localized: "Open folder…"), detail: String(localized: "Collection YAML in your repo"), keys: ["⇧", "⌘", "O"], action: onOpenFolder)
                StartAction(symbol: "square.and.arrow.down", title: String(localized: "Import…"), detail: String(localized: "Postman, cURL, or local OpenAPI"), keys: ["⇧", "⌘", "I"], action: onImport)
                StartAction(symbol: "plus.square", title: String(localized: "New collection…"), detail: String(localized: "Create a YAML collection folder on disk"), keys: ["⌘", "N"], action: onNewCollection)
            }
            .entrance(appeared, beat: 1, reduce: reduceMotion)
            Spacer()

            Text("No account. A collection is YAML files in your repo.")
                .font(Typo.caption)
                .foregroundStyle(Palette.faint.color)
                .entrance(appeared, beat: 2, reduce: reduceMotion)
        }
        .padding(Space.xxl)
        .padding(.top, Space.l)
    }

    private var canEditRecents: Bool {
        recents == nil
    }

    private var right: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if !shownICloudCollections.isEmpty {
                HStack {
                    SectionLabel(text: String(localized: "iCloud"))
                    Spacer()
                    Button {
                        sync.syncNow()
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Palette.muted.color)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Sync with iCloud now"))
                }
                .padding(.horizontal, Space.s)

                VStack(spacing: 2) {
                    ForEach(shownICloudCollections.prefix(4)) { item in
                        ICloudCollectionRow(summary: item) {
                            onOpenICloudCollection(item.id)
                        }
                    }
                }
                .padding(.bottom, Space.s)
            }

            HStack {
                SectionLabel(text: String(localized: "Recent"))
                Spacer()
                if canEditRecents && !shownRecents.isEmpty {
                    Button("Clear") {
                        withMotion(Motion.fast) {
                            recentsStore.clear()
                        }
                    }
                    .buttonStyle(.plain)
                    .font(Typo.caption)
                    .foregroundStyle(Palette.muted.color)
                    .help(String(localized: "Clear all recent items"))
                }
            }
            .padding(.horizontal, Space.s)
            if shownRecents.isEmpty {
                VStack(alignment: .leading, spacing: Space.s) {
                    Image(systemName: "clock")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(Palette.faint.color)
                        .frame(width: 22, height: 22)
                        .accessibilityHidden(true)
                    Text("No recent collections yet")
                        .font(Typo.callout.weight(.medium))
                        .foregroundStyle(Palette.muted.color)
                    Text("Servers, folders, and local OpenAPI files you open appear here.")
                        .font(Typo.caption)
                        .foregroundStyle(Palette.faint.color)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open server…", action: onOpenServer)
                        .buttonStyle(.specly(.secondary, size: .small))
                        .padding(.top, Space.xs)
                }
                .padding(Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .speclyCard()
                .entrance(appeared, beat: 1, reduce: reduceMotion)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 2) {
                        ForEach(Array(shownRecents.enumerated()), id: \.element.location) { index, recent in
                            let storedEntry = canEditRecents ? recentsStore.entry(matching: recent) : nil
                            RecentRow(
                                recent: recent,
                                action: { onOpenRecent(recent) },
                                onRemove: storedEntry.map { entry in
                                    {
                                        withMotion(Motion.fast) {
                                            recentsStore.remove(id: entry.id)
                                        }
                                    }
                                },
                                onRevealInFinder: storedEntry.flatMap { entry in
                                    guard entry.kind == .folder || entry.kind == .specFile else { return nil }
                                    return {
                                        let url = URL(fileURLWithPath: entry.target)
                                        NSWorkspace.shared.activateFileViewerSelecting([url])
                                    }
                                }
                            )
                            .entrance(appeared, beat: 1 + Double(index) * 0.5, reduce: reduceMotion)
                        }
                    }
                }
            }
            Spacer()
            HStack(spacing: Space.xs) {
                SpecDot(status: .ok); Text("matches").padding(.trailing, Space.s)
                SpecDot(status: .bad); Text("mismatch").padding(.trailing, Space.s)
                SpecDot(status: .none); Text("not run")
            }
            .font(Typo.caption)
            .foregroundStyle(Palette.faint.color)
            .padding(.horizontal, Space.s)
            Text("Each dot is the spec check result from the last run.")
                .font(Typo.caption)
                .foregroundStyle(Palette.faint.color)
                .padding(.horizontal, Space.s)
        }
        .padding(Space.l)
        .padding(.top, Space.xxl)
    }
}

/// The Specly mark on its bottle-green tile (vector asset `AppMarkTile`, from `logo/final/tile.svg`).
/// The Dock icon is `AppIcon.icon`; this flat tile is for in-app use where Liquid Glass does not apply.
struct AppMark: View {
    var size: CGFloat = 56

    var body: some View {
        Image("AppMarkTile")
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.226, style: .continuous))
            // A 1pt hairline instead of a shadow: content never gets a shadow (kn-visual rule 4).
            .overlay(RoundedRectangle(cornerRadius: size * 0.226, style: .continuous).strokeBorder(Palette.line.color, lineWidth: 1))
            .accessibilityHidden(true)
    }
}

private struct StartAction: View {
    let symbol: String
    let title: String
    let detail: String
    let keys: [String]
    var prominent = false
    var action: () -> Void = {}
    @State private var hovering = false
    @Environment(Theme.self) private var theme

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.m) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(prominent ? theme.accent.base.color : Palette.muted.color)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(Typo.body.weight(.semibold)).foregroundStyle(Palette.ink.color)
                    Text(detail).font(Typo.caption).foregroundStyle(Palette.muted.color)
                }
                Spacer()
                Keycaps(keys: keys)
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s + 2)
            .background {
                if prominent {
                    RoundedRectangle(cornerRadius: Radius.m, style: .continuous).fill(theme.accent.soft.color.opacity(hovering ? 1 : 0.7))
                } else if hovering {
                    RoundedRectangle(cornerRadius: Radius.m, style: .continuous).fill(Palette.selection.color)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct ICloudCollectionRow: View {
    let summary: SyncedCollectionSummary
    var action: () -> Void = {}
    @State private var hovering = false

    private var detailText: String {
        let reqText = summary.requestCount == 1
            ? String(localized: "1 request")
            : String(localized: "\(summary.requestCount) requests")
        return "\(reqText) · iCloud"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.m) {
                Image(systemName: "icloud")
                    .font(.system(size: 14))
                    .foregroundStyle(Palette.muted.color)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: summary.name)
                        .font(Typo.body.weight(.medium))
                        .foregroundStyle(Palette.ink.color)
                        .lineLimit(1)
                    Text(verbatim: detailText)
                        .font(Typo.caption)
                        .foregroundStyle(Palette.muted.color)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Palette.faint.color)
                    .opacity(hovering ? 1 : 0)
            }
            .padding(.horizontal, Space.s)
            .padding(.vertical, Space.s)
            .background(hovering ? Palette.selection.color : .clear, in: RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct RecentRow: View {
    let recent: RecentCollection
    var action: () -> Void = {}
    var onRemove: (() -> Void)? = nil
    var onRevealInFinder: (() -> Void)? = nil
    @State private var hovering = false

    var body: some View {
        HStack(spacing: Space.s) {
            Button(action: action) {
                HStack(spacing: Space.m) {
                    Image(systemName: recent.symbol)
                        .font(.system(size: 14))
                        .foregroundStyle(Palette.muted.color)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: recent.name).font(Typo.body.weight(.medium)).foregroundStyle(Palette.ink.color).lineLimit(1)
                        Text(verbatim: recent.location).font(Typo.caption).foregroundStyle(Palette.muted.color).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if hovering, let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.faint.color)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Remove from Recent"))
                .accessibilityLabel(String(localized: "Remove \(recent.name) from Recent"))
            } else {
                SpecDot(status: recent.status)
            }
        }
        .padding(.horizontal, Space.s)
        .padding(.vertical, Space.s)
        .background(hovering ? Palette.selection.color : .clear, in: RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            Button(action: action) {
                Label("Open", systemImage: "arrow.up.right.square")
            }
            if let onRevealInFinder {
                Button(action: onRevealInFinder) {
                    Label("Reveal in Finder", systemImage: "folder")
                }
            }
            if let onRemove {
                Divider()
                Button(role: .destructive, action: onRemove) {
                    Label("Remove from Recent", systemImage: "trash")
                }
            }
        }
    }
}

private struct Entrance: ViewModifier {
    /// Beats in the welcome entrance (0 to 2.5 in half steps), so the whole spread fits the
    /// stagger budget.
    static let beats = 6
    let shown: Bool
    let beat: Double
    let reduce: Bool

    func body(content: Content) -> some View {
        content
            .opacity(shown || reduce ? 1 : 0)
            .offset(y: shown || reduce ? 0 : 8)
            .animation(reduce ? nil : Motion.gentle.delay(beat * Motion.staggerStep(count: Self.beats)), value: shown)
    }
}

extension View {
    /// Beat-based entrance: groups appear one after another, off under Reduce Motion.
    func entrance(_ shown: Bool, beat: Double, reduce: Bool) -> some View {
        modifier(Entrance(shown: shown, beat: beat, reduce: reduce))
    }
}

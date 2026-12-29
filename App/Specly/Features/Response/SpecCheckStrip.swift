import AppKit
import SwiftUI

/// The strip above every response body: "Matches spec", "N spec mismatches" with the findings, or a
/// warning-only result (undeclared status or content type, format).
struct SpecCheckStrip: View {
    let sample: ResponseDisplay
    /// Opens the response's OpenAPI contract in the Spec tab.
    var openSpec: (() -> Void)? = nil
    /// Ignores the current findings for this request (collapsible to a subtle restore bar).
    var ignoreFindings: (() -> Void)? = nil
    /// Restores previously ignored findings for this request.
    var restoreFindings: (() -> Void)? = nil
    /// Whether the current findings are ignored.
    var isIgnored: Bool = false
    /// Called after Markdown findings are copied to the pasteboard.
    var onCopy: (() -> Void)? = nil
    /// Opens the per-field drift view; `nil` hides the button (live mode has no drift view yet).
    var openDrift: (() -> Void)? = nil

    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var total: Int { sample.totalIssueCount ?? sample.issues.count }
    private var mismatches: Int { sample.mismatchCount + max(0, total - sample.issues.count) }

    private var summary: some View {
        Text("· \(sample.checkedAgainst)")
            .font(Typo.callout)
            .foregroundStyle(Self.tone(ok: sample.issues.isEmpty, warningsOnly: sample.hasWarningsOnly, status: sample.statusCode).foreground.opacity(0.8))
            .lineLimit(1)
    }

    var body: some View {
        let ok = sample.issues.isEmpty
        if !ok && isIgnored {
            ignoredStrip
        } else {
            activeStrip(ok: ok)
        }
    }

    private var ignoredStrip: some View {
        HStack(spacing: Space.s) {
            Image(systemName: "eye.slash")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Palette.muted.color)
                .accessibilityHidden(true)
            Text(verbatim: "\(title) · \(String(localized: "ignored"))")
                .font(Typo.callout)
                .foregroundStyle(Palette.muted.color)
                .lineLimit(1)
            Spacer(minLength: 0)
            if let openSpec {
                StripIconButton(
                    symbol: "doc.text.magnifyingglass",
                    title: String(localized: "Spec"),
                    help: String(localized: "Show this response in the spec"),
                    hoverTint: Palette.ink.color,
                    action: openSpec
                )
            }
            if let restoreFindings {
                StripIconButton(
                    symbol: "eye",
                    title: String(localized: "Show"),
                    help: String(localized: "Show these findings again"),
                    hoverTint: Palette.ink.color,
                    action: restoreFindings
                )
            }
        }
        .foregroundStyle(Palette.muted.color)
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .speclyCard(fill: Palette.selection.color.opacity(0.6), stroke: Palette.line.color)
        .accessibilityElement(children: .contain)
    }

    private func activeStrip(ok: Bool) -> some View {
        let tone = Self.tone(ok: ok, warningsOnly: sample.hasWarningsOnly, status: sample.statusCode)
        return VStack(alignment: .leading, spacing: Space.s) {
            // Short of room, the buttons lose their titles, then move into a menu; the title is cut last.
            ViewThatFits(in: .horizontal) {
                headline(ok: ok) { actionButtons(tone: tone, titles: true) }
                headline(ok: ok) { actionButtons(tone: tone, titles: false) }
                headline(ok: ok, fixedTitle: false) { actionMenu }
            }
            .foregroundStyle(tone.foreground)

            if !ok {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(sample.issues) { issue in
                        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                            Circle().fill(issue.kind == .warning ? Palette.warn.color : Palette.bad.color).frame(width: 6, height: 6)
                                .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3 }
                            Text(issue.field).font(Typo.codeSmall.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                            Text(issue.message).font(Typo.callout).lineLimit(1).truncationMode(.tail)
                        }
                        .foregroundStyle(Palette.ink.color)
                        .help(issue.message)
                    }
                    if total > sample.issues.count {
                        Text("and \(total - sample.issues.count) more, marked in the body")
                            .font(Typo.caption)
                            .foregroundStyle(Palette.muted.color)
                    }
                }
            }
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .speclyCard(fill: tone.soft, stroke: tone.foreground.opacity(0.25))
        .opacity(appeared || reduceMotion ? 1 : 0)
        // Seen on every send: a 120 ms fade, no movement (kn-motion, many-times-a-day tier).
        .onAppear { withMotion(Motion.fast) { appeared = true } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.updatesFrequently)
    }

    /// Icon, title, what it was checked against, then the actions.
    private func headline(ok: Bool, fixedTitle: Bool = true, @ViewBuilder actions: () -> some View) -> some View {
        HStack(spacing: Space.s) {
            Image(systemName: ok && !isFailure ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .accessibilityHidden(true)
            // The title keeps one line; the summary after it gives up its room first: whole, then
            // cut at the tail, then hidden once fewer than a few words would show.
            Text(title)
                .font(Typo.heading)
                .lineLimit(1)
                .fixedSize(horizontal: fixedTitle && !ok, vertical: false)
                .layoutPriority(1)
            ViewThatFits(in: .horizontal) {
                summary
                summary
                    .truncationMode(.tail)
                    .frame(minWidth: 96, idealWidth: 96, maxWidth: .infinity, alignment: .leading)
                Color.clear.frame(width: 0, height: 0)
            }
            // No ideal width of its own, so a long summary never costs the buttons their titles.
            .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
            .help(sample.checkedAgainst)
            if !ok {
                actions()
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(2)
            }
        }
    }

    private struct StripAction: Identifiable {
        let symbol: String
        let title: String
        let help: String
        let run: () -> Void
        var id: String { symbol }
    }

    private var actions: [StripAction] {
        var list: [StripAction] = []
        if let openSpec {
            list.append(.init(symbol: "doc.text.magnifyingglass", title: String(localized: "Spec"),
                              help: String(localized: "Show this response in the spec"), run: openSpec))
        }
        if let ignoreFindings {
            list.append(.init(symbol: "eye.slash", title: String(localized: "Ignore"),
                              help: String(localized: "Ignore these mismatches for this request"), run: ignoreFindings))
        }
        list.append(.init(symbol: "doc.on.clipboard", title: String(localized: "Copy"),
                          help: String(localized: "Copy a Markdown note for the backend team")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(markdown, forType: .string)
            onCopy?()
        })
        if let openDrift {
            list.append(.init(symbol: "tablecells", title: String(localized: "Compare"),
                              help: String(localized: "Compare field by field (⇧⌘D)"), run: openDrift))
        }
        return list
    }

    private func actionButtons(tone: Tone, titles: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(actions) { action in
                StripIconButton(symbol: action.symbol, title: action.title, showsTitle: titles, help: action.help,
                                hoverTint: tone.foreground, action: action.run)
            }
        }
    }

    private var actionMenu: some View {
        Menu {
            ForEach(actions) { action in
                Button(action.title, systemImage: action.symbol, action: action.run)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help(String(localized: "Actions for these findings"))
        .accessibilityLabel(String(localized: "Actions for these findings"))
    }

    /// A 4xx or 5xx: the request did not work, even when the spec documents the status.
    private var isFailure: Bool { sample.statusCode >= 400 }

    /// Status colour by meaning (kn-visual rule 7): a failed request is never shown in the success tone.
    /// Findings decide first; with none, a 4xx is a warning and a 5xx is bad.
    static func tone(ok: Bool, warningsOnly: Bool, status: Int) -> Tone {
        if !ok { return warningsOnly ? .warn : .bad }
        if status >= 500 { return .bad }
        if status >= 400 { return .warn }
        return .ok
    }

    private var title: String {
        if sample.issues.isEmpty {
            // Say what was checked: a status the spec lists is not a checked body.
            if sample.notInSpec { return String(localized: "Not checked: this request is not in the spec") }
            // The status is declared, but it is still a failure: say it is documented, not that it matches.
            if isFailure { return String(localized: "\(sample.statusCode) is documented in the spec") }
            return sample.unchecked ? String(localized: "Status matches spec · no body schema to check")
                : String(localized: "Matches spec")
        }
        if sample.hasWarningsOnly && total == sample.issues.count { return String(localized: "\(total) warnings") }
        return String(localized: "\(total) spec mismatches")
    }

    /// The findings as Markdown for "Copy cho backend".
    private var markdown: String {
        var lines = ["**\(title)** · \(sample.checkedAgainst) · \(sample.statusCode) \(sample.statusText)", ""]
        lines += sample.issues.map { "- `\($0.field)`: \($0.message)" }
        if total > sample.issues.count { lines.append("- " + String(localized: "and \(total - sample.issues.count) more")) }
        return lines.joined(separator: "\n")
    }
}

/// Spec strip action: icon and a one-word label (the icon alone in a narrow pane), the tooltip says the rest.
private struct StripIconButton: View {
    let symbol: String
    let title: String
    var showsTitle = true
    let help: String
    var hoverTint: Color = Palette.bad.color
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 11, weight: .medium))
                if showsTitle {
                    Text(verbatim: title)
                        .font(Typo.caption.weight(.medium))
                        .lineLimit(1)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(hovering ? hoverTint.opacity(0.14) : .clear,
                            in: RoundedRectangle(cornerRadius: Radius.xs + 1, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(title)
        .accessibilityHint(help)
    }
}

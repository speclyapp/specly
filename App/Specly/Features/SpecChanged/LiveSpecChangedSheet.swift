import SpeclyCore
import SpeclyOpenAPI
import SwiftUI

/// Live "Spec changed" sheet: the operations the new spec adds, changes and removes (worker-0's `SpecDiff`), what
/// "Update requests" does to each request the user edited (`RequestRebaser`), and Later / Update requests.
/// Every conflict keeps the user's value unless they pick the spec's; nothing is dropped silently.
struct LiveSpecChangedSheet: View {
    @Bindable var model: AppModel
    var onLater: () -> Void = {}
    var onApplied: () -> Void = {}

    @State private var previews: [RebasePreview] = []
    @State private var useSpec: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(Space.xl)
            Divider().overlay(Palette.line.color)
            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) {
                    if let diff = model.pendingSpecChange?.diff {
                        operations(diff)
                    }
                    if !previews.isEmpty { yourRequests }
                }
                .padding(Space.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 420)
            Divider().overlay(Palette.line.color)
            footer.padding(Space.xl)
        }
        .frame(width: 620)
        .sheetBackground()
        .onAppear { previews = model.rebasePreview() }
    }

    // MARK: Header

    private var header: some View {
        let pending = model.pendingSpecChange
        let diff = pending?.diff ?? SpecDiff()
        return HStack(alignment: .top, spacing: Space.m) {
            Image(systemName: "arrow.triangle.2.circlepath.doc.on.clipboard")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(Palette.warn.color)
                .frame(width: 40, height: 40)
                .background(Palette.warnSoft.color, in: RoundedRectangle(cornerRadius: Radius.m, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("\(model.live?.specFileName ?? "Spec") changed").font(Typo.title)
                Text(verbatim: subtitle(pending))
                    .font(Typo.callout)
                    .foregroundStyle(Palette.muted.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            HStack(spacing: Space.xs) {
                count(diff.added.count, tone: .ok, symbol: "plus", label: String(localized: "added"))
                count(diff.changed.count, tone: .warn, symbol: "pencil", label: String(localized: "changed"))
                count(diff.removed.count, tone: .bad, symbol: "minus", label: String(localized: "removed"))
            }
        }
    }

    private func subtitle(_ pending: PendingSpecChange?) -> String {
        let source = model.live?.specURL.absoluteString ?? ""
        guard let pending else { return source }
        let time = pending.checkedAt.formatted(date: .omitted, time: .shortened)
        return pending.changeCount == 1 ? String(localized: "\(source) · checked at \(time) · 1 operation changed")
            : String(localized: "\(source) · checked at \(time) · \(pending.changeCount) operations changed")
    }

    private func count(_ value: Int, tone: Tone, symbol: String, label: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 9, weight: .semibold))
            Text(verbatim: "\(value)").font(Typo.digits(11, weight: .semibold))
        }
        .foregroundStyle(tone.foreground)
        .padding(.horizontal, 6)
        .frame(height: 20)
        .background(tone.soft, in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(value) \(label)")
    }

    // MARK: Operations

    @ViewBuilder
    private func operations(_ diff: SpecDiff) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionLabel(text: String(localized: "Operations"))
            ForEach(Array(diff.added.enumerated()), id: \.offset) { _, op in
                OperationLine(symbol: "plus", tone: .ok, method: op.method.rawValue, path: op.path, detail: op.summary, notes: [])
            }
            ForEach(Array(diff.changed.enumerated()), id: \.offset) { _, op in
                OperationLine(symbol: "pencil", tone: .warn, method: op.method.rawValue, path: op.path,
                              detail: op.previousPath.map { String(localized: "was \($0)") },
                              notes: op.changes.map(Self.describe))
            }
            ForEach(Array(diff.removed.enumerated()), id: \.offset) { _, op in
                OperationLine(symbol: "minus", tone: .bad, method: op.method.rawValue, path: op.path, detail: op.summary, notes: [])
            }
        }
    }

    /// One short line per change inside an operation.
    static func describe(_ change: SpeclyOpenAPI.SpecChange) -> String {
        let name = change.name.map { "`\($0)`" } ?? ""
        let place = change.location.map { " (\($0.rawValue))" } ?? ""
        switch change.kind {
        case .parameterAdded: return String(localized: "Parameter \(name)\(place) added")
        case .parameterRemoved: return String(localized: "Parameter \(name)\(place) removed")
        case .parameterRenamed: return String(localized: "Parameter renamed to \(name)\(place)")
        case .parameterRequiredChanged: return String(localized: "Parameter \(name) required changed")
        case .requestBodyAdded: return String(localized: "Request body added")
        case .requestBodyRemoved: return String(localized: "Request body removed")
        case .requestBodyRequiredChanged: return String(localized: "Request body required changed")
        case .responseAdded: return String(localized: "Response \(change.status ?? "") added")
        case .responseRemoved: return String(localized: "Response \(change.status ?? "") removed")
        case .mediaTypeAdded: return String(localized: "Media type \(change.mediaType ?? "") added")
        case .mediaTypeRemoved: return String(localized: "Media type \(change.mediaType ?? "") removed")
        case .operationIdChanged: return String(localized: "Operation id changed")
        case .deprecatedChanged: return String(localized: "Deprecated changed")
        default:
            let where_ = [change.area.rawValue, change.status, change.pointer].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            return String(localized: "Schema: \(change.kind.rawValue) at \(where_)")
        }
    }

    // MARK: Your requests

    private var yourRequests: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionLabel(text: String(localized: "Your requests"))
            ForEach(previews) { preview in
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(verbatim: preview.title).font(Typo.codeSmall.weight(.semibold))
                    if preview.removed {
                        note(String(localized: "The new spec has no such operation. Update requests keeps your request in this API's settings; it is not deleted."), tone: .bad)
                    } else if let result = preview.result {
                        if !result.changes.isEmpty {
                            note(result.changes.count == 1 ? String(localized: "1 update from the spec")
                                 : String(localized: "\(result.changes.count) updates from the spec"), tone: .neutral)
                        }
                        ForEach(Array(result.conflicts.enumerated()), id: \.offset) { index, conflict in
                            conflictRow(conflict, key: RebasePreview.key(preview.id, index))
                        }
                        if result.changes.isEmpty && result.conflicts.isEmpty {
                            note(String(localized: "Nothing to update; your edits stay."), tone: .neutral)
                        }
                    }
                }
                .padding(Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .speclyCard()
            }
        }
    }

    private func conflictRow(_ conflict: RebaseConflict, key: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(Palette.warn.color)
                .accessibilityHidden(true)
            Text(verbatim: Self.describe(conflict)).font(Typo.callout).foregroundStyle(Palette.ink.color)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Space.s)
            if conflict.kind == .valueBothChanged || conflict.kind == .bodyEdited {
                Toggle("Use the spec's value", isOn: Binding(
                    get: { useSpec.contains(key) },
                    set: { if $0 { useSpec.insert(key) } else { useSpec.remove(key) } }))
                    .toggleStyle(.checkbox)
                    .font(Typo.caption)
            }
        }
    }

    static func describe(_ conflict: RebaseConflict) -> String {
        let name = conflict.name ?? ""
        switch conflict.kind {
        case .parameterRemoved:
            return String(localized: "\(name) is no longer in the spec; kept as your own row")
        case .parameterRenamed:
            return String(localized: "\(name) was probably renamed to \(conflict.spec ?? "?"); your row is kept and the new one added")
        case .valueBothChanged:
            return String(localized: "\(name): you set \(conflict.yours ?? "") and the spec now gives \(conflict.spec ?? "")")
        case .bodyEdited:
            return String(localized: "You edited the body and the spec's template changed; yours is kept")
        case .bodyRemoved:
            return String(localized: "The spec no longer has a body; yours is kept")
        }
    }

    private func note(_ text: String, tone: Tone) -> some View {
        Text(verbatim: text).font(Typo.callout)
            .foregroundStyle(tone == .neutral ? Palette.muted.color : tone.foreground)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Footer

    private var footer: some View {
        let removed = previews.filter(\.removed).count
        let alreadyKept = model.authStore?.removedRequests.count ?? 0
        return HStack(spacing: Space.s) {
            Image(systemName: "lock.shield").foregroundStyle(Palette.ok.color).accessibilityHidden(true)
            Text(verbatim: model.isDiskCollection ? String(localized: "Your requests stay as they are in the collection's files.")
                 : removed + alreadyKept == 0 ? String(localized: "Your edits are always kept.")
                 : removed + alreadyKept == 1 ? String(localized: "Your edits are always kept. Kept: 1 request for an operation the spec removed.")
                 : String(localized: "Your edits are always kept. Kept: \(removed + alreadyKept) requests for operations the spec removed."))
                .font(Typo.callout)
                .foregroundStyle(Palette.muted.color)
            Spacer()
            Button("Later", action: onLater)
                .buttonStyle(.speclySecondary)
                .keyboardShortcut(.cancelAction)
            Button(model.isDiskCollection ? String(localized: "Use New Spec") : String(localized: "Update requests")) {
                model.applyPendingSpec(useSpec: useSpec)
                onApplied()
            }
            .buttonStyle(.speclyPrimary)
            .keyboardShortcut(.defaultAction)
        }
    }
}

/// One operation in the diff: a tone mark, method and path, a short detail, and its changes.
private struct OperationLine: View {
    let symbol: String
    let tone: Tone
    let method: String
    let path: String
    let detail: String?
    let notes: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                Image(systemName: symbol).font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(tone.foreground)
                    .frame(width: 18, height: 18)
                    .background(tone.soft, in: RoundedRectangle(cornerRadius: Radius.xs, style: .continuous))
                    .accessibilityHidden(true)
                Text(verbatim: method.uppercased()).font(Typo.method).foregroundStyle(Palette.muted.color)
                Text(verbatim: path).font(Typo.codeSmall).foregroundStyle(Palette.ink.color)
                if let detail { Text(verbatim: detail).font(Typo.caption).foregroundStyle(Palette.muted.color).lineLimit(1) }
            }
            ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                Text(verbatim: "· " + note).font(Typo.caption).foregroundStyle(Palette.muted.color).padding(.leading, 26)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

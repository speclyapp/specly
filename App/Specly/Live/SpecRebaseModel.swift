import Foundation
import SpeclyCore
import SpeclyOpenAPI

/// What "Update requests" will do to one request the user edited (worker-0's `RequestRebaser`).
struct RebasePreview: Identifiable, Sendable {
    /// The request's id in the open spec.
    let id: String
    /// `GET /items` as the user knows it.
    let title: String
    /// The operation's id in the new spec, or nil when the new spec removed it.
    let newID: String?
    let result: RebaseResult?

    var removed: Bool { newID == nil }

    /// Key of one conflict, for "Use the spec's value".
    static func key(_ id: String, _ index: Int) -> String { "\(id)#\(index)" }
}

@MainActor
extension AppModel {
    /// The requests the user edited in this session, rebased onto the pending spec (nothing is applied yet).
    func rebasePreview() -> [RebasePreview] {
        guard let live, let pending = pendingSpecChange else { return [] }
        let newAPI = LiveAPI(parsed: pending.parsed, specURL: live.specURL)
        var out: [RebasePreview] = []
        for (id, draft) in drafts.sorted(by: { $0.key < $1.key }) {
            guard let old = live.operations[id], isEdited(draft, operation: old, in: live) else { continue }
            let title = "\(old.method.rawValue.uppercased()) \(old.path)"
            let diff = pending.diff.operation(method: old.method, oldPath: old.path)
            let newPath = diff?.path ?? old.path
            guard let (newID, new) = newAPI.operations.first(where: { $0.value.method == old.method && $0.value.path == newPath }).map({ ($0.key, $0.value) }) else {
                out.append(RebasePreview(id: id, title: title, newID: nil, result: nil))
                continue
            }
            let base = OperationRequest.generated(for: old, in: live.parsed)
            let saved = Self.operationRequest(draft, base: base)
            let result = RequestRebaser.rebase(saved, from: old, in: live.parsed, to: new, in: pending.parsed, diff: diff)
            out.append(RebasePreview(id: id, title: title, newID: newID, result: result))
        }
        return out
    }

    /// Moves to the pending spec: rebased requests keep the user's edits (conflicts keep "yours" unless their key
    /// is in `useSpec`), untouched requests start from the new spec, requests of removed operations are kept aside
    /// in the per-spec settings (``AuthSettingsStore/keepRemoved(_:)``), so a relaunch keeps them.
    func applyPendingSpec(useSpec: Set<String> = []) {
        guard let live, let pending = pendingSpecChange else { return }
        if isDiskCollection {
            // The requests are the collection's files, not generated from the spec: only the spec copy changes.
            adoptLinkedSpec(pending.parsed)
            specValidators = pending.validators
            pendingSpecChange = nil
            specSync = .checked(at: pending.checkedAt)
            return
        }
        let previews = rebasePreview()
        var updated = LiveAPI(parsed: pending.parsed, specURL: live.specURL)
        updated.pageURL = live.pageURL
        var newDrafts: [String: RequestDraft] = [:]
        var kept: [RemovedRequest] = []
        for preview in previews {
            guard let newID = preview.newID, var result = preview.result, let operation = updated.operations[newID] else {
                if let draft = drafts[preview.id] { kept.append(Self.removedRequest(preview.id, draft, sensitive: credentialNames(in: live))) }
                continue
            }
            for (index, conflict) in result.conflicts.enumerated() where useSpec.contains(RebasePreview.key(preview.id, index)) {
                Self.useSpecValue(conflict, in: &result.request)
            }
            var fresh = RequestDraft(operationID: newID, operation: operation, generator: updated.generator, root: updated.parsed.document.root,
                                     templates: updated.uploads.templates(for: operation))
            if let old = drafts[preview.id] { Self.apply(result.request, from: old, to: &fresh) }
            newDrafts[newID] = fresh
        }
        // On disk in the per-spec settings, so a relaunch does not lose them.
        authStore?.keepRemoved(kept)
        let selection = previews.first { $0.id == selectedRequestID }?.newID
            ?? (updated.operations[selectedRequestID] != nil ? selectedRequestID : updated.groups.first?.items.first?.id ?? "")
        self.live = updated
        drafts = newDrafts
        responses = responses.filter { updated.operations[$0.key] != nil }
        specValidators = pending.validators
        pendingSpecChange = nil
        specSync = .checked(at: pending.checkedAt)
        selectedRequestID = selection
        response = responses[selection] ?? .idle
    }

    // MARK: Conversion

    /// Names (lowercased) whose values are never written: the usual credential headers and every API key the spec declares.
    func credentialNames(in live: LiveAPI) -> Set<String> {
        var names: Set<String> = ["authorization", "proxy-authorization", "cookie"]
        for scheme in live.spec.securitySchemes where scheme.type.lowercased() == "apikey" {
            if let name = scheme.name { names.insert(name.lowercased()) }
        }
        return names
    }

    /// A removed operation's request for disk: values as typed (templates unresolved), credential values blanked.
    static func removedRequest(_ id: String, _ draft: RequestDraft, sensitive: Set<String>) -> RemovedRequest {
        let rows: [RemovedRequest.Row] = draft.params.map { param in
            let secret = sensitive.contains(param.name.lowercased()) && !param.value.isEmpty
            return .init(name: param.name, location: param.location.rawValue, value: secret ? "" : param.value,
                         enabled: param.enabled, notKept: secret ? true : nil)
        }
        return RemovedRequest(id: id, method: draft.method.uppercased(), path: draft.pathTemplate, params: rows,
                              body: draft.bodyKind == .text && !draft.body.isEmpty ? draft.body : nil, removedAt: Date())
    }

    /// Whether the draft differs from what the spec generates (values, on/off, user rows, body).
    private func isEdited(_ draft: RequestDraft, operation: APIOperation, in live: LiveAPI) -> Bool {
        let fresh = RequestDraft(operationID: draft.operationID, operation: operation, generator: live.generator,
                                 root: live.parsed.document.root, templates: live.uploads.templates(for: operation))
        let rows = { (d: RequestDraft) in d.params.map { "\($0.location.rawValue)|\($0.name)|\($0.value)|\($0.enabled)|\($0.fromSpec)" } }
        return rows(draft) != rows(fresh) || draft.body != fresh.body || draft.bodyKind != fresh.bodyKind
            || draft.graphqlQuery != fresh.graphqlQuery || draft.graphqlVariables != fresh.graphqlVariables
            || draft.graphqlOperationName != fresh.graphqlOperationName
    }

    /// The draft as the rebaser sees it. Only text bodies take part; other bodies count as untouched (their parts and
    /// files stay as they are).
    static func operationRequest(_ draft: RequestDraft, base: OperationRequest) -> OperationRequest {
        // A spec row left empty is untouched: it counts as the old spec's value (the example shown as a placeholder).
        var baseRows = base.params
        let params = draft.params.map { row -> OperationRequest.Param in
            var value = row.value
            if row.fromSpec, value.isEmpty, let index = baseRows.firstIndex(where: { $0.location == row.location && $0.name == row.name }) {
                value = baseRows.remove(at: index).value
            }
            return OperationRequest.Param(name: row.name, location: row.location, value: value, enabled: row.enabled, fromSpec: row.fromSpec)
        }
        let body: Body
        switch draft.bodyKind {
        case .text where draft.bodyMediaType.map(MediaTypeInfo.isJSON) ?? true:
            body = draft.body.isEmpty ? .none : .json(draft.body)
        case .text:
            body = .raw(content: draft.body, contentType: draft.bodyMediaType)
        default:
            body = base.body
        }
        return OperationRequest(method: draft.method, path: draft.pathTemplate, params: params, body: body)
    }

    /// Copies the rebased rows and text body into a draft made for the new operation (types and descriptions come
    /// from the new spec; rows it does not have are kept as user rows).
    static func apply(_ request: OperationRequest, from old: RequestDraft, to draft: inout RequestDraft) {
        var specRows = draft.params
        var out: [DraftParam] = []
        for param in request.params {
            if param.fromSpec, let index = specRows.firstIndex(where: { $0.location == param.location && $0.name == param.name }) {
                var row = specRows.remove(at: index)
                let oldRow = old.params.first { $0.location == param.location && $0.name == param.name }
                // An empty row stays empty when the rebase only brought the spec's example back.
                let untouched = (oldRow?.value.isEmpty ?? true) && param.value == row.example
                row.value = untouched ? "" : param.value
                row.enabled = param.enabled
                out.append(row)
            } else {
                out.append(.user(param.name, param.value, enabled: param.enabled, location: param.location))
            }
        }
        draft.params = out + specRows
        switch (old.bodyKind, request.body) {
        case (.text, .json(let text)), (.text, .raw(let text, _)):
            draft.bodyKind = .text
            draft.body = text
        case (.text, .none):
            break
        default:
            // Multipart, form, file and GraphQL bodies are not rebased: keep the user's.
            draft.bodyKind = old.bodyKind
            draft.parts = old.parts
            draft.filePath = old.filePath
            draft.fileContentType = old.fileContentType
            draft.graphqlQuery = old.graphqlQuery
            draft.graphqlVariables = old.graphqlVariables
            draft.graphqlOperationName = old.graphqlOperationName
        }
    }

    /// "Use the spec's value" for one conflict.
    static func useSpecValue(_ conflict: RebaseConflict, in request: inout OperationRequest) {
        switch conflict.kind {
        case .valueBothChanged:
            guard let name = conflict.name, let spec = conflict.spec,
                  let index = request.params.firstIndex(where: { $0.name == name && $0.location == conflict.location }) else { return }
            request.params[index].value = spec
        case .bodyEdited:
            if let body = conflict.specBody { request.body = body }
        case .parameterRemoved, .parameterRenamed, .bodyRemoved:
            break
        }
    }
}

import AppKit
import SpeclyCore
import SpeclyImport
import SpeclyOpenAPI
import SwiftUI

/// Request editor in live mode: the operation's params from the spec (editable, prefilled from
/// examples, defaults or the example generator), body from the example generator, Send / Stop.
struct LiveRequestPane: View {
    @Bindable var model: AppModel
    @SwiftUI.Environment(Theme.self) private var theme
    @State private var editingURL = false
    @State private var urlText = ""
    @State private var urlFocus = 0
    @State private var pathMismatch = false
    @State private var sendButtonState: TactileActionState = .idle
    @State private var sendResetTask: Task<Void, Never>?
    @State private var wasSending = false

    private static let editableMethods: [HTTPMethod] = [.GET, .POST, .PUT, .PATCH, .DELETE, .HEAD, .OPTIONS]

    private func startEditingURL() {
        urlText = model.urlEditText
        pathMismatch = false
        editingURL = true
        urlFocus += 1
    }

    private func handleURLPaste(_ pasted: String) -> Bool {
        let trimmed = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("curl ") || lower.hasPrefix("curl\t") || lower.hasPrefix("$ curl ") else {
            return false
        }
        guard let imported = try? CurlImport.request(from: trimmed) else {
            return false
        }
        let notes = model.applyCurl(imported.request)
        editingURL = false
        urlText = model.urlEditText
        pathMismatch = false
        if imported.request.body != .none {
            model.requestTab = .body
        }
        let summary = "\(imported.request.method.uppercased()) \(imported.request.url)"
        model.reloadToasts.push(
            String(localized: "Imported cURL"),
            detail: notes.first ?? summary,
            symbol: "terminal",
            tone: .ok,
            key: "paste-curl"
        )
        return true
    }

    private var responsePhaseKey: String {
        switch model.response {
        case .idle: "idle"
        case .sending: "sending"
        case let .loaded(sample, _): "loaded:\(sample.statusCode):\(sample.durationMs):\(sample.sizeBytes)"
        case let .failed(code, _, _): "failed:\(code)"
        case .streaming: "streaming"
        case .large: "large"
        }
    }

    private func syncSendButtonState() {
        switch model.response {
        case .sending:
            sendResetTask?.cancel()
            wasSending = true
            sendButtonState = .loading(String(localized: "Sending…"))
        case let .loaded(sample, _):
            guard wasSending else { return }
            wasSending = false
            sendResetTask?.cancel()
            let code = sample.statusCode
            if code < 400 {
                let phrase = sample.statusText.isEmpty ? HTTPStatusText.phrase(code) : sample.statusText
                let compactLabel = phrase.count <= 10 ? "\(code) \(phrase)" : "\(code)"
                sendButtonState = .success(compactLabel)
                sendResetTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1350))
                    guard !Task.isCancelled else { return }
                    sendButtonState = .idle
                }
            } else {
                sendButtonState = .error("\(code)")
                sendResetTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1750))
                    guard !Task.isCancelled else { return }
                    sendButtonState = .idle
                }
            }
        case let .failed(code, message, _):
            guard wasSending else { return }
            wasSending = false
            sendResetTask?.cancel()
            if code == "cancelled" {
                sendButtonState = .idle
            } else {
                sendButtonState = .error(String(localized: "Failed"))
                model.reloadToasts.push(
                    String(localized: "Request failed"),
                    detail: message,
                    symbol: "exclamationmark.triangle.fill",
                    tone: .bad,
                    key: "request-failed"
                )
                sendResetTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1800))
                    guard !Task.isCancelled else { return }
                    sendButtonState = .idle
                }
            }
        case .streaming, .large, .idle:
            if wasSending {
                wasSending = false
                sendResetTask?.cancel()
                sendButtonState = .idle
            }
        }
    }

    var body: some View {
        if let draft = model.currentDraft {
            editor(draft)
        } else {
            VStack(spacing: Space.m) {
                Image(systemName: "sidebar.left").font(.system(size: 26, weight: .light)).foregroundStyle(Palette.faint.color)
                Text(model.live == nil ? "Open an API to start (⌘O)" : "Select a request")
                    .font(Typo.callout).foregroundStyle(Palette.muted.color)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.pane.color)
        }
    }

    private func editor(_ draft: RequestDraft) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            titleLine.padding(.horizontal, Space.m).padding(.top, Space.m)
            urlBar(draft).padding(.horizontal, Space.m).padding(.top, Space.s)
            // Missing required values are shown on their own field only (Params tab); Send
            // explains itself in its tooltip. No second banner here.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Space.s) {
                    SpeclySegmented(selection: $model.requestTab, items: tabs(draft), menu: { _ in AuthEditor.typeMenu(model: model) })
                        .fixedSize()
                    // The spec asks for auth and none is set up: a small chip by the Auth tab, not a bar.
                    if let note = model.authNote {
                        AuthNote(text: note, setUp: model.authSuggestions.isEmpty ? nil : { model.setUpAuthFromSpec() })
                            .fixedSize()
                    }
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.m)
            }
            // Files dropped on the tabs go to the body (multipart rows or the file body).
            .dropDestination(for: URL.self) { urls, _ in
                guard draft.hasBody, BodyFiles.add(urls.filter(\.isFileURL), to: model) else { return false }
                model.requestTab = .body
                return true
            }
            Divider().overlay(Palette.line.color)
            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) {
                    switch model.requestTab {
                    case .body:
                        bodyEditor(draft)
                    case .schema:
                        RequestSchemaEditorView(model: model, onToast: { message, tone in
                            model.reloadToasts.push(message, symbol: "doc.text.magnifyingglass", tone: tone, key: "schema")
                        })
                    case .headers:
                        HeadersTab(model: model)
                    case .auth:
                        authTab
                    case .captures:
                        CapturesTab(model: model)
                    case .tests:
                        ScriptsEditorView(model: model)
                    default:
                        if draft.params.contains(where: { $0.location == .path }) {
                            KVTable(title: String(localized: "Path"), rows: model.rowsBinding(.path), options: model.tableOptions(.path))
                        }
                        KVTable(title: String(localized: "Query"), rows: model.rowsBinding(.query), options: model.tableOptions(.query))
                    }
                }
                .padding(Space.m)
                // Never wider than the pane: the tab content takes the pane's width and its rows
                // shrink and truncate, instead of the scroll view growing past the column.
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Palette.pane.color)
        .onChange(of: responsePhaseKey) { _, _ in
            syncSendButtonState()
        }
        .onChange(of: model.selectedRequestID) { _, _ in
            sendResetTask?.cancel()
            wasSending = false
            sendButtonState = model.isSending ? .loading(String(localized: "Sending…")) : .idle
        }
        .onDisappear {
            sendResetTask?.cancel()
        }
        .alert(String(localized: "The body is not valid JSON"),
               isPresented: Binding(get: { model.invalidJSONWarning != nil }, set: { if !$0 { model.invalidJSONWarning = nil } })) {
            Button(String(localized: "Send anyway")) { model.sendAnyway() }
            Button(String(localized: "Cancel"), role: .cancel) { model.invalidJSONWarning = nil }
        } message: {
            Text(verbatim: (model.invalidJSONWarning ?? "") + "\n\n" + String(localized: "It is sent as written. You are asked once for this text."))
        }
    }

    private func tabs(_ draft: RequestDraft) -> [SpeclySegmented<AppModel.RequestTab>.Item] {
        var items: [SpeclySegmented<AppModel.RequestTab>.Item] = [
            .init(value: .params, title: "Params", count: draft.params.filter { ($0.location == .path || $0.location == .query) && $0.enabled }.count),
            .init(value: .headers, title: "Headers", count: draft.params.filter { $0.location == .header && $0.enabled }.count),
        ]
        if draft.hasBody { items.append(.init(value: .body, title: "Body")) }
        items.append(.init(
            value: .schema,
            title: "Schema",
            count: model.hasCustomSchemaForSelectedRequest ? 1 : nil,
            tone: model.hasCustomSchemaForSelectedRequest ? .ok : .neutral
        ))
        if model.authStore != nil {
            let summary = model.authTabSummary
            items.append(.init(value: .auth, title: String(localized: "Auth: \(summary)"), hasMenu: true,
                               accessibilityLabel: String(localized: "Auth type, \(summary)")))
        } else {
            items.append(.init(value: .auth, title: "Auth"))
        }
        if model.authStore != nil {
            // Save from response: values this request stores for later requests.
            items.append(.init(value: .captures, title: "Captures", count: model.currentCaptures.count))
            let enabledScripts = model.currentEnabledScriptCount
            let scriptTone: Tone = enabledScripts > 0 ? .ok : (model.currentRequestHasDisabledScripts ? .warn : .neutral)
            let scriptCount: Int? = enabledScripts > 0 ? enabledScripts : (model.currentRequestHasDisabledScripts ? model.currentScripts.count : nil)
            items.append(.init(value: .tests, title: "Scripts", count: scriptCount, tone: scriptTone))
        }
        return items
    }

    // MARK: Title and URL bar

    /// The operation's summary as the request title (the sidebar shows it too, above the path).
    @ViewBuilder
    private var titleLine: some View {
        let operation = model.currentOperation
        let summary = operation?.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = summary.isEmpty ? (operation?.operationId ?? model.selectedRequest?.path ?? "") : summary
        HStack(spacing: Space.s) {
            Text(verbatim: title)
                .font(Typo.paneTitle)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(operation?.description ?? title)
            Spacer(minLength: Space.s)
            Button {
                NSApp.sendAction(#selector(MainWindowController.showCookies(_:)), to: nil, from: nil)
            } label: {
                HStack(spacing: 4) {
                    Text(String(localized: "Cookies"))
                        .font(Typo.captionStrong)
                    if model.activeCookieCount > 0 {
                        Text("\(model.activeCookieCount)")
                            .font(Typo.digits(10.5, weight: .semibold))
                            .foregroundStyle(Palette.ink.color)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Palette.selection.color, in: Capsule())
                    }
                }
            }
            .buttonStyle(.specly(.ghost, size: .small))
            .fixedSize()
            .help(String(localized: "Manage session cookies (⌥⌘K)"))
            SpeclySegmented(
                selection: Binding(
                    get: { model.isWebSocketActive },
                    set: { model.setWebSocketMode($0) }
                ),
                items: [
                    .init(value: false, title: "HTTP"),
                    .init(value: true, title: "WS"),
                ],
                compact: true
            )
            .fixedSize()
            .help(String(localized: "Switch between HTTP/SSE and the WebSocket workbench"))
        }
    }

    /// Method, URL with variable chips, and Send inside the field at the trailing end.
    private func urlBar(_ draft: RequestDraft) -> some View {
        let missing = draft.missingRequired.map(\.name)
        let blocked = !missing.isEmpty
        let currentMethod = HTTPMethod(rawValue: draft.method.uppercased()) ?? model.selectedRequest?.method ?? .GET
        return HStack(spacing: Space.s) {
            if draft.isDiskRequest {
                Menu {
                    ForEach(Self.editableMethods, id: \.self) { choice in
                        Button {
                            guard var updated = model.currentDraft else { return }
                            updated.method = choice.rawValue
                            model.currentDraft = updated
                        } label: {
                            Text(choice.rawValue)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        MethodBadge(method: currentMethod, width: nil)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(Palette.faint.color)
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.leading, Space.s)
                .help(String(localized: "Change HTTP method"))
                .accessibilityLabel(String(localized: "HTTP method \(currentMethod.rawValue)"))
            } else {
                MethodBadge(method: currentMethod, width: nil)
                    .fixedSize()
                    .padding(.leading, Space.s)
            }
            // No Spacer here: a Spacer would take the free width before the server chip, which
            // has the lowest priority inside the URL, and the host would truncate beside empty space.
            Group {
                if editingURL {
                    // Editing: the path and query as text; the Query rows follow as you type.
                    KVCell(text: Binding(get: { urlText }, set: { text in
                               urlText = text
                               pathMismatch = !model.applyURLEdit(text)
                           }),
                           placeholder: draft.isDiskRequest ? "https://api.example.com/path or paste cURL" : "/path?name=value",
                           lookup: { model.variableInfo($0) },
                           focusTicket: urlFocus, accessibilityLabel: String(localized: "URL path and query"),
                           command: { command in
                               if command == .submit || command == .tab { editingURL = false; return true }
                               return false
                           }, paste: { pasted in
                               handleURLPaste(pasted)
                           }, onFocusChange: { if !$0 { editingURL = false } })
                        .help(pathMismatch ? String(localized: "The path no longer matches the spec's \(draft.pathTemplate); only the query is used") : "")
                } else {
                    URLChips(baseURL: model.baseURL, draft: draft, lookup: { model.variableInfo($0) })
                        .contentShape(Rectangle())
                        .onTapGesture { startEditingURL() }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction(named: String(localized: "Edit URL")) { startEditingURL() }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
            if let store = model.authStore {
                IdentityPicker(model: model, store: store)
                    .fixedSize(horizontal: true, vertical: false)
            }
            CopyActionButton(
                symbol: "terminal",
                kind: .ghost,
                size: .small,
                helpText: String(localized: "Copy as cURL (⌥⇧⌘C). Auth and unset variables are copied as {{placeholders}}."),
                accessibilityLabel: String(localized: "Copy as cURL"),
                copiedAnnouncement: String(localized: "Copied cURL")
            ) {
                let copied = model.copyAsCurl()
                if copied {
                    model.reloadToasts.push(String(localized: "Copied cURL"), symbol: "terminal", tone: .ok, key: "copy-curl")
                }
                return copied
            }
            .fixedSize(horizontal: true, vertical: false)
            Button {
                NSApp.sendAction(#selector(MainWindowController.showCodeSnippets(_:)), to: nil, from: nil)
            } label: {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.specly(.ghost, size: .small))
            .fixedSize(horizontal: true, vertical: false)
            .help(String(localized: "Generate Code Snippets… (⌥⌘G)"))
            .accessibilityLabel(String(localized: "Code Snippets"))
            if ProductionGuard.requiresHold(
                environmentName: model.diskStore?.activeEnvironmentName,
                targetURL: model.effectiveTargetURLForGuard,
                method: draft.method,
                mode: AppSettings.shared.productionGuardMode
            ) && !model.isSending && sendButtonState == .idle {
                let upperMethod = draft.method.uppercased()
                let guardTarget = model.effectiveTargetURLForGuard.isEmpty ? model.baseURL : model.effectiveTargetURLForGuard
                HoldToConfirmButton(
                    title: String(localized: "Hold to send"),
                    systemImage: "exclamationmark.shield.fill",
                    size: .small,
                    isBlocked: blocked,
                    confirmDialogTitle: String(localized: "Send \(upperMethod) to Production?"),
                    confirmDialogMessage: String(localized: "Target: \(guardTarget). Confirm to send this write request to Production."),
                    confirmActionTitle: String(localized: "Send \(upperMethod)"),
                    helpText: blocked
                        ? String(localized: "Fill in \(missing.joined(separator: ", ")) to send")
                        : String(localized: "Hold to send \(upperMethod) to Production"),
                    accessibilityHintText: blocked
                        ? String(localized: "Unavailable until \(missing.joined(separator: ", ")) is filled in")
                        : String(localized: "Protected Production write action. Press to confirm before sending."),
                    action: { if !blocked { model.send() } }
                )
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)
            } else {
                TactileActionButton(
                    title: String(localized: "Send"),
                    systemImage: "paperplane.fill",
                    state: model.isSending ? .loading(String(localized: "Sending…")) : sendButtonState,
                    size: .small,
                    isBlocked: blocked,
                    isSubdued: model.isWebSocketActive,
                    helpText: model.isSending
                        ? String(localized: "Click to stop request (⌘.)")
                        : (blocked
                           ? String(localized: "Fill in \(missing.joined(separator: ", ")) to send")
                           : String(localized: "Send the request (⌘↩)")),
                    accessibilityHintText: blocked ? String(localized: "Unavailable until \(missing.joined(separator: ", ")) is filled in") : "",
                    onCancel: { model.cancelSend() },
                    makeMenu: { sendActionsMenu(blocked: blocked) },
                    menuHelpText: String(localized: "More send options"),
                    action: { if !blocked { model.send() } }
                )
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)
            }
        }
        .padding(.trailing, 4)
        .frame(height: 32)
        .background(Palette.codeBackground.color, in: RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radius.s, style: .continuous).strokeBorder(Palette.line.color))
    }

    // MARK: Send split menu

    private func sendActionsMenu(blocked: Bool) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let sendItem = ClosureMenuItem(String(localized: "Send"), enabled: !blocked) {
            model.send()
        }
        sendItem.keyEquivalent = "\r"
        sendItem.keyEquivalentModifierMask = .command
        menu.addItem(sendItem)

        let saveItem = ClosureMenuItem(String(localized: "Send and Save Response…"), enabled: !blocked) {
            model.sendAndSaveResponse()
        }
        saveItem.keyEquivalent = "\r"
        saveItem.keyEquivalentModifierMask = [.command, .option]
        menu.addItem(saveItem)

        menu.addItem(ClosureMenuItem(String(localized: "Send and Copy for AI"), enabled: !blocked) {
            model.sendAndCopyForAI()
        })

        menu.addItem(ClosureMenuItem(
            String(localized: "Send and Compare with Previous"),
            enabled: !blocked && model.hasComparableResponse
        ) {
            model.sendAndCompareWithPrevious()
        })

        menu.addItem(.separator())

        let curlItem = ClosureMenuItem(String(localized: "Copy as cURL"), enabled: true) {
            if model.copyAsCurl() {
                model.reloadToasts.push(String(localized: "Copied cURL"), symbol: "terminal", tone: .ok, key: "copy-curl")
            }
        }
        curlItem.keyEquivalent = "c"
        curlItem.keyEquivalentModifierMask = [.command, .option, .shift]
        menu.addItem(curlItem)
        return menu
    }

    // MARK: Body

    private func bodyEditor(_ draft: RequestDraft) -> some View {
        BodyEditor(model: model, draft: draft)
    }

    @ViewBuilder
    private var authTab: some View {
        if let store = model.authStore {
            AuthEditor(model: model, store: store, operationID: model.selectedRequestID)
        } else {
            authSummary
        }
    }

    private var authSummary: some View {
        HStack(spacing: Space.s) {
            Image(systemName: model.authNote == nil ? "lock.open" : "lock.trianglebadge.exclamationmark")
                .foregroundStyle(model.authNote == nil ? Palette.muted.color : Palette.warn.color)
                .accessibilityHidden(true)
            Text(model.authNote ?? String(localized: "This operation declares no auth"))
                .font(Typo.callout)
            Spacer()
        }
        .padding(Space.m)
        .speclyCard()
    }
}

/// Non-blocking chip beside the Auth tab: the operation declares auth and nothing is set up for
/// it. The full note is the tooltip; sends still go out. Set up fills the Auth tab from the spec's
/// `securitySchemes`.
struct AuthNote: View {
    let text: String
    var setUp: (() -> Void)?

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "lock.trianglebadge.exclamationmark")
                .accessibilityHidden(true)
            Text("No auth")
                .lineLimit(1)
                .fixedSize()
            if let setUp {
                Text(verbatim: "·").foregroundStyle(Palette.warn.color.opacity(0.6)).accessibilityHidden(true)
                Button("Set up", action: setUp)
                    .buttonStyle(.plain)
                    .font(Typo.caption.weight(.semibold))
                    .fixedSize()
                    .help("Fill in auth from the spec's securitySchemes and open the Auth tab")
            }
        }
        .font(Typo.caption.weight(.medium))
        .foregroundStyle(Palette.warn.color)
        .padding(.horizontal, Space.s)
        .frame(height: 22)
        .background(Palette.warnSoft.color, in: RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
        .help(text + ". " + String(localized: "The request is still sent, without auth."))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(text + ". " + String(localized: "The request is still sent."))
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

/// The URL as segments: the server as a chip (full base URL on hover), literal path text, and
/// each path parameter as a chip showing its value (or its name, outlined, while empty) with
/// the resolved value on hover. Enabled query values follow, muted.
struct URLChips: View {
    let baseURL: String
    let draft: RequestDraft
    /// Resolves `{{variables}}` in the path and query: unresolved ones are red chips with a tooltip.
    var lookup: (String) -> VariableInfo = { _ in .runtime("") }
    @SwiftUI.Environment(Theme.self) private var theme

    var body: some View {
        // The server is never in the URL bar (the toolbar's server picker shows it, and the full URL is
        // in the tooltip), so every request looks the same. Space is given up in this order: the query
        // turns into a "?N" badge, then the path truncates from its start so its distinctive end stays.
        ViewThatFits(in: .horizontal) {
            line(query: .full)
            line(query: .badge)
            compactPath
        }
        .font(Typo.code)
        .help(draft.resolved(baseURL: baseURL).url)
    }

    private enum QueryStyle { case full, badge }

    private func line(query style: QueryStyle) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                switch segment {
                case let .text(text):
                    templated(text, color: Palette.ink.color)
                case let .param(name, value):
                    if value.isEmpty {
                        chip(text: "{\(name)}", help: String(localized: "\(name): empty, required"), filled: false, tone: Palette.bad.color)
                    } else {
                        chip(text: value, help: "\(name) = \(value)", filled: true, tone: theme.accent.base.color)
                    }
                }
            }
            if !query.isEmpty {
                switch style {
                case .full:
                    templated(query, color: Palette.muted.color)
                case .badge:
                    Text(verbatim: "?\(queryCount)")
                        .font(Typo.digits(11, weight: .semibold))
                        .foregroundStyle(Palette.muted.color)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Palette.muted.color.opacity(0.12), in: RoundedRectangle(cornerRadius: Radius.xs, style: .continuous))
                        .padding(.leading, 2)
                        .help(query)
                        .accessibilityLabel(String(localized: "\(queryCount) query parameters"))
                }
            }
        }
        .fixedSize()
    }

    /// Enabled query parameters, for the "?N" badge.
    private var queryCount: Int { draft.params.filter { $0.location == .query && $0.enabled && !$0.name.isEmpty }.count }

    /// The path alone as one line of text, truncated from its start: the last resort.
    private var compactPath: some View {
        segments.reduce(Text(verbatim: "")) { text, segment in
            switch segment {
            case let .text(value): text + Text(verbatim: value).foregroundStyle(Palette.ink.color)
            case let .param(name, value):
                text + (value.isEmpty ? Text(verbatim: "{\(name)}").foregroundStyle(Palette.bad.color)
                                      : Text(verbatim: value).foregroundStyle(theme.accent.base.color))
            }
        }
        .lineLimit(1)
        .truncationMode(.head)
    }

    private enum Segment { case text(String), param(String, String) }

    private var segments: [Segment] {
        if let overrideBase = draft.urlOverride, !overrideBase.isEmpty {
            return [.text(overrideBase)]
        }
        var out: [Segment] = []
        var rest = Substring(draft.pathTemplate)
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            if open > rest.startIndex { out.append(.text(String(rest[..<open]))) }
            let name = String(rest[rest.index(after: open)..<close])
            out.append(.param(name, draft.params.first { $0.location == .path && $0.name == name }?.value ?? ""))
            rest = rest[rest.index(after: close)...]
        }
        if !rest.isEmpty { out.append(.text(String(rest))) }
        return out
    }

    private var query: String {
        // The wire spelling, preserving raw percent-encoding for presigned URLs.
        let items = draft.params.filter { $0.location == .query && $0.enabled && !$0.name.isEmpty }
            .map { QueryItem(name: $0.name, value: $0.value, enabled: true, rawName: $0.rawName, rawValue: $0.rawValue) }
        return URLQuery.join(URLParts(base: "", items: items, fragment: nil))
    }

    /// Text with each `{{variable}}` as a chip: red (`Palette.bad` on `Palette.badSoft`) when it does not resolve.
    @ViewBuilder
    private func templated(_ text: String, color: Color) -> some View {
        let pieces = Self.split(text)
        if pieces.count == 1, case let .plain(only) = pieces[0] {
            Text(verbatim: only).foregroundStyle(color).lineLimit(1)
        } else {
            HStack(spacing: 0) {
                ForEach(Array(pieces.enumerated()), id: \.offset) { _, piece in
                    switch piece {
                    case let .plain(value):
                        Text(verbatim: value).foregroundStyle(color).lineLimit(1)
                    case let .variable(name):
                        let info = lookup(name)
                        if case .undefined = info {
                            Text(verbatim: "{{\(name)}}").lineLimit(1)
                                .foregroundStyle(Palette.bad.color)
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(Palette.badSoft.color, in: RoundedRectangle(cornerRadius: Radius.xs, style: .continuous))
                                .padding(.horizontal, -2)
                                .help(info.tooltip)
                                .accessibilityLabel(String(localized: "\(name), not defined"))
                        } else {
                            chip(text: "{{\(name)}}", help: info.tooltip, filled: true, tone: theme.accent.base.color)
                        }
                    }
                }
            }
        }
    }

    private enum Piece { case plain(String), variable(String) }

    private static func split(_ text: String) -> [Piece] {
        var out: [Piece] = []
        var rest = Substring(text)
        while let open = rest.range(of: "{{"), let close = rest[open.upperBound...].range(of: "}}") {
            if open.lowerBound > rest.startIndex { out.append(.plain(String(rest[..<open.lowerBound]))) }
            out.append(.variable(String(rest[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespaces)))
            rest = rest[close.upperBound...]
        }
        if !rest.isEmpty || out.isEmpty { out.append(.plain(String(rest))) }
        return out
    }

    private func chip(text: String, help: String, filled: Bool, tone: Color) -> some View {
        Text(verbatim: text)
            .lineLimit(1)
            .truncationMode(.middle)
            .foregroundStyle(tone)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(filled ? tone.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: Radius.xs, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.xs, style: .continuous)
                .strokeBorder(tone.opacity(filled ? 0 : 0.5), lineWidth: 1))
            // Flush with the path text around it: the chip's inner padding does not push the line apart.
            .padding(.horizontal, -2)
            .help(help)
    }
}

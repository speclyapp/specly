import AppKit
import SwiftUI

/// Request editor: URL bar with Send, tabs, and the params/headers built from the spec.
struct RequestPane: View {
    @Bindable var model: AppModel
    @Environment(Theme.self) private var theme
    @State private var sendButtonState: TactileActionState = .idle
    @State private var sendResetTask: Task<Void, Never>?
    @State private var wasSending = false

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
        case let .failed(code, _, _):
            guard wasSending else { return }
            wasSending = false
            sendResetTask?.cancel()
            sendButtonState = code == "cancelled" ? .idle : .error(String(localized: "Failed"))
            if code != "cancelled" {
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
        VStack(alignment: .leading, spacing: 0) {
            urlBar
                .padding(Space.m)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    SpeclySegmented(selection: $model.requestTab, items: [
                        .init(value: .params, title: String(localized: "Params"), count: 2),
                        .init(value: .headers, title: String(localized: "Headers"), count: 2),
                        .init(value: .auth, title: String(localized: "Auth")),
                        .init(value: .body, title: String(localized: "Body")),
                        .init(
                            value: .schema,
                            title: String(localized: "Schema"),
                            count: model.hasCustomSchemaForSelectedRequest ? 1 : nil,
                            tone: model.hasCustomSchemaForSelectedRequest ? .ok : .neutral
                        ),
                        .init(value: .tests, title: String(localized: "Tests")),
                    ])
                    .fixedSize()
                }
                .padding(.horizontal, Space.m)
                .padding(.bottom, Space.m)
            }
            Divider().overlay(Palette.line.color)
            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) {
                    switch model.requestTab {
                    case .headers:
                        ParamTable(title: String(localized: "Headers"), rows: MockData.headers)
                    case .auth:
                        authSummary
                    case .schema:
                        RequestSchemaEditorView(model: model, onToast: { message, tone in
                            model.reloadToasts.push(message, symbol: "doc.text.magnifyingglass", tone: tone, key: "schema")
                        })
                    default:
                        ParamTable(title: String(localized: "Path and query"), rows: MockData.params)
                        ParamTable(title: String(localized: "Headers"), rows: MockData.headers)
                    }
                    origin
                }
                .padding(Space.m)
            }
            Spacer(minLength: 0)
        }
        .background(Palette.pane.color)
        .onChange(of: responsePhaseKey) { _, _ in
            syncSendButtonState()
        }
        .onDisappear {
            sendResetTask?.cancel()
        }
    }

    private var urlBar: some View {
        let method = model.selectedRequest?.method ?? .GET
        let envKind = EnvironmentKind(name: model.environment.name, isProduction: model.environment.isProduction)
        let guarded = ProductionGuard.requiresHold(environment: envKind, method: method)
        let isSending: Bool = {
            if case .sending = model.response { return true }
            return false
        }()

        return HStack(spacing: Space.s) {
            HStack(spacing: Space.s) {
                MethodBadge(method: method, width: nil)
                    .padding(.leading, Space.s)
                urlText
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(height: 32)
            .background(Palette.codeBackground.color, in: RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.s, style: .continuous).strokeBorder(Palette.line.color))
            .layoutPriority(1)

            if guarded && !isSending && sendButtonState == .idle {
                HoldToConfirmButton(
                    title: String(localized: "Hold to send"),
                    systemImage: "exclamationmark.shield.fill",
                    size: .regular,
                    confirmDialogTitle: String(localized: "Send \(method.rawValue) to Production?"),
                    confirmDialogMessage: String(localized: "You are targeting the Production environment. Confirm to send this write request."),
                    confirmActionTitle: String(localized: "Send \(method.rawValue)"),
                    helpText: String(localized: "Hold to send \(method.rawValue) to Production (⌘↩ asks for confirmation)"),
                    shortcut: KeyboardShortcut(.return, modifiers: .command),
                    action: { model.send() }
                )
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)
            } else {
                TactileActionButton(
                    title: String(localized: "Send"),
                    systemImage: "paperplane.fill",
                    state: isSending ? .loading(String(localized: "Sending…")) : sendButtonState,
                    size: .regular,
                    helpText: String(localized: "Send request (⌘↩)"),
                    makeMenu: { sendActionsMenu() },
                    menuHelpText: String(localized: "More send options"),
                    action: { model.send() }
                )
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
    }

    private func sendActionsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let sendItem = ClosureMenuItem(String(localized: "Send"), enabled: true) {
            model.send()
        }
        sendItem.keyEquivalent = "\r"
        sendItem.keyEquivalentModifierMask = .command
        menu.addItem(sendItem)

        let saveItem = ClosureMenuItem(String(localized: "Send and Save Response…"), enabled: true) {
            model.sendAndSaveResponse()
        }
        saveItem.keyEquivalent = "\r"
        saveItem.keyEquivalentModifierMask = [.command, .option]
        menu.addItem(saveItem)

        menu.addItem(ClosureMenuItem(String(localized: "Send and Copy for AI"), enabled: true) {
            model.sendAndCopyForAI()
        })

        menu.addItem(ClosureMenuItem(
            String(localized: "Send and Compare with Previous"),
            enabled: model.hasComparableResponse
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

    private var urlText: some View {
        let variable = theme.accent.base.color
        let path = model.selectedRequest?.path ?? "/users/{id}"
        let parts = path.replacingOccurrences(of: "{id}", with: "\u{1}").split(separator: "\u{1}", omittingEmptySubsequences: false)
        var text = Text("{{baseUrl}}").foregroundColor(variable)
        for (index, part) in parts.enumerated() {
            text = text + Text(String(part)).foregroundColor(Palette.ink.color)
            if index < parts.count - 1 {
                text = text + Text("{{userId}}").foregroundColor(variable)
            }
        }
        return text.font(Typo.code)
    }

    private var authSummary: some View {
        HStack(spacing: Space.s) {
            Image(systemName: "key.fill").foregroundStyle(theme.accent.base.color).accessibilityHidden(true)
            Text("Bearer").font(Typo.body.weight(.semibold))
            Image(systemName: "person.crop.circle").foregroundStyle(Palette.muted.color).accessibilityHidden(true)
            Text("member").font(Typo.body)
            Spacer()
            Image(systemName: "lock.fill").foregroundStyle(Palette.ok.color)
                .help("Token is stored in the Keychain")
                .accessibilityLabel("Token in Keychain")
            Image(systemName: "doc.text").foregroundStyle(Palette.faint.color)
                .help("From spec: securitySchemes.bearerAuth, token from POST /auth/login")
                .accessibilityLabel("From spec: bearerAuth")
        }
        .padding(Space.m)
        .speclyCard()
    }

    /// Where the request came from: one compact line, details in the tooltip.
    private var origin: some View {
        HStack(spacing: 6) {
            Image(systemName: "doc.text")
                .foregroundStyle(theme.accent.base.color)
                .accessibilityHidden(true)
            Text("getUser").font(Typo.codeSmall)
            Text("·").foregroundStyle(Palette.faint.color)
            Image(systemName: "folder").foregroundStyle(Palette.faint.color).accessibilityHidden(true)
            Text("users/get-user.yaml").font(Typo.codeSmall).foregroundStyle(Palette.muted.color)
            Spacer(minLength: 0)
        }
        .font(Typo.callout)
        .help("Built from spec: operation getUser, tag Users, 200 → User, 404 → Error")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Built from spec: getUser, file users/get-user.yaml")
    }
}

/// A key/value table with an enable checkbox. Spec origin and Keychain storage are small
/// icons with tooltips, not sub-lines.
/// Collection mode: the same key/value table as live mode, read-only until collections are
/// editable (no add, remove, rename or bulk edit).
struct ParamTable: View {
    let title: String
    let rows: [MockData.ParamRow]

    var body: some View {
        KVTable(title: title,
                rows: .constant(rows.map { row in
                    KVRow(enabled: row.enabled, name: row.name, value: row.isSecret ? "••••••••" : row.value,
                          fromSpec: row.fromSpec, description: row.hint)
                }),
                options: KVTableOptions(noun: String(localized: "parameter"), editable: false))
    }
}

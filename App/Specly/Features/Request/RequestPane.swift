import SwiftUI

/// Request editor: URL bar with Send, tabs, and the params/headers built from the spec.
struct RequestPane: View {
    @Bindable var model: AppModel
    @Environment(Theme.self) private var theme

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

            if guarded && !isSending {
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
            } else {
                TactileActionButton(
                    title: String(localized: "Send"),
                    systemImage: "paperplane.fill",
                    state: isSending ? .loading(String(localized: "Sending…")) : .idle,
                    size: .regular,
                    helpText: String(localized: "Send request (⌘↩)"),
                    action: { model.send() }
                )
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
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

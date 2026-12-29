import SpeclyCore
import SwiftUI

/// Opens the Variables panel; `name` adds that variable ("Set {{name}}…" on a red chip).
struct VariablesPanelRequest: Equatable, Identifiable {
    var name: String?
    let id = UUID()
}

/// The variables `{{name}}` can resolve to for the selected request, one level at a time: the request, its
/// category (tag), the account, the server, the whole API, and the values captured this session. The levels
/// are listed in precedence order (the core's): the first level that defines a name wins. Each row says what
/// overrides it and what it overrides. Secrets (account and server only) are kept in the Keychain and shown
/// as dots. Changes apply on Done.
struct VariablesPanel: View {
    @Bindable var model: AppModel
    var addName: String?
    var onClose: () -> Void = {}

    struct Row: Identifiable, Equatable {
        let id = UUID()
        var name: String
        var value: String
        var secret: Bool
        /// The name and value it was loaded with; nil for a new row.
        var original: (name: String, value: String, secret: Bool)?

        static func == (lhs: Row, rhs: Row) -> Bool {
            lhs.id == rhs.id && lhs.name == rhs.name && lhs.value == rhs.value && lhs.secret == rhs.secret
        }

        var changed: Bool {
            guard let original else { return true }
            return original.name != name || original.value != value || original.secret != secret
        }
    }

    /// A picker entry: a level, or this session's captures.
    enum Tab: Hashable {
        case run
        case level(VariableLevel)
        /// The Account level while the server has no account (`as: default`).
        case noAccount
    }

    @State private var rows: [VariableLevel: [Row]] = [:]
    @State private var removed: [(VariableLevel, String)] = []
    @State private var removedRun: Set<String> = []
    @State private var tab: Tab = .level(.server)
    @State private var loaded = false
    @State private var newAccount = ""

    /// The selected request's levels, highest precedence first.
    private var levels: [VariableLevel] {
        AuthSettingsStore.levels(operation: model.selectedRequestID, tag: model.currentTag, identity: model.activeIdentity)
    }

    private var runNames: [String] { model.runVariableNames.filter { !removedRun.contains($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text("Variables").font(Typo.title)
                Text("Used as {{name}} in the URL, headers, body and auth of \(requestTitle). Levels are in order: the first one that sets a name wins.")
                    .font(Typo.callout).foregroundStyle(Palette.muted.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SpeclySegmented(selection: $tab, items: tabItems)
            ScrollView {
                switch tab {
                case .run: captured
                case let .level(level): section(level)
                case .noAccount: noAccount
                }
            }
            .frame(minHeight: 160, maxHeight: 380)
            if let problem {
                Text(verbatim: problem).font(Typo.callout).foregroundStyle(Palette.bad.color)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onClose).buttonStyle(.speclySecondary).keyboardShortcut(.cancelAction)
                Button("Done", action: save).buttonStyle(.speclyPrimary).keyboardShortcut(.defaultAction)
                    .disabled(problem != nil)
            }
        }
        .padding(Space.xl)
        .frame(width: 680)
        .sheetBackground()
        .onAppear(perform: load)
    }

    private var requestTitle: String {
        model.selectedRequest.map { "\($0.method.rawValue.uppercased()) \($0.path)" } ?? String(localized: "this request")
    }

    private var tabItems: [SpeclySegmented<Tab>.Item] {
        var items: [SpeclySegmented<Tab>.Item] = []
        if !runNames.isEmpty { items.append(.init(value: .run, title: String(localized: "This session"), count: runNames.count)) }
        for level in levels {
            // Account is always there, between Category and Server, even before the server has one.
            if level == .server, model.activeIdentity == nil {
                items.append(.init(value: .noAccount, title: String(localized: "Account"), count: 0,
                                   accessibilityLabel: String(localized: "Account: default, none added")))
            }
            items.append(.init(value: .level(level), title: Self.shortTitle(level), count: (rows[level] ?? []).filter { !$0.name.isEmpty }.count,
                               accessibilityLabel: level.title))
        }
        return items
    }

    /// The picker's label: the kind of level; the section header names it (`pets`, `admin`).
    static func shortTitle(_ level: VariableLevel) -> String {
        switch level {
        case .request: String(localized: "Request")
        case .category: String(localized: "Tag")
        case .identity: String(localized: "Account")
        case .server: String(localized: "Environment")
        case .api: String(localized: "Collection")
        }
    }

    private func detail(_ level: VariableLevel) -> String {
        switch level {
        case .request: requestTitle
        case let .category(tag): String(localized: "\(tag): every request with this tag")
        case let .identity(name): String(localized: "\(name) in this environment")
        case .server: String(localized: "server \(model.baseURL)")
        case .api: String(localized: "Whole API: every request, in every environment")
        }
    }

    // MARK: One level

    private func section(_ level: VariableLevel) -> some View {
        let list = rows[level] ?? []
        return VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                SectionLabel(text: Self.shortTitle(level))
                // The request, tag, account or server as written (the label is upper-cased).
                Text(verbatim: detail(level)).font(Typo.caption).foregroundStyle(Palette.muted.color)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Button {
                    rows[level, default: []].append(Row(name: "", value: "", secret: false))
                } label: { Label("Add Variable", systemImage: "plus") }
                    .buttonStyle(.specly(.ghost, size: .small))
                    .accessibilityLabel(String(localized: "Add variable to \(level.title)"))
            }
            VStack(spacing: 0) {
                if list.isEmpty {
                    Text("Nothing set on this level.")
                        .font(Typo.callout).foregroundStyle(Palette.muted.color)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Space.m)
                }
                ForEach(list) { row in
                    VariableRow(row: binding(level, row.id), allowsSecret: level.allowsSecrets, note: note(for: row.name, at: level)) {
                        if let original = row.original { removed.append((level, original.name)) }
                        rows[level]?.removeAll { $0.id == row.id }
                    }
                    if row.id != list.last?.id { Divider().overlay(Palette.line.color) }
                }
            }
            .speclyCard()
            if !level.allowsSecrets {
                Text("Plain values only: keep secrets on the account or the environment (the Keychain).")
                    .font(Typo.caption).foregroundStyle(Palette.faint.color)
            }
        }
    }

    private func binding(_ level: VariableLevel, _ id: UUID) -> Binding<Row> {
        Binding(get: { rows[level]?.first { $0.id == id } ?? Row(name: "", value: "", secret: false) },
                set: { row in
                    guard let index = rows[level]?.firstIndex(where: { $0.id == id }) else { return }
                    rows[level]?[index] = row
                })
    }

    /// "Used here; overrides Server" or "Overridden by Request", from the edits in this panel.
    private func note(for name: String, at level: VariableLevel) -> VariableRow.Note {
        guard !name.isEmpty, let index = levels.firstIndex(of: level) else { return .none }
        func defines(_ other: VariableLevel) -> Bool { (rows[other] ?? []).contains { $0.name == name } }
        let higher = (runNames.contains(name) ? [String(localized: "This session")] : [])
            + levels[..<index].filter(defines).map(\.title)
        let lower = levels[(index + 1)...].filter(defines).map(\.title)
        if let winner = higher.first { return .overridden(by: winner) }
        return .used(overriding: lower)
    }

    // MARK: No account yet

    /// `as: default`: requests use the server's own credentials. Adding an account here is the same as
    /// Add account on the URL bar's `as:` menu; requests then run as it.
    private var noAccount: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                SectionLabel(text: String(localized: "Account"))
                Text("default: no account in this environment").font(Typo.caption).foregroundStyle(Palette.muted.color)
                Spacer()
            }
            VStack(alignment: .leading, spacing: Space.s) {
                Text("Requests run as default, with the environment's own variables and credentials. Add an account to keep variables and credentials per account (admin, member); requests then run as it, and the as: menu on the URL bar switches between accounts.")
                    .font(Typo.callout).foregroundStyle(Palette.muted.color)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Space.s) {
                    CommitFieldBox(text: $newAccount, placeholder: String(localized: "account name, e.g. admin"),
                                   accessibilityLabel: String(localized: "New account name"))
                        .frame(width: 220)
                    Button("Add Account", action: addAccount)
                        .buttonStyle(.specly(.secondary, size: .small))
                        .disabled(newAccount.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .speclyCard()
        }
    }

    private func addAccount() {
        guard let store = model.authStore else { return }
        let name = store.addIdentity(newAccount, in: model.baseURL)
        newAccount = ""
        rows[.identity(name)] = []
        tab = .level(.identity(name))
        model.authChanged()
    }

    // MARK: This session

    private var captured: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            SectionLabel(text: String(localized: "Captured this session"))
            VStack(spacing: 0) {
                ForEach(runNames, id: \.self) { name in
                    let value = model.runVariables[name]
                    HStack(spacing: Space.s) {
                        Text(verbatim: name).font(Typo.codeSmall).frame(width: 150, alignment: .leading).lineLimit(1)
                        Text(verbatim: value?.secret == true ? CaptureRun.mask : value?.value ?? "")
                            .font(Typo.codeSmall).foregroundStyle(Palette.muted.color)
                            .lineLimit(1).truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(value?.secret == true ? String(localized: "Secret, kept in memory until Specly quits") : value?.value ?? "")
                        let below = levels.filter { (rows[$0] ?? []).contains { $0.name == name } }.map(\.title)
                        if !below.isEmpty {
                            Text(verbatim: String(localized: "overrides \(ListFormatter.localizedString(byJoining: below))"))
                                .font(Typo.caption).foregroundStyle(Palette.faint.color).lineLimit(1)
                        }
                        Button { removedRun.insert(name) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).foregroundStyle(Palette.faint.color)
                            .help("Forget this value")
                            .accessibilityLabel(String(localized: "Forget \(name)"))
                    }
                    .padding(.horizontal, Space.m).frame(height: 32)
                    if name != runNames.last { Divider().overlay(Palette.line.color) }
                }
            }
            .speclyCard()
            Text("Values the request's captures kept: in memory until Specly quits, never written to disk. They win over every level.")
                .font(Typo.caption).foregroundStyle(Palette.faint.color)
        }
    }

    // MARK: Load and save

    private func load() {
        guard !loaded, let store = model.authStore else { return }
        loaded = true
        for level in levels {
            rows[level] = store.variables(level, environment: model.baseURL).map { variable in
                let value = store.value(of: variable, level: level, environment: model.baseURL)
                return Row(name: variable.name, value: value, secret: variable.secret, original: (variable.name, value, variable.secret))
            }
        }
        if let addName {
            // "Set {{name}}…": on the server, unless a level already has it.
            if let level = levels.first(where: { (rows[$0] ?? []).contains { $0.name == addName } }) {
                tab = .level(level)
            } else {
                rows[.server, default: []].append(Row(name: addName, value: "", secret: CredentialField.looksSecret(addName)))
                tab = .level(.server)
            }
        } else {
            // The most specific level that has something, else the server.
            tab = levels.first { !(rows[$0] ?? []).isEmpty }.map { .level($0) } ?? .level(.server)
        }
    }

    /// Why Done is off: an empty, repeated, reserved or malformed name.
    private var problem: String? {
        for level in levels {
            let named = (rows[level] ?? []).filter { !$0.name.isEmpty || !$0.value.isEmpty }
            if named.contains(where: { $0.name.trimmingCharacters(in: .whitespaces).isEmpty }) {
                return String(localized: "Every variable needs a name (\(level.title)).")
            }
            // On disk `baseUrl` belongs to the environment file, and names a file already has never block Done.
            let allowsBaseURL = model.isDiskCollection && level == .server
            for row in named {
                switch VariableNameRules.problem(name: row.name, original: row.original?.name, allowsBaseURL: allowsBaseURL) {
                case nil: break
                case .malformed?:
                    return String(localized: "“\(row.name)” is not a variable name: use letters, digits, _ . and -.")
                case .builtIn? where row.name == "baseUrl" && model.isDiskCollection:
                    return String(localized: "Set {{baseUrl}} on the Environment tab, not on \(level.title).")
                case .builtIn?:
                    return String(localized: "{{\(row.name)}} is filled in by Specly and cannot be set here.")
                }
            }
            let names = named.map(\.name)
            if let repeated = names.first(where: { name in names.filter { $0 == name }.count > 1 }) {
                return String(localized: "“\(repeated)” is listed twice on \(level.title).")
            }
        }
        return nil
    }

    static func isValidName(_ name: String) -> Bool { VariableNameRules.isWellFormed(name) }

    private func save() {
        guard problem == nil, let store = model.authStore else { return }
        let environment = model.baseURL
        for (level, name) in removed { store.removeVariable(name, level: level, environment: environment) }
        for level in levels {
            for row in rows[level] ?? [] where !row.name.isEmpty && row.changed {
                store.putVariable(row.name, value: row.value, secret: row.secret, level: level, environment: environment,
                                  replacing: row.original?.name)
            }
        }
        for name in removedRun { model.runVariables.remove(name) }
        model.authChanged()
        onClose()
    }
}

/// One variable: name, value (dots when secret), the secret lock (account and server), remove; and what
/// overrides it or what it overrides.
private struct VariableRow: View {
    enum Note: Equatable {
        case none
        case used(overriding: [String])
        case overridden(by: String)
    }

    @Binding var row: VariablesPanel.Row
    let allowsSecret: Bool
    let note: Note
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Space.s) {
                CommitFieldBox(text: $row.name, placeholder: String(localized: "name"), accessibilityLabel: String(localized: "Variable name"))
                    .frame(width: 150)
                CommitFieldBox(text: $row.value, placeholder: String(localized: "value"), secure: row.secret,
                               accessibilityLabel: row.name.isEmpty ? String(localized: "Variable value") : String(localized: "Value of \(row.name)"))
                    .id(row.secret)  // a secure field is another AppKit class
                if allowsSecret {
                    Toggle(isOn: $row.secret) { Image(systemName: row.secret ? "lock.fill" : "lock.open") }
                        .toggleStyle(.button)
                        .buttonStyle(.borderless)
                        .foregroundStyle(row.secret ? Theme.shared.accent.base.color : Palette.faint.color)
                        .help(row.secret ? String(localized: "Secret: kept in the Keychain, shown as dots") : String(localized: "Make secret: keep it in the Keychain"))
                        .accessibilityLabel(String(localized: "Secret"))
                }
                Button(action: remove) { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Palette.faint.color)
                    .help("Remove this variable")
                    .accessibilityLabel(row.name.isEmpty ? String(localized: "Remove variable") : String(localized: "Remove \(row.name)"))
            }
            noteText.padding(.leading, Space.xs)
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
    }

    @ViewBuilder
    private var noteText: some View {
        switch note {
        case .none:
            EmptyView()
        case let .used(overriding):
            if !overriding.isEmpty {
                Text(verbatim: String(localized: "Used here; overrides \(ListFormatter.localizedString(byJoining: overriding))"))
                    .font(Typo.caption).foregroundStyle(Palette.muted.color)
            }
        case let .overridden(by):
            Label { Text(verbatim: String(localized: "Overridden by \(by): this value is not used here")) }
                icon: { Image(systemName: "arrow.up.circle") }
                .font(Typo.caption).foregroundStyle(Palette.warn.color)
        }
    }
}

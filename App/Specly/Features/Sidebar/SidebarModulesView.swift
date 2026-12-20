import AppKit
import SpeclyCore
import SwiftUI

/// Vertical icon + label rail on the leading edge of the sidebar for switching between
/// Collections, Environments, and History.
struct SidebarModuleRail: View {
    @Bindable var model: AppModel
    @SwiftUI.Environment(Theme.self) private var theme
    @Namespace private var railIndicator

    var body: some View {
        VStack(spacing: Space.xs) {
            ForEach(Array(AppModel.SidebarModule.allCases.enumerated()), id: \.element) { index, module in
                RailItemButton(
                    module: module,
                    shortcutIndex: index + 1,
                    selected: model.sidebarModule == module,
                    accent: theme.accent.base.color,
                    namespace: railIndicator
                ) {
                    SpeclyHaptics.alignment()
                    withMotion(Motion.glide) {
                        model.sidebarModule = module
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, Space.s)
        .padding(.horizontal, Space.xs)
        .frame(width: 58)
        .frame(maxHeight: .infinity)
        .background(Palette.chrome.color)
        .sensoryFeedback(.selection, trigger: model.sidebarModule)
    }
}

private struct RailItemButton: View {
    let module: AppModel.SidebarModule
    let shortcutIndex: Int
    let selected: Bool
    let accent: Color
    let namespace: Namespace.ID
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: selected ? module.activeSymbol : module.symbol)
                    .font(.system(size: 14, weight: selected ? .semibold : .regular))
                Text(verbatim: module.shortTitle)
                    .font(.system(size: 10, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? accent : (hovering ? Palette.ink.color : Palette.muted.color))
            .frame(width: 50, height: 44)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                        .fill(Palette.sidebarSelectionFocused.color)
                        .overlay(alignment: .leading) {
                            Capsule()
                                .fill(accent)
                                .frame(width: 2)
                                .padding(.vertical, 10)
                                .padding(.leading, 2)
                        }
                        .matchedGeometryEffect(id: "rail-active", in: namespace)
                } else if hovering {
                    RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                        .fill(Palette.selection.color.opacity(0.6))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(String(localized: "\(module.title) (⌘\(shortcutIndex))"))
        .accessibilityLabel(module.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Environments Module

/// Dedicated sidebar module for switching environments/servers and inspecting active environment variables.
struct EnvironmentsSidebarView: View {
    @Bindable var model: AppModel
    @SwiftUI.Environment(Theme.self) private var theme
    @State private var copiedVarName: String?

    private struct EnvRowItem: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let kind: EnvironmentKind
        let isActive: Bool
        let isProduction: Bool
    }

    private struct VarRowItem: Identifiable {
        let id: String
        let name: String
        let value: String
        let secret: Bool
    }

    private var environmentRows: [EnvRowItem] {
        if !model.isLive {
            return MockData.environments.map { env in
                let kind = EnvironmentKind(name: env.name, isProduction: env.isProduction)
                let host = env.isProduction ? "api.acme.example" : (env.name == "staging" ? "staging.acme.internal" : MockData.serverURL)
                return EnvRowItem(
                    id: env.name,
                    title: env.name,
                    subtitle: host,
                    kind: kind,
                    isActive: model.environment == env,
                    isProduction: env.isProduction
                )
            }
        }
        if let diskStore = model.diskStore {
            return diskStore.collection.environments.map { env in
                let isProd = env.name.lowercased().contains("prod")
                let kind = EnvironmentKind(name: env.name, isProduction: isProd)
                let baseValue = env.variables.first { $0.name == "baseUrl" }?.value
                let subtitle = baseValue ?? String(localized: "\(env.variables.count) variables")
                return EnvRowItem(
                    id: env.name,
                    title: env.name,
                    subtitle: subtitle,
                    kind: kind,
                    isActive: model.baseURL == env.name,
                    isProduction: isProd
                )
            }
        }
        let urls = model.live?.baseURLs ?? []
        return urls.map { url in
            let title = url.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "http · ")
            let kind = EnvironmentKind(baseURL: url)
            return EnvRowItem(
                id: url,
                title: title,
                subtitle: url,
                kind: kind,
                isActive: model.baseURL == url,
                isProduction: kind == .production
            )
        }
    }

    private var activeVariables: [VarRowItem] {
        if !model.isLive {
            return [
                VarRowItem(id: "baseUrl", name: "baseUrl", value: model.environment.isProduction ? "https://api.acme.example" : "http://\(MockData.serverURL)", secret: false),
                VarRowItem(id: "userId", name: "userId", value: "usr_8412", secret: false),
                VarRowItem(id: "apiToken", name: "apiToken", value: "••••••", secret: true),
            ]
        }
        guard let store = model.authStore else { return [] }
        let serverVars = store.variables(.server, environment: model.baseURL)
        return serverVars.map { item in
            let rawValue = item.secret ? "••••••" : store.value(of: item, level: .server, environment: model.baseURL)
            return VarRowItem(id: item.name, name: item.name, value: rawValue, secret: item.secret)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Palette.line.color)

            if environmentRows.isEmpty {
                emptyState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.m) {
                        VStack(spacing: 2) {
                            ForEach(environmentRows) { row in
                                environmentRow(row)
                            }
                        }

                        Divider()
                            .overlay(Palette.line.color)
                            .padding(.horizontal, Space.m)

                        variablesSection
                            .padding(.horizontal, Space.m)
                    }
                    .padding(.vertical, Space.s)
                }
            }

            Divider().overlay(Palette.line.color)
            footerBar
        }
    }

    private var header: some View {
        HStack(spacing: Space.s) {
            Text("Environments")
                .font(Typo.heading)
                .foregroundStyle(Palette.ink.color)
            Text(verbatim: "\(environmentRows.count)")
                .font(Typo.digits(11))
                .foregroundStyle(Palette.faint.color)
            Spacer(minLength: 0)
            if model.isDiskCollection {
                Button {
                    NSApp.sendAction(#selector(MainWindowController.switchEnvironment(_:)), to: nil, from: nil)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Palette.muted.color)
                }
                .buttonStyle(.borderless)
                .help("Add or switch environment (⌘E)")
                .accessibilityLabel("Add environment")
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.top, Space.s)
        .padding(.bottom, Space.s)
    }

    private func environmentRow(_ row: EnvRowItem) -> some View {
        Button {
            selectEnvironment(row.id)
        } label: {
            HStack(spacing: Space.s) {
                Circle()
                    .fill(dotColor(for: row.kind))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: Space.xs) {
                        Text(verbatim: row.title)
                            .font(Typo.callout.weight(row.isActive ? .semibold : .medium))
                            .foregroundStyle(Palette.ink.color)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if row.isProduction {
                            TagBadge(text: String(localized: "PROD"), tone: .bad)
                        }
                    }
                    Text(verbatim: row.subtitle)
                        .font(Typo.caption.monospaced())
                        .foregroundStyle(Palette.muted.color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: Space.xs)
                if row.isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.accent.base.color)
                }
            }
            .padding(.leading, Space.m + Space.s)
            .padding(.trailing, Space.m)
            .padding(.vertical, 6)
            .background(RowSelectionBackground(selected: row.isActive, focused: true))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(row.kind.title) · \(row.subtitle)")
    }

    private var variablesSection: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.xs) {
                SectionLabel(text: String(localized: "Variables"))
                Text(verbatim: "\(activeVariables.count)")
                    .font(Typo.digits(10.5))
                    .foregroundStyle(Palette.faint.color)
                Spacer(minLength: 0)
            }

            if activeVariables.isEmpty {
                Text("No variables defined for this environment.")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.muted.color)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(activeVariables.enumerated()), id: \.element.id) { index, variable in
                        HStack(spacing: Space.xs) {
                            Text(verbatim: variable.name)
                                .font(Typo.caption.monospaced().weight(.medium))
                                .foregroundStyle(Palette.jsonKey.color)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: Space.xs)
                            if variable.secret {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(Palette.faint.color)
                                    .accessibilityHidden(true)
                            }
                            Text(verbatim: variable.value.isEmpty ? "—" : variable.value)
                                .font(Typo.caption.monospaced())
                                .foregroundStyle(variable.secret ? Palette.faint.color : Palette.muted.color)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 110, alignment: .trailing)
                            if !variable.secret && !variable.value.isEmpty {
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(variable.value, forType: .string)
                                    copiedVarName = variable.name
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                        if copiedVarName == variable.name { copiedVarName = nil }
                                    }
                                } label: {
                                    Image(systemName: copiedVarName == variable.name ? "checkmark" : "doc.on.doc")
                                        .font(.system(size: 10))
                                        .foregroundStyle(copiedVarName == variable.name ? Palette.ok.color : Palette.faint.color)
                                }
                                .buttonStyle(.plain)
                                .help(String(localized: "Copy \(variable.name)"))
                                .accessibilityLabel(String(localized: "Copy \(variable.name)"))
                            }
                        }
                        .padding(.vertical, 5)
                        if index < activeVariables.count - 1 {
                            Divider().overlay(Palette.line.color.opacity(0.6))
                        }
                    }
                }
            }
        }
    }

    private var footerBar: some View {
        HStack(spacing: Space.s) {
            if model.isLive, model.authStore != nil {
                Button {
                    NSApp.sendAction(#selector(MainWindowController.showVariables(_:)), to: nil, from: nil)
                } label: {
                    Label("Manage Variables…", systemImage: "curlybraces")
                        .font(Typo.caption.weight(.medium))
                }
                .buttonStyle(.specly(.secondary, size: .small))
            } else {
                Text("Toolbar picker stays in sync")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.faint.color)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, 6)
    }

    private var emptyState: some View {
        VStack(spacing: Space.m) {
            Spacer()
            Image(systemName: "server.rack")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Palette.faint.color)
                .accessibilityHidden(true)
            Text("No environments yet")
                .font(Typo.callout)
                .foregroundStyle(Palette.muted.color)
            Button("Open server…") {
                NSApp.sendAction(#selector(MainWindowController.openServer(_:)), to: nil, from: nil)
            }
            .buttonStyle(.specly(.secondary, size: .small))
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func selectEnvironment(_ id: String) {
        if model.isLive {
            model.selectEnvironment(id)
        } else if let match = MockData.environments.first(where: { $0.name == id }) {
            model.environment = match
            model.onEnvironmentSelected?()
        }
    }

    private func dotColor(for kind: EnvironmentKind) -> Color {
        switch kind {
        case .local: Palette.ok.color
        case .staging: Palette.warn.color
        case .production: Palette.bad.color
        }
    }
}

// MARK: - History Module

/// Dedicated sidebar module showing chronological request history with status, latency, and spec status.
struct HistorySidebarView: View {
    @Bindable var model: AppModel

    private struct TimeGroup: Identifiable {
        let title: String
        let entries: [RequestHistoryEntry]
        var id: String { title }
    }

    private var groupedEntries: [TimeGroup] {
        let calendar = Calendar.current
        var today: [RequestHistoryEntry] = []
        var yesterday: [RequestHistoryEntry] = []
        var earlier: [RequestHistoryEntry] = []

        for entry in model.filteredHistoryEntries {
            if calendar.isDateInToday(entry.timestamp) {
                today.append(entry)
            } else if calendar.isDateInYesterday(entry.timestamp) {
                yesterday.append(entry)
            } else {
                earlier.append(entry)
            }
        }

        var result: [TimeGroup] = []
        if !today.isEmpty { result.append(TimeGroup(title: String(localized: "Today"), entries: today)) }
        if !yesterday.isEmpty { result.append(TimeGroup(title: String(localized: "Yesterday"), entries: yesterday)) }
        if !earlier.isEmpty { result.append(TimeGroup(title: String(localized: "Earlier"), entries: earlier)) }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Palette.line.color)

            if groupedEntries.isEmpty {
                emptyState
            } else {
                List {
                    ForEach(groupedEntries) { group in
                        Section {
                            ForEach(group.entries) { entry in
                                HistoryRow(entry: entry, isSelected: model.selectedHistoryID == entry.id)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        model.selectHistoryEntry(entry)
                                    }
                                    .listRowBackground(RowSelectionBackground(selected: model.selectedHistoryID == entry.id, focused: true))
                                    .listRowInsets(EdgeInsets(top: 0, leading: Space.xs, bottom: 0, trailing: Space.xs))
                                    .contextMenu {
                                        Button {
                                            model.selectHistoryEntry(entry)
                                        } label: {
                                            Label("Inspect Response", systemImage: "doc.text.magnifyingglass")
                                        }
                                        Button {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(entry.url, forType: .string)
                                        } label: {
                                            Label("Copy URL", systemImage: "doc.on.doc")
                                        }
                                        Divider()
                                        Button(role: .destructive) {
                                            model.historyStore.remove(id: entry.id)
                                        } label: {
                                            Label("Remove", systemImage: "trash")
                                        }
                                    }
                            }
                        } header: {
                            HStack(spacing: Space.xs) {
                                Text(group.title)
                                    .font(Typo.captionStrong)
                                    .foregroundStyle(Palette.muted.color)
                                Text(verbatim: "\(group.entries.count)")
                                    .font(Typo.digits(10.5))
                                    .foregroundStyle(Palette.faint.color)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 24)
            }

            Divider().overlay(Palette.line.color)
            filterBar
        }
    }

    private var header: some View {
        HStack(spacing: Space.s) {
            Text("History")
                .font(Typo.heading)
                .foregroundStyle(Palette.ink.color)
            Text(verbatim: "\(model.historyStore.entries.count)")
                .font(Typo.digits(11))
                .foregroundStyle(Palette.faint.color)
            Spacer(minLength: 0)
            if !model.historyStore.entries.isEmpty {
                Button("Clear") {
                    withMotion(Motion.fast) {
                        model.historyStore.clear()
                        model.selectedHistoryID = nil
                    }
                }
                .buttonStyle(.plain)
                .font(Typo.caption.weight(.medium))
                .foregroundStyle(Palette.muted.color)
                .help("Clear request history")
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.top, Space.s)
        .padding(.bottom, Space.s)
    }

    private var emptyState: some View {
        VStack(spacing: Space.m) {
            Spacer()
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Palette.faint.color)
                .accessibilityHidden(true)
            Text(model.historyFilter.isEmpty ? String(localized: "No requests sent yet") : String(localized: "No matching history"))
                .font(Typo.callout)
                .foregroundStyle(Palette.muted.color)
            if model.historyFilter.isEmpty {
                Text("Sent requests appear here with their status, latency, and spec verdict.")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.faint.color)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Space.l)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var filterBar: some View {
        SpeclyFilterField(
            text: $model.historyFilter,
            placeholder: "Filter history",
            accessibilityLabel: "Filter history"
        )
        .padding(.horizontal, Space.s)
        .padding(.vertical, 6)
    }
}

private struct HistoryRow: View {
    let entry: RequestHistoryEntry
    let isSelected: Bool

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        HStack(spacing: Space.xs) {
            MethodBadge(method: entry.method, width: 42)
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: entry.path)
                    .font(Typo.codeSmall)
                    .foregroundStyle(Palette.ink.color)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: Space.xs) {
                    Text(verbatim: Self.timeFormatter.string(from: entry.timestamp))
                        .font(Typo.digits(10))
                        .foregroundStyle(Palette.faint.color)
                    if let ms = entry.durationMs {
                        Text(verbatim: "·")
                            .font(Typo.caption)
                            .foregroundStyle(Palette.faint.color)
                        Text(verbatim: TimelinePhase.format(Double(ms)))
                            .font(Typo.digits(10))
                            .foregroundStyle(Palette.muted.color)
                    } else if entry.errorMessage != nil {
                        Text(verbatim: "·")
                            .font(Typo.caption)
                            .foregroundStyle(Palette.faint.color)
                        Text("Failed")
                            .font(Typo.caption)
                            .foregroundStyle(Palette.bad.color)
                    }
                }
            }

            Spacer(minLength: Space.xs)

            if let code = entry.statusCode {
                Text(verbatim: "\(code)")
                    .font(Typo.digits(11, weight: .semibold))
                    .foregroundStyle(StatusCodeTone.tone(code).foreground)
            } else if entry.errorMessage != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Palette.bad.color)
            }

            if entry.specStatus != .none {
                SpecDot(status: entry.specStatus)
                    .help(entry.specStatus.accessibilityLabel)
            }
        }
        .frame(minHeight: 28)
        .padding(.horizontal, Space.xs)
        .padding(.vertical, 3)
        .help("\(entry.method.rawValue) \(entry.url)")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

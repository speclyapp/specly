import AppKit
import SpeclyHTTP
import SwiftUI
import UniformTypeIdentifiers

/// Tabs shown in the Settings window (⌘,).
enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case requests
    case shortcuts
    case network
    case spec
    case sync
    case mcp
    case plugins
    case license

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: String(localized: "General")
        case .requests: String(localized: "Requests")
        case .shortcuts: String(localized: "Shortcuts")
        case .network: String(localized: "Network & TLS")
        case .spec: String(localized: "Spec")
        case .sync: String(localized: "iCloud Sync")
        case .mcp: String(localized: "MCP")
        case .plugins: String(localized: "Plugins")
        case .license: String(localized: "License")
        }
    }

    var subtitle: String {
        switch self {
        case .general: String(localized: "Appearance, accent colour, and software updates.")
        case .requests: String(localized: "Timeouts, redirects, and Production Guard protection.")
        case .shortcuts: String(localized: "Record and customize keyboard shortcuts synced to the menu bar.")
        case .network: String(localized: "SSL verification, HTTP or SOCKS5 proxy, and mTLS client certificates.")
        case .spec: String(localized: "Automatic OpenAPI refetch and drift checks.")
        case .sync: String(localized: "Sync YAML collections across your Macs with CloudKit Private DB.")
        case .mcp: String(localized: "Connect AI coding agents to Specly without leaking secrets.")
        case .plugins: String(localized: "Built-in extensions, code generators, and sandboxed QuickJS plugins.")
        case .license: String(localized: "Offline Ed25519 commercial license key and Perpetual Fallback status.")
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .requests: "paperplane"
        case .shortcuts: "keyboard"
        case .network: "network.badge.shield.half.filled"
        case .spec: "doc.text.magnifyingglass"
        case .sync: "icloud"
        case .mcp: "cpu"
        case .plugins: "puzzlepiece.extension"
        case .license: "key.horizontal"
        }
    }
}

@MainActor
@Observable
final class SettingsNavigationModel {
    var selectedTab: SettingsTab = .general
}

/// The Settings window (⌘,): calm macOS sidebar-split window matching Specly's design system.
@MainActor
final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()

    private let navigation = SettingsNavigationModel()

    private init() {
        let rootView = SettingsRootView(navigation: navigation).speclyTheme()
        let host = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.backgroundColor = Palette.window.nsColor
        window.setContentSize(NSSize(width: 680, height: 656))
        if !window.setFrameUsingName("SpeclySettingsV5") { window.center() }
        window.setFrameAutosaveName("SpeclySettingsV5")
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Shows the window on `tab` (`general`, `requests`, `spec`, `mcp`), without activating the app.
    func show(tab: String?) {
        if let tab, let resolved = SettingsTab(rawValue: tab.lowercased()) {
            navigation.selectedTab = resolved
        }
        window?.orderFront(nil)
    }

    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func open(tab: SettingsTab) {
        navigation.selectedTab = tab
        show()
    }
}

// MARK: - Root two-pane layout

private struct SettingsRootView: View {
    @Bindable var navigation: SettingsNavigationModel
    @Environment(Theme.self) private var theme

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle()
                .fill(Palette.line.color)
                .frame(width: 1)
                .ignoresSafeArea()
            detailPane
        }
        .frame(width: 680, height: 656)
        .background(Palette.window.color)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Settings")
                .font(Typo.captionStrong)
                .foregroundStyle(Palette.faint.color)
                .padding(.horizontal, Space.s)
                .padding(.top, 38)
                .padding(.bottom, Space.xs)

            ForEach(SettingsTab.allCases) { tab in
                let selected = navigation.selectedTab == tab
                Button {
                    withMotion(Motion.fast) { navigation.selectedTab = tab }
                } label: {
                    HStack(spacing: Space.s) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? theme.accent.base.color : Palette.muted.color)
                            .frame(width: 18, alignment: .center)
                        Text(tab.title)
                            .font(Typo.body.weight(selected ? .medium : .regular))
                            .foregroundStyle(selected ? Palette.ink.color : Palette.muted.color)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, Space.s)
                    .frame(height: 30)
                    .background(
                        selected ? Palette.sidebarSelection.color : .clear,
                        in: RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            Spacer()

            HStack(spacing: Space.xs) {
                Text("Specly \(UpdateCoordinator.shared.currentVersion)")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.faint.color)
            }
            .padding(.horizontal, Space.s)
            .padding(.bottom, Space.m)
        }
        .padding(.horizontal, Space.m)
        .frame(width: 176)
        .frame(maxHeight: .infinity)
        .background(Palette.sidebar.color)
    }

    private var detailPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(navigation.selectedTab.title)
                        .font(Typo.title)
                        .foregroundStyle(Palette.ink.color)
                    Text(navigation.selectedTab.subtitle)
                        .font(Typo.callout)
                        .foregroundStyle(Palette.muted.color)
                }
                .padding(.top, 26)

                switch navigation.selectedTab {
                case .general:
                    GeneralSettingsView()
                case .requests:
                    RequestSettingsView()
                case .shortcuts:
                    ShortcutsSettingsView()
                case .network:
                    NetworkSettingsView()
                case .spec:
                    SpecSettingsView()
                case .sync:
                    SyncSettingsView()
                case .mcp:
                    MCPSettingsView()
                case .plugins:
                    PluginsSettingsView()
                case .license:
                    LicenseSettingsView()
                }
            }
            .padding(.horizontal, Space.xl)
            .padding(.bottom, Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Palette.window.color)
    }
}

// MARK: - Reusable calm settings primitives

struct SettingsSection<Content: View>: View {
    let title: String?
    let footer: String?
    @ViewBuilder let content: Content

    init(_ title: String? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if let title {
                Text(title)
                    .font(Typo.captionStrong)
                    .foregroundStyle(Palette.muted.color)
                    .padding(.leading, 2)
                    .padding(.bottom, 2)
            }
            VStack(spacing: 0) {
                content
            }
            .background(Palette.pane.color, in: RoundedRectangle(cornerRadius: Radius.m, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.m, style: .continuous)
                    .strokeBorder(Palette.line.color, lineWidth: 1)
            )
            if let footer {
                Text(footer)
                    .font(Typo.caption)
                    .foregroundStyle(Palette.faint.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 2)
                    .padding(.top, 2)
            }
        }
    }
}

struct SettingsRow<Control: View>: View {
    let title: String
    let subtitle: String?
    var showsDivider: Bool
    @ViewBuilder let control: Control

    init(_ title: String, subtitle: String? = nil, divider: Bool = true, @ViewBuilder control: () -> Control) {
        self.title = title
        self.subtitle = subtitle
        self.showsDivider = divider
        self.control = control()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: Space.m) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(Typo.body)
                        .foregroundStyle(Palette.ink.color)
                    if let subtitle {
                        Text(subtitle)
                            .font(Typo.caption)
                            .foregroundStyle(Palette.muted.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: Space.s)
                control
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, 10)
            .frame(minHeight: 42)

            if showsDivider {
                Rectangle()
                    .fill(Palette.line.color)
                    .frame(height: 1)
                    .padding(.leading, Space.m)
            }
        }
    }
}

// MARK: - General

struct GeneralSettingsView: View {
    @Bindable private var settings = AppSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            SettingsSection(
                String(localized: "Appearance"),
                footer: String(localized: "Accent colours Send, links, and active indicators. HTTP status colours never change.")
            ) {
                SettingsRow(String(localized: "Theme")) {
                    SpeclySegmented(
                        selection: $settings.appearance,
                        items: [
                            .init(value: .system, title: String(localized: "System")),
                            .init(value: .light, title: String(localized: "Light")),
                            .init(value: .dark, title: String(localized: "Dark")),
                        ],
                        compact: true
                    )
                }
                SettingsRow(String(localized: "Accent")) {
                    AccentSwatches(selection: $settings.accent)
                }
                SettingsRow(
                    String(localized: "Response pane"),
                    subtitle: String(localized: "Place the response beside the request or stacked below (⌥⌘L)."),
                    divider: false
                ) {
                    SpeclySegmented(
                        selection: $settings.responseLayout,
                        items: [
                            .init(value: .right, title: String(localized: "Right")),
                            .init(value: .bottom, title: String(localized: "Bottom")),
                        ],
                        compact: true
                    )
                }
            }

            SettingsSection(
                String(localized: "Updates"),
                footer: String(localized: "Checks GitHub Releases directly. No machine identifiers or telemetry are sent.")
            ) {
                SettingsRow(String(localized: "Check automatically")) {
                    Toggle("", isOn: $settings.checkForUpdatesAutomatically)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                SettingsRow(
                    String(localized: "Current version"),
                    subtitle: "v\(UpdateCoordinator.shared.currentVersion)",
                    divider: false
                ) {
                    Button(UpdateCoordinator.shared.isChecking ? String(localized: "Checking…") : String(localized: "Check Now…")) {
                        UpdateCoordinator.shared.checkForUpdates(interactive: true)
                    }
                    .buttonStyle(.specly(.secondary, size: .small))
                    .disabled(UpdateCoordinator.shared.isChecking)
                }
            }
        }
    }
}

// MARK: - Requests

struct RequestSettingsView: View {
    @Bindable private var settings = AppSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            SettingsSection(
                String(localized: "Timeout"),
                footer: String(localized: "Maximum duration for a request, redirects included. Set to 0 to wait indefinitely.")
            ) {
                SettingsRow(String(localized: "Request timeout"), divider: false) {
                    HStack(spacing: Space.s) {
                        Text(settings.requestTimeoutSeconds == 0 ? String(localized: "None")
                             : String(localized: "\(settings.requestTimeoutSeconds) s"))
                            .font(Typo.digits(12.5, weight: .medium))
                            .foregroundStyle(Palette.ink.color)
                            .frame(minWidth: 42, alignment: .trailing)
                        Stepper("Timeout", value: $settings.requestTimeoutSeconds, in: 0...600, step: 5)
                            .labelsHidden()
                            .controlSize(.small)
                    }
                }
            }

            SettingsSection(
                String(localized: "Redirects"),
                footer: String(localized: "When off, Specly displays the raw 3xx response and its Location header.")
            ) {
                SettingsRow(String(localized: "Follow redirects")) {
                    Toggle("", isOn: $settings.followRedirects)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                SettingsRow(String(localized: "Maximum hops"), divider: false) {
                    HStack(spacing: Space.s) {
                        Text(String(localized: "\(settings.maxRedirects)"))
                            .font(Typo.digits(12.5, weight: .medium))
                            .foregroundStyle(settings.followRedirects ? Palette.ink.color : Palette.faint.color)
                            .frame(minWidth: 24, alignment: .trailing)
                        Stepper("Maximum hops", value: $settings.maxRedirects, in: 1...30)
                            .labelsHidden()
                            .controlSize(.small)
                    }
                    .disabled(!settings.followRedirects)
                }
            }

            SettingsSection(
                String(localized: "Production Guard"),
                footer: settings.productionGuardMode.footerDescription
            ) {
                SettingsRow(
                    String(localized: "Hold to send"),
                    subtitle: String(localized: "Protects against accidental write requests to live servers."),
                    divider: false
                ) {
                    SpeclySegmented(
                        selection: $settings.productionGuardMode,
                        items: AppSettings.ProductionGuardMode.allCases.map { .init(value: $0, title: $0.title) },
                        compact: true
                    )
                }
            }
        }
    }
}

// MARK: - Shortcuts

struct ShortcutsSettingsView: View {
    @Bindable private var settings = AppSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            SettingsSection(
                String(localized: "Keyboard Shortcuts"),
                footer: String(localized: "Click a recorder and press a modifier + key combination. Press Escape to cancel, or Delete to clear.")
            ) {
                let actions = AppSettings.ShortcutAction.allCases
                ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                    SettingsRow(
                        action.title,
                        subtitle: action.subtitle,
                        divider: index < actions.count - 1
                    ) {
                        SpeclyShortcutRecorder(
                            shortcut: Binding(
                                get: { settings.shortcut(for: action) },
                                set: { settings.setShortcut($0, for: action) }
                            ),
                            defaultShortcut: action.defaultShortcut
                        )
                    }
                }
            }

            HStack {
                Spacer()
                Button(String(localized: "Reset All to Defaults")) {
                    SpeclyHaptics.alignment()
                    settings.resetAllShortcuts()
                }
                .buttonStyle(.specly(.secondary, size: .small))
                .disabled(!settings.hasCustomShortcuts)
            }
        }
    }
}

// MARK: - Network & TLS

struct NetworkSettingsView: View {
    @Bindable private var settings = AppSettings.shared
    @State private var editingCert: ClientCertificateConfig?
    @State private var isAddingCert = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            // 1. SSL / TLS Verification
            SettingsSection(
                String(localized: "SSL / TLS Verification"),
                footer: String(localized: "Applies to outgoing HTTPS requests. Turn off only when testing localhost or self-signed development servers.")
            ) {
                SettingsRow(
                    String(localized: "Verify SSL certificates"),
                    subtitle: String(localized: "Reject untrusted, expired, or mismatched server certificates."),
                    divider: !settings.verifySSLCertificates
                ) {
                    Toggle("", isOn: $settings.verifySSLCertificates)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                if !settings.verifySSLCertificates {
                    HStack(alignment: .top, spacing: Space.s) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Palette.warn.color)
                            .padding(.top, 1)
                            .accessibilityHidden(true)
                        Text("SSL verification is off. Self-signed and expired certificates are accepted for all requests.")
                            .font(Typo.caption)
                            .foregroundStyle(Palette.warn.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, Space.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.warnSoft.color)
                }
            }

            // 2. Proxy
            SettingsSection(
                String(localized: "Proxy"),
                footer: settings.proxyMode == .off
                    ? String(localized: "Requests connect directly to the target server.")
                    : String(localized: "Proxy passwords are saved in the macOS Keychain and redacted from logs and wire previews.")
            ) {
                SettingsRow(String(localized: "Mode"), divider: settings.proxyMode != .off) {
                    SpeclySegmented(
                        selection: $settings.proxyMode,
                        items: AppSettings.ProxyModeChoice.allCases.map { .init(value: $0, title: $0.title) },
                        compact: true
                    )
                }
                if settings.proxyMode != .off {
                    SettingsRow(String(localized: "Host & Port")) {
                        HStack(spacing: Space.xs) {
                            settingsTextField(
                                text: $settings.proxyHost,
                                placeholder: "127.0.0.1",
                                width: 176
                            )
                            Text(":")
                                .font(Typo.codeSmall)
                                .foregroundStyle(Palette.faint.color)
                            settingsTextField(
                                text: $settings.proxyPort,
                                placeholder: settings.proxyMode == .socks5 ? "1080" : "8080",
                                width: 64
                            )
                        }
                    }
                    if settings.proxyMode == .http {
                        SettingsRow(
                            String(localized: "Connect to proxy over TLS"),
                            subtitle: String(localized: "Use HTTPS when talking to the proxy server itself.")
                        ) {
                            Toggle("", isOn: $settings.proxyUseTLS)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }
                    }
                    SettingsRow(String(localized: "Username")) {
                        settingsTextField(
                            text: $settings.proxyUsername,
                            placeholder: String(localized: "Optional"),
                            width: 248
                        )
                    }
                    SettingsRow(String(localized: "Password")) {
                        HStack(spacing: Space.xs) {
                            SecureField(
                                "",
                                text: $settings.proxyPassword,
                                prompt: Text(String(localized: "Optional")).foregroundStyle(Palette.faint.color)
                            )
                            .labelsHidden()
                            .textFieldStyle(.plain)
                            .font(Font.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Palette.ink.color)
                            .padding(.horizontal, Space.s)
                            .frame(width: 226, height: 24)
                            .background(Palette.codeBackground.color, in: RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                                    .strokeBorder(Palette.line.color, lineWidth: 1)
                            )
                            Image(systemName: "lock.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(Palette.faint.color)
                                .help(String(localized: "Saved in the Keychain"))
                        }
                    }
                    SettingsRow(
                        String(localized: "Bypass hosts"),
                        subtitle: String(localized: "Comma-separated: localhost, 127.0.0.1, .internal.corp, *.local"),
                        divider: false
                    ) {
                        settingsTextField(
                            text: $settings.proxyBypassHosts,
                            placeholder: "localhost, 127.0.0.1",
                            width: 248
                        )
                    }
                }
            }

            // 3. Client Certificates (mTLS)
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack {
                    Text(String(localized: "Client Certificates (mTLS)"))
                        .font(Typo.captionStrong)
                        .foregroundStyle(Palette.muted.color)
                        .padding(.leading, 2)
                    Spacer()
                    Button {
                        isAddingCert = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(String(localized: "Add Certificate…"))
                        }
                    }
                    .buttonStyle(.specly(.secondary, size: .small))
                }

                VStack(spacing: 0) {
                    if settings.clientCertificates.isEmpty {
                        HStack(spacing: Space.s) {
                            Image(systemName: "checkmark.seal")
                                .font(.system(size: 13))
                                .foregroundStyle(Palette.faint.color)
                                .accessibilityHidden(true)
                            Text("No client certificates configured. Add PEM or PKCS#12 certificates to authenticate per host.")
                                .font(Typo.callout)
                                .foregroundStyle(Palette.muted.color)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(Space.m)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(Array(settings.clientCertificates.enumerated()), id: \.element.id) { index, cert in
                            let isLast = index == settings.clientCertificates.count - 1
                            clientCertRow(cert, divider: !isLast)
                        }
                    }
                }
                .background(Palette.pane.color, in: RoundedRectangle(cornerRadius: Radius.m, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.m, style: .continuous)
                        .strokeBorder(Palette.line.color, lineWidth: 1)
                )

                Text("Matched per host pattern (exact, *.domain.com, or .domain.com) and optional port. Passphrases stay in the Keychain.")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.faint.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 2)
                    .padding(.top, 2)
            }
        }
        .sheet(isPresented: $isAddingCert) {
            ClientCertificateEditorSheet(
                existing: nil,
                onSave: { newCert in
                    settings.clientCertificates.append(newCert)
                    isAddingCert = false
                },
                onCancel: { isAddingCert = false }
            )
            .speclyTheme()
        }
        .sheet(item: $editingCert) { cert in
            ClientCertificateEditorSheet(
                existing: cert,
                onSave: { updated in
                    if let idx = settings.clientCertificates.firstIndex(where: { $0.id == updated.id }) {
                        settings.clientCertificates[idx] = updated
                    }
                    editingCert = nil
                },
                onCancel: { editingCert = nil }
            )
            .speclyTheme()
        }
    }

    private func clientCertRow(_ cert: ClientCertificateConfig, divider: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.s) {
                Toggle("", isOn: Binding(
                    get: { cert.enabled },
                    set: { enabled in
                        if let idx = settings.clientCertificates.firstIndex(where: { $0.id == cert.id }) {
                            settings.clientCertificates[idx].enabled = enabled
                        }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: Space.xs) {
                        Text(cert.port.map { "\(cert.host):\($0)" } ?? cert.host)
                            .font(Typo.codeSmall.weight(.medium))
                            .foregroundStyle(cert.enabled ? Palette.ink.color : Palette.muted.color)
                            .lineLimit(1)
                        if let p12 = cert.pkcs12Path, !p12.isEmpty {
                            Text("P12")
                                .font(Typo.caption)
                                .foregroundStyle(Palette.muted.color)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Palette.selection.color, in: RoundedRectangle(cornerRadius: 4))
                        } else if let pem = cert.certificatePath, !pem.isEmpty {
                            Text("PEM")
                                .font(Typo.caption)
                                .foregroundStyle(Palette.muted.color)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Palette.selection.color, in: RoundedRectangle(cornerRadius: 4))
                        }
                        if let ca = cert.caBundlePath, !ca.isEmpty {
                            Text("CA")
                                .font(Typo.caption)
                                .foregroundStyle(Palette.muted.color)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Palette.selection.color, in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                    Text(certSummary(cert))
                        .font(Typo.caption)
                        .foregroundStyle(Palette.muted.color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: Space.s)

                Button(String(localized: "Edit")) {
                    editingCert = cert
                }
                .buttonStyle(.specly(.ghost, size: .small))

                Button {
                    settings.removeClientCertificate(id: cert.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                }
                .buttonStyle(.specly(.ghost, size: .small))
                .help(String(localized: "Remove certificate"))
                .accessibilityLabel(String(localized: "Remove certificate for \(cert.host)"))
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, 9)

            if divider {
                Rectangle()
                    .fill(Palette.line.color)
                    .frame(height: 1)
                    .padding(.leading, Space.m)
            }
        }
    }

    private func certSummary(_ cert: ClientCertificateConfig) -> String {
        var parts: [String] = []
        if let p12 = cert.pkcs12Path, !p12.isEmpty {
            parts.append((p12 as NSString).lastPathComponent)
        } else if let crt = cert.certificatePath, !crt.isEmpty {
            parts.append((crt as NSString).lastPathComponent)
            if let key = cert.keyPath, !key.isEmpty {
                parts.append((key as NSString).lastPathComponent)
            }
        }
        if let ca = cert.caBundlePath, !ca.isEmpty {
            parts.append("CA: \((ca as NSString).lastPathComponent)")
        }
        return parts.joined(separator: " · ")
    }

    private func settingsTextField(text: Binding<String>, placeholder: String, width: CGFloat) -> some View {
        TextField(
            "",
            text: text,
            prompt: Text(placeholder).foregroundStyle(Palette.faint.color)
        )
        .labelsHidden()
        .textFieldStyle(.plain)
        .font(Font.system(size: 11.5, design: .monospaced))
        .foregroundStyle(Palette.ink.color)
        .lineLimit(1)
        .padding(.horizontal, Space.s)
        .frame(width: width, height: 24)
        .background(Palette.codeBackground.color, in: RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                .strokeBorder(Palette.line.color, lineWidth: 1)
        )
    }
}

private struct ClientCertificateEditorSheet: View {
    enum FormatChoice: String, CaseIterable {
        case pem
        case pkcs12

        var title: String {
            switch self {
            case .pem: String(localized: "PEM (Cert + Key)")
            case .pkcs12: String(localized: "PKCS#12 (.p12)")
            }
        }
    }

    let existing: ClientCertificateConfig?
    let onSave: (ClientCertificateConfig) -> Void
    let onCancel: () -> Void

    @State private var host: String
    @State private var portText: String
    @State private var format: FormatChoice
    @State private var certPath: String
    @State private var keyPath: String
    @State private var pkcs12Path: String
    @State private var passphrase: String
    @State private var caBundlePath: String

    init(existing: ClientCertificateConfig?, onSave: @escaping (ClientCertificateConfig) -> Void, onCancel: @escaping () -> Void) {
        self.existing = existing
        self.onSave = onSave
        self.onCancel = onCancel
        _host = State(initialValue: existing?.host ?? "")
        _portText = State(initialValue: existing?.port.map(String.init) ?? "")
        let isP12 = existing?.pkcs12Path.map { !$0.isEmpty } ?? false
        _format = State(initialValue: isP12 ? .pkcs12 : .pem)
        _certPath = State(initialValue: existing?.certificatePath ?? "")
        _keyPath = State(initialValue: existing?.keyPath ?? "")
        _pkcs12Path = State(initialValue: existing?.pkcs12Path ?? "")
        _passphrase = State(initialValue: existing?.passphrase ?? "")
        _caBundlePath = State(initialValue: existing?.caBundlePath ?? "")
    }

    private var canSave: Bool {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return false }
        if !portText.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let p = Int(portText.trimmingCharacters(in: .whitespaces)), (1...65535).contains(p) else { return false }
        }
        let hasCA = !caBundlePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch format {
        case .pem:
            let hasCert = !certPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasKey = !keyPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return (hasCert && hasKey) || (!hasCert && !hasKey && hasCA)
        case .pkcs12:
            let hasP12 = !pkcs12Path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return hasP12 || hasCA
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(existing == nil ? String(localized: "Add Client Certificate") : String(localized: "Edit Client Certificate"))
                    .font(Typo.title)
                Text("Configure mutual TLS credentials or a custom CA bundle for matching HTTPS hosts.")
                    .font(Typo.callout)
                    .foregroundStyle(Palette.muted.color)
            }

            FormCard {
                FormRow(String(localized: "Host")) {
                    HStack(spacing: Space.xs) {
                        TextField("api.example.com or *.example.com", text: $host)
                            .textFieldStyle(.roundedBorder)
                            .font(Typo.codeSmall)
                        TextField("Port", text: $portText)
                            .textFieldStyle(.roundedBorder)
                            .font(Typo.codeSmall)
                            .frame(width: 72)
                    }
                }
                FormRow(String(localized: "Format")) {
                    SpeclySegmented(
                        selection: $format,
                        items: FormatChoice.allCases.map { .init(value: $0, title: $0.title) },
                        compact: true
                    )
                }
                if format == .pem {
                    FormRow(String(localized: "Certificate (.pem)")) {
                        fileRow(path: $certPath, placeholder: "/path/to/client.pem", extensions: ["pem", "crt", "cer"])
                    }
                    FormRow(String(localized: "Private Key (.pem)")) {
                        fileRow(path: $keyPath, placeholder: "/path/to/client-key.pem", extensions: ["pem", "key"])
                    }
                } else {
                    FormRow(String(localized: "PKCS#12 (.p12)")) {
                        fileRow(path: $pkcs12Path, placeholder: "/path/to/client.p12", extensions: ["p12", "pfx"])
                    }
                }
                FormRow(String(localized: "Passphrase")) {
                    SecureField(String(localized: "Optional (stored in Keychain)"), text: $passphrase)
                        .textFieldStyle(.roundedBorder)
                }
                FormRow(String(localized: "Custom CA (.pem)")) {
                    fileRow(path: $caBundlePath, placeholder: String(localized: "Optional custom CA root bundle"), extensions: ["pem", "crt", "cer"])
                }
            }

            HStack {
                Spacer()
                Button(String(localized: "Cancel"), action: onCancel)
                    .buttonStyle(.specly(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save")) {
                    let parsedPort = Int(portText.trimmingCharacters(in: .whitespaces))
                    let trimmedCA = caBundlePath.trimmingCharacters(in: .whitespacesAndNewlines)
                    let config = ClientCertificateConfig(
                        id: existing?.id ?? UUID(),
                        host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                        port: parsedPort,
                        certificatePath: format == .pem ? certPath.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil,
                        keyPath: format == .pem ? keyPath.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil,
                        pkcs12Path: format == .pkcs12 ? pkcs12Path.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil,
                        passphrase: passphrase.isEmpty ? nil : passphrase,
                        caBundlePath: trimmedCA.isEmpty ? nil : trimmedCA,
                        enabled: existing?.enabled ?? true
                    )
                    onSave(config)
                }
                .buttonStyle(.specly(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(Space.xl)
        .frame(width: 520)
        .sheetBackground()
    }

    private func fileRow(path: Binding<String>, placeholder: String, extensions: [String]) -> some View {
        HStack(spacing: Space.xs) {
            TextField(placeholder, text: path)
                .textFieldStyle(.roundedBorder)
                .font(Typo.codeSmall)
            Button(String(localized: "Choose…")) {
                let panel = NSOpenPanel()
                panel.canChooseFiles = true
                panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
                if panel.runModal() == .OK, let url = panel.url {
                    path.wrappedValue = url.path
                }
            }
            .buttonStyle(.specly(.secondary, size: .small))
            .fixedSize()
        }
    }
}

// MARK: - Spec

struct SpecSettingsView: View {
    @Bindable private var settings = AppSettings.shared

    var body: some View {
        SettingsSection(
            String(localized: "Sync"),
            footer: String(localized: "Specly refetches the OpenAPI document using ETag and SHA-256 on open and on this schedule.")
        ) {
            SettingsRow(String(localized: "Check spec for changes"), divider: false) {
                Picker("", selection: $settings.specRefetch) {
                    ForEach(AppSettings.RefetchInterval.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .frame(width: 196)
            }
        }
    }
}

// MARK: - MCP (AI Coding Agents)

struct MCPSettingsView: View {
    @State private var selectedClient: MCPClientKind = .claudeCode
    @State private var workspacePath = ""
    @State private var allowProdWrites = false
    @State private var copiedKind: CopiedKind?
    @State private var installStatuses: [MCPClientKind: MCPInstallStatus] = [:]
    @State private var skillInstalled = false
    @State private var statusBanner: (message: String, isError: Bool)?
    @Environment(Theme.self) private var theme

    private enum CopiedKind {
        case snippet
        case aiPrompt
        case skill
    }

    private static let skillInstallCommand = "npx skills add https://github.com/speclyapp/specly --skill specly"

    private static let toolNames = [
        "inspect_workspace",
        "list_endpoints",
        "get_endpoint",
        "send_request",
        "check_spec_drift",
        "run_collection",
    ]

    private var executablePath: String {
        let current = Bundle.main.executablePath ?? "/Applications/Specly.app/Contents/MacOS/Specly"
        if current.contains("/Applications/Specly.app/") {
            return "/Applications/Specly.app/Contents/MacOS/Specly"
        }
        return current
    }

    private var mcpArguments: [String] {
        var args = ["--mcp"]
        let trimmed = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            args.append(contentsOf: ["--workspace", trimmed])
        }
        if allowProdWrites {
            args.append("--allow-prod-writes")
        }
        return args
    }

    private var currentStatus: MCPInstallStatus {
        installStatuses[selectedClient] ?? .notInstalled
    }

    private var snippet: String {
        switch selectedClient {
        case .claudeCode:
            let quotedArgs = mcpArguments.map(Self.shellQuote).joined(separator: " ")
            return "claude mcp add specly -- \(Self.shellQuote(executablePath)) \(quotedArgs)"
        case .cursor, .antigravity, .windsurf, .generic:
            let argsJSON = mcpArguments.map { "\"\(Self.jsonEscape($0))\"" }.joined(separator: ", ")
            return """
            {
              "mcpServers": {
                "specly": {
                  "command": "\(Self.jsonEscape(executablePath))",
                  "args": [\(argsJSON)]
                }
              }
            }
            """
        case .codex:
            let argsTOML = mcpArguments.map { "\"\(Self.jsonEscape($0))\"" }.joined(separator: ", ")
            return """
            [mcp_servers.specly]
            command = "\(Self.jsonEscape(executablePath))"
            args = [\(argsTOML)]
            """
        }
    }

    /// Complete, paste-ready prompt so an AI coding agent installs both Specly MCP and the `specly` skill automatically.
    private var aiInstallPrompt: String {
        let step1: String
        switch selectedClient {
        case .claudeCode:
            step1 = """
            1. Register the Specly MCP server by running:
            ```bash
            \(snippet)
            ```
            """
        case .codex:
            step1 = """
            1. Add this MCP server block to `\(selectedClient.configLocation)` (keep existing entries intact):
            ```toml
            \(snippet)
            ```
            """
        case .cursor, .antigravity, .windsurf, .generic:
            step1 = """
            1. Merge this server entry into `\(selectedClient.configLocation)` (keep any existing `mcpServers` intact):
            ```json
            \(snippet)
            ```
            """
        }

        return """
        Set up the Specly MCP server and agent skill for me in \(selectedClient.rawValue):

        \(step1)

        2. Install the Specly agent skill so you know how to test APIs and validate OpenAPI specs without reading secrets:
        ```bash
        \(Self.skillInstallCommand)
        ```

        3. Verify `\(Self.shellQuote(executablePath)) --mcp` responds to an MCP `initialize` handshake, then tell me when it's ready to use.
        """
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            // 3x2 AI client selector with official brand logos + live installed badge
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Client")
                    .font(Typo.captionStrong)
                    .foregroundStyle(Palette.muted.color)
                    .padding(.leading, 2)

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(MCPClientKind.allCases) { client in
                        let selected = selectedClient == client
                        let installed = (installStatuses[client] ?? .notInstalled) != .notInstalled
                        Button {
                            withMotion(Motion.fast) {
                                selectedClient = client
                                statusBanner = nil
                            }
                        } label: {
                            HStack(spacing: 8) {
                                clientIcon(client, size: 16, selected: selected)
                                Text(client.rawValue)
                                    .font(Typo.callout.weight(selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? Palette.ink.color : Palette.muted.color)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                                if installed {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(Palette.ok.color)
                                        .help("Installed in \(client.configLocation)")
                                }
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 36)
                            .background(
                                selected ? Palette.segmentSelected.color : Palette.pane.color,
                                in: RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                                    .strokeBorder(selected ? theme.accent.base.color.opacity(0.85) : Palette.line.color, lineWidth: selected ? 1.25 : 1)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Standalone setup snippet card with direct 1-click Install + Copy + Copy for AI
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Setup")
                    .font(Typo.captionStrong)
                    .foregroundStyle(Palette.muted.color)
                    .padding(.leading, 2)

                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        clientIcon(selectedClient, size: 13, selected: true)
                        Text(selectedClient.configLocation)
                            .font(Font.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(Palette.muted.color)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        HStack(spacing: 6) {
                            Button {
                                copyToClipboard(snippet, kind: .snippet)
                            } label: {
                                Image(systemName: copiedKind == .snippet ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .buttonStyle(.specly(.secondary, size: .small))
                            .fixedSize()
                            .help("Copy raw config snippet")

                            Button {
                                copyToClipboard(aiInstallPrompt, kind: .aiPrompt)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: copiedKind == .aiPrompt ? "checkmark" : "sparkles")
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Text(copiedKind == .aiPrompt ? String(localized: "Copied") : String(localized: "Copy for AI"))
                                }
                            }
                            .buttonStyle(.specly(selectedClient.supportsDirectInstall ? .secondary : .primary, size: .small))
                            .fixedSize()
                            .help("Copy a prompt to paste into your AI agent")

                            if selectedClient.supportsDirectInstall {
                                if currentStatus == .installedMatching {
                                    Button {
                                        uninstallCurrentClient()
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 10.5, weight: .semibold))
                                            Text("Installed")
                                        }
                                    }
                                    .buttonStyle(.specly(.secondary, size: .small))
                                    .fixedSize()
                                    .help("Click to remove Specly from \(selectedClient.configLocation)")
                                } else {
                                    Button {
                                        installCurrentClient()
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: currentStatus == .installedDifferent ? "arrow.triangle.2.circlepath" : "arrow.down.circle")
                                                .font(.system(size: 10.5, weight: .semibold))
                                            Text(currentStatus == .installedDifferent ? String(localized: "Update") : String(localized: "Install"))
                                        }
                                    }
                                    .buttonStyle(.specly(.primary, size: .small))
                                    .fixedSize()
                                    .help("Write Specly MCP directly into \(selectedClient.configLocation)")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, Space.s)
                    .background(Palette.pane.color)

                    Rectangle()
                        .fill(Palette.line.color)
                        .frame(height: 1)

                    Text(snippet)
                        .font(Font.system(size: 11, design: .monospaced))
                        .foregroundStyle(Palette.ink.color)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(Space.m)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Palette.codeBackground.color)
                }
                .clipShape(RoundedRectangle(cornerRadius: Radius.m, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.m, style: .continuous)
                        .strokeBorder(Palette.line.color, lineWidth: 1)
                )

                if let banner = statusBanner {
                    Text(banner.message)
                        .font(Typo.caption)
                        .foregroundStyle(banner.isError ? Palette.bad.color : Palette.ok.color)
                        .padding(.leading, 2)
                        .padding(.top, 2)
                }
            }

            SettingsSection(
                String(localized: "Options"),
                footer: String(localized: "Shares your macOS Keychain credentials with Specly without ever exposing secret values to the AI model.")
            ) {
                SettingsRow(String(localized: "Workspace")) {
                    HStack(spacing: Space.xs) {
                        TextField(
                            "",
                            text: $workspacePath,
                            prompt: Text("Folder or OpenAPI file")
                                .foregroundStyle(Palette.faint.color)
                        )
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .font(Font.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Palette.ink.color)
                        .lineLimit(1)
                        .padding(.horizontal, Space.s)
                        .frame(width: 196, height: 24)
                        .background(Palette.codeBackground.color, in: RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                                .strokeBorder(Palette.line.color, lineWidth: 1)
                        )

                        if !workspacePath.isEmpty {
                            Button {
                                workspacePath = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Palette.faint.color)
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            .help("Clear workspace path")
                        }

                        Button("Choose…") {
                            chooseWorkspace()
                        }
                        .buttonStyle(.specly(.secondary, size: .small))
                        .fixedSize()
                    }
                }

                SettingsRow(
                    String(localized: "Allow writes to Production"),
                    subtitle: String(localized: "POST, PUT, PATCH, and DELETE on prod stay blocked when off.")
                ) {
                    Toggle("", isOn: $allowProdWrites)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                SettingsRow(
                    String(localized: "Agent skill"),
                    subtitle: skillInstalled
                        ? String(localized: "Installed in ~/.agents/skills/specly/SKILL.md")
                        : String(localized: "Teaches agents how to verify APIs and fix OpenAPI drift."),
                    divider: false
                ) {
                    HStack(spacing: 6) {
                        Button {
                            copyToClipboard(Self.skillInstallCommand, kind: .skill)
                        } label: {
                            Image(systemName: copiedKind == .skill ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.specly(.secondary, size: .small))
                        .fixedSize()
                        .help("Copy npx skills add command")

                        Button {
                            toggleSkillInstall()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: skillInstalled ? "checkmark" : "arrow.down.circle")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text(skillInstalled ? String(localized: "Installed") : String(localized: "Install"))
                            }
                        }
                        .buttonStyle(.specly(.secondary, size: .small))
                        .fixedSize()
                        .help(skillInstalled ? "Click to remove ~/.agents/skills/specly" : "Install SKILL.md locally into ~/.agents/skills/specly")
                    }
                }
            }

            // Compact tool list
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Exposed tools")
                    .font(Typo.captionStrong)
                    .foregroundStyle(Palette.muted.color)
                    .padding(.leading, 2)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(Self.toolNames, id: \.self) { tool in
                        Text(tool)
                            .font(Font.system(size: 11, design: .monospaced))
                            .foregroundStyle(Palette.muted.color)
                            .lineLimit(1)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Palette.pane.color, in: RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                                    .strokeBorder(Palette.line.color, lineWidth: 1)
                            )
                    }
                }
            }
        }
        .onAppear { refreshInstallStatuses() }
        .onChange(of: workspacePath) { _, _ in refreshInstallStatuses() }
        .onChange(of: allowProdWrites) { _, _ in refreshInstallStatuses() }
    }

    @ViewBuilder
    private func clientIcon(_ client: MCPClientKind, size: CGFloat, selected: Bool) -> some View {
        if client.isMonochromeTemplate {
            Image(client.assetName)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .foregroundStyle(selected ? Palette.ink.color : Palette.muted.color)
        } else {
            Image(client.assetName)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .opacity(selected ? 1 : 0.82)
        }
    }

    private func refreshInstallStatuses() {
        var map: [MCPClientKind: MCPInstallStatus] = [:]
        for client in MCPClientKind.allCases {
            map[client] = MCPInstaller.status(for: client, command: executablePath, args: mcpArguments)
        }
        installStatuses = map
        skillInstalled = MCPInstaller.isSkillInstalled()
    }

    private func installCurrentClient() {
        do {
            try MCPInstaller.install(client: selectedClient, command: executablePath, args: mcpArguments)
            refreshInstallStatuses()
            statusBanner = ("Installed to \(selectedClient.configLocation). Restart \(selectedClient.rawValue) to load.", false)
        } catch {
            statusBanner = (error.localizedDescription, true)
        }
    }

    private func uninstallCurrentClient() {
        do {
            try MCPInstaller.uninstall(client: selectedClient)
            refreshInstallStatuses()
            statusBanner = ("Removed Specly from \(selectedClient.configLocation).", false)
        } catch {
            statusBanner = (error.localizedDescription, true)
        }
    }

    private func toggleSkillInstall() {
        do {
            if skillInstalled {
                try MCPInstaller.uninstallSkill()
                statusBanner = ("Removed Specly agent skill.", false)
            } else {
                try MCPInstaller.installSkill()
                statusBanner = ("Installed skill to ~/.agents/skills/specly/SKILL.md.", false)
            }
            refreshInstallStatuses()
        } catch {
            statusBanner = (error.localizedDescription, true)
        }
    }

    private func copyToClipboard(_ text: String, kind: CopiedKind) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedKind = kind
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            if copiedKind == kind { copiedKind = nil }
        }
    }

    private func chooseWorkspace() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Use Workspace")
        if panel.runModal() == .OK, let url = panel.url {
            workspacePath = url.path
        }
    }

    private static func shellQuote(_ value: String) -> String {
        if value.allSatisfy({ $0.isLetter || $0.isNumber || "-_./:@".contains($0) }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func jsonEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

// MARK: - Accent Swatches

private struct AccentSwatches: View {
    @Binding var selection: AccentChoice

    var body: some View {
        HStack(spacing: Space.m) {
            ForEach(AccentChoice.allCases, id: \.self) { choice in
                let selected = choice == selection
                Button { selection = choice } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(choice.palette.base.color)
                            .frame(width: 14, height: 14)
                            .padding(2)
                            .overlay(
                                Circle()
                                    .strokeBorder(selected ? Palette.ink.color.opacity(0.75) : .clear, lineWidth: 1.5)
                            )
                        Text(choice.title)
                            .font(Typo.callout.weight(selected ? .medium : .regular))
                            .foregroundStyle(selected ? Palette.ink.color : Palette.muted.color)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(choice.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

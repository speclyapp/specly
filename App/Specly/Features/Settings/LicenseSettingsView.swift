import AppKit
import SpeclyCore
import SwiftUI

/// Settings > License tab: offline Ed25519 license activation, Perpetual Fallback status, and plan overview.
struct LicenseSettingsView: View {
    @Bindable private var license = LicenseManager.shared

    @State private var keyInput = ""

    private static let accountPortalURL = URL(string: "https://account.specly.app")!
    private static let pricingURL = URL(string: "https://specly.app/pricing")!
    private static let commercialLicenseURL = URL(string: "https://github.com/speclyapp/specly/blob/main/COMMERCIAL-LICENSE.md")!

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            SettingsSection(
                String(localized: "Current Plan"),
                footer: String(localized: "Verified 100% offline with Ed25519 and stored in macOS Keychain. Zero telemetry or license server calls.")
            ) {
                SettingsRow(
                    license.tier.displayName,
                    subtitle: statusSubtitle,
                    divider: license.activePayload != nil
                ) {
                    statusPill
                }

                if let payload = license.activePayload {
                    SettingsRow(
                        String(localized: "Licensed to"),
                        subtitle: payload.email
                    ) {
                        Text(payload.seats == 1 ? String(localized: "Up to 3 Macs") : String(localized: "\(payload.seats) seats"))
                            .font(Typo.caption)
                            .foregroundStyle(Palette.muted.color)
                    }

                    SettingsRow(
                        String(localized: "Updates & Perpetual Fallback"),
                        subtitle: updatesSubtitle(for: payload),
                        divider: false
                    ) {
                        Text("Build \(license.buildDate.description)")
                            .font(Font.system(size: 11, design: .monospaced))
                            .foregroundStyle(Palette.faint.color)
                    }
                }
            }

            SettingsSection(
                String(localized: "Activate Offline License Key"),
                footer: String(localized: "Paste your SPECLY-... key from your receipt email, or click Activate in Specly on account.specly.app. Works 100% offline.")
            ) {
                VStack(alignment: .leading, spacing: Space.s) {
                    TextField(
                        "",
                        text: $keyInput,
                        prompt: Text("SPECLY-<payload>.<signature>")
                            .foregroundStyle(Palette.faint.color),
                        axis: .vertical
                    )
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(Font.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Palette.ink.color)
                    .lineLimit(2...4)
                    .padding(Space.s)
                    .background(Palette.codeBackground.color, in: RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                            .strokeBorder(Palette.line.color, lineWidth: 1)
                    )

                    HStack(spacing: Space.s) {
                        Button(String(localized: "Activate Key")) {
                            activateKey()
                        }
                        .buttonStyle(.specly(.primary, size: .small))
                        .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        if license.storedRawKey != nil {
                            Button(String(localized: "Remove License")) {
                                license.deactivate()
                                keyInput = ""
                            }
                            .buttonStyle(.specly(.secondary, size: .small))
                        }

                        Spacer(minLength: 0)

                        Button(String(localized: "Account Portal…")) {
                            NSWorkspace.shared.open(Self.accountPortalURL)
                        }
                        .buttonStyle(.specly(.secondary, size: .small))

                        Button(String(localized: "Buy Pro…")) {
                            NSWorkspace.shared.open(Self.pricingURL)
                        }
                        .buttonStyle(.specly(.secondary, size: .small))
                    }

                    if let feedback = license.lastFeedback {
                        Text(feedback.message)
                            .font(Typo.caption)
                            .foregroundStyle(feedback.isError ? Palette.bad.color : Palette.ok.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(Space.m)
            }

            SettingsSection(
                String(localized: "Dual License"),
                footer: String(localized: "All v0.6 core features (OpenAPI 3.1 Drift, MITM Capture Proxy, MCP) remain free in Community.")
            ) {
                SettingsRow(
                    String(localized: "Commercial & AGPL-3.0 Terms"),
                    subtitle: String(localized: "Individual Pro ($49 / $79 Lifetime) adds Commercial exemption & iCloud Sync."),
                    divider: false
                ) {
                    Button(String(localized: "Read Terms…")) {
                        NSWorkspace.shared.open(Self.commercialLicenseURL)
                    }
                    .buttonStyle(.specly(.secondary, size: .small))
                }
            }
        }
    }

    private var statusSubtitle: String {
        switch license.status {
        case .community:
            return String(localized: "Open-source edition. Upgrade to Pro for Commercial exemption & iCloud Sync.")
        case let .active(payload):
            return payload.tier == .lifetime
                ? String(localized: "Lifetime commercial license active.")
                : String(localized: "Commercial license active (ID \(payload.id)).")
        case let .updateRequiresRenewal(payload, _):
            let cutoff = payload.updatesUntil?.description ?? "previous release"
            return String(localized: "Updates window ended \(cutoff). Renew or keep using builds released through \(cutoff).")
        case .revoked:
            return String(localized: "This license key has been revoked.")
        case let .invalid(message):
            return message
        }
    }

    private func updatesSubtitle(for payload: LicensePayload) -> String {
        if payload.tier == .lifetime {
            return String(localized: "All future updates included forever.")
        }
        let cutoff = payload.updatesUntil?.description ?? "—"
        return String(localized: "Free updates through \(cutoff). Perpetual Fallback keeps builds up to that date forever.")
    }

    @ViewBuilder
    private var statusPill: some View {
        let (label, color): (String, Color) = switch license.status {
        case .community:
            (String(localized: "Community"), Palette.muted.color)
        case .active:
            (String(localized: "Active"), Palette.ok.color)
        case .updateRequiresRenewal:
            (String(localized: "Renewal Needed"), Palette.warn.color)
        case .revoked, .invalid:
            (String(localized: "Inactive"), Palette.bad.color)
        }
        Text(label)
            .font(Typo.captionStrong)
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func activateKey() {
        let result = license.activateAndRecordFeedback(rawKey: keyInput)
        if case .valid = result {
            keyInput = ""
        }
    }
}

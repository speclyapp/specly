import AppKit
import SpeclyCore
import SwiftUI

/// Settings > iCloud Sync tab: Layer 2 CloudKit Private DB sync (Individual Pro) + opt-in iCloud Keychain secrets.
struct SyncSettingsView: View {
    @Bindable private var settings = AppSettings.shared
    @Bindable private var license = LicenseManager.shared
    @Bindable private var sync = CloudSyncCoordinator.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            SettingsSection(
                String(localized: "iCloud Sync (CloudKit Private DB)"),
                footer: String(localized: "Syncs YAML collections, workspace settings, non-secret environments, and request history across your Macs via your Apple ID. Zero Specly servers or accounts.")
            ) {
                SettingsRow(
                    String(localized: "Enable iCloud Sync"),
                    subtitle: license.canUseICloudSync
                        ? String(localized: "Uses your personal iCloud Private Database (\(sync.provider.containerIdentifier)).")
                        : String(localized: "Requires Individual Pro ($49 / $79 Lifetime) or Team license.")
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { settings.iCloudSyncEnabled && license.canUseICloudSync },
                            set: { sync.setEnabled($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(!license.canUseICloudSync)
                }

                SettingsRow(
                    String(localized: "Status"),
                    subtitle: syncStatusSubtitle,
                    divider: false
                ) {
                    if license.canUseICloudSync {
                        Button(String(localized: "Sync Now")) {
                            sync.syncNow()
                        }
                        .buttonStyle(.specly(.secondary, size: .small))
                        .disabled(!settings.iCloudSyncEnabled)
                    } else {
                        Button(String(localized: "Activate License…")) {
                            SettingsWindowController.shared.open(tab: .license)
                        }
                        .buttonStyle(.specly(.primary, size: .small))
                    }
                }
            }

            if license.canUseICloudSync && settings.iCloudSyncEnabled {
                SettingsSection(
                    String(localized: "Synced Collections"),
                    footer: String(localized: "Synced collections also appear in the Welcome window and update live when edited on another Mac.")
                ) {
                    if sync.syncedCollections.isEmpty {
                        SettingsRow(
                            String(localized: "No synced collections yet"),
                            subtitle: String(localized: "Open or save a YAML collection folder on this Mac to sync it automatically."),
                            divider: false
                        ) {
                            EmptyView()
                        }
                    } else {
                        ForEach(Array(sync.syncedCollections.enumerated()), id: \.element.id) { index, item in
                            let reqLabel = item.requestCount == 1
                                ? String(localized: "1 request")
                                : String(localized: "\(item.requestCount) requests")
                            let envLabel = item.environmentCount == 1
                                ? String(localized: "1 environment")
                                : String(localized: "\(item.environmentCount) environments")
                            SettingsRow(
                                item.name,
                                subtitle: "\(reqLabel) · \(envLabel)",
                                divider: index < sync.syncedCollections.count - 1
                            ) {
                                Button(String(localized: "Open")) {
                                    (NSApp.delegate as? AppDelegate)?.openICloudCollection(id: item.id)
                                }
                                .buttonStyle(.specly(.secondary, size: .small))
                            }
                        }
                    }
                }
            }

            SettingsSection(
                String(localized: "Secrets Handling"),
                footer: String(localized: "By default, {{keychain.*}} secrets stay local to this Mac. Turning on iCloud Keychain sets kSecAttrSynchronizable = true on supported signed builds.")
            ) {
                SettingsRow(
                    String(localized: "Sync secrets via iCloud Keychain"),
                    subtitle: sync.hasICloudKeychainEntitlement
                        ? String(localized: "Opt-in: synchronizes new secrets across Macs signed into the same Apple ID.")
                        : String(localized: "Opt-in (requires signed release build with Keychain Access Group entitlement)."),
                    divider: false
                ) {
                    Toggle("", isOn: $settings.iCloudSyncSecrets)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(!license.canUseICloudSync)
                }
            }

            SettingsSection(
                String(localized: "Storage Layers"),
                footer: String(localized: "Local + Plain YAML in Git (Layer 1) always works in Community and Pro with FSEvents live reload.")
            ) {
                SettingsRow(
                    String(localized: "Layer 1 · Local + Git YAML"),
                    subtitle: String(localized: "Active for all local collection folders.")
                ) {
                    Text(String(localized: "Included"))
                        .font(Typo.captionStrong)
                        .foregroundStyle(Palette.ok.color)
                }
                SettingsRow(
                    String(localized: "Layer 2 · iCloud Sync (CloudKit)"),
                    subtitle: String(localized: "Individual Pro · Automatic multi-Mac sync."),
                    divider: false
                ) {
                    Text(license.canUseICloudSync ? String(localized: "Unlocked") : String(localized: "Pro"))
                        .font(Typo.captionStrong)
                        .foregroundStyle(license.canUseICloudSync ? Palette.ok.color : Palette.muted.color)
                }
            }
        }
    }

    private var syncStatusSubtitle: String {
        if !license.canUseICloudSync {
            return String(localized: "Activate an Individual Pro or Team license in Settings › License to enable iCloud Sync.")
        }
        if !settings.iCloudSyncEnabled {
            return String(localized: "Off — collections stay local on disk.")
        }
        switch sync.syncState {
        case .idle:
            return String(localized: "Ready to sync.")
        case .syncing:
            return String(localized: "Syncing with iCloud Private Database…")
        case let .synced(date):
            return String(localized: "Last synced \(date.formatted(date: .omitted, time: .shortened)).")
        case .offline:
            return String(localized: "Offline — edits are cached locally and will sync when back online.")
        case let .unavailable(reason):
            return reason
        case let .failed(message):
            return message
        }
    }
}

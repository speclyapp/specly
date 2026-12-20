import AppKit
import SpeclyCore
import SpeclyScript
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    static let speclySaveResponse = Notification.Name("dev.specly.saveResponse")
    static let speclyOpenResponseDiff = Notification.Name("dev.specly.openResponseDiff")
}

/// Dedicated Console tab for `ResponsePane`: surfaces script `console.log`/`warn`/`error` output,
/// script errors, variable mutations, response captures, auth calls, and the HTTP exchange line.
struct ResponseConsoleView: View {
    enum Filter: Hashable {
        case all, scripts, issues
    }

    struct Entry: Identifiable {
        enum Kind {
            case http, auth, scriptLog(ScriptLogEntry.Level, Script.Listen), scriptError(Script.Listen), capture, variable
        }

        let id: String
        let kind: Kind
        let tag: String
        let phase: String?
        let message: String
        let tone: Tone
        let isScript: Bool
        let isIssue: Bool
    }

    let sample: ResponseDisplay
    var editScripts: (() -> Void)? = nil
    var onCopied: (() -> Void)? = nil

    @State private var filter: Filter = .all
    @State private var searchText = ""

    private var entries: [Entry] {
        var out: [Entry] = []

        // 1. Exchange summary line
        let requestLine = sample.requestHead.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        let statusTone: Tone = sample.statusCode < 300 ? .ok : (sample.statusCode < 500 ? .warn : .bad)
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(sample.sizeBytes), countStyle: .file)
        let statusPhrase = sample.statusText.isEmpty ? HTTPStatusText.phrase(sample.statusCode) : sample.statusText
        let summaryMessage = "\(requestLine.isEmpty ? "HTTP" : requestLine) → \(sample.statusCode) \(statusPhrase) · \(TimelinePhase.format(Double(sample.durationMs))) · \(sizeText)"
        out.append(Entry(
            id: "http-exchange",
            kind: .http,
            tag: "HTTP",
            phase: nil,
            message: summaryMessage,
            tone: statusTone,
            isScript: false,
            isIssue: sample.statusCode >= 400
        ))

        // 2. Auth exchanges
        for step in sample.authSteps {
            let tone: Tone = step.status < 300 ? .ok : (step.status < 500 ? .warn : .bad)
            out.append(Entry(
                id: "auth-\(step.id)",
                kind: .auth,
                tag: "AUTH",
                phase: nil,
                message: "\(step.title): \(step.method) \(step.url) → \(step.status)",
                tone: tone,
                isScript: false,
                isIssue: step.status >= 400
            ))
        }
        if sample.resent {
            out.append(Entry(
                id: "auth-resent",
                kind: .auth,
                tag: "AUTH",
                phase: nil,
                message: sample.stillUnauthorized
                    ? String(localized: "Got 401, refreshed credentials, and resent — still 401")
                    : String(localized: "Got 401, refreshed credentials, and resent once"),
                tone: sample.stillUnauthorized ? .bad : .warn,
                isScript: false,
                isIssue: true
            ))
        }

        // 3. Script errors
        if let err = sample.scriptSummary?.prerequestError {
            out.append(Entry(
                id: "script-err-pre",
                kind: .scriptError(.prerequest),
                tag: "ERROR",
                phase: "PRE",
                message: err,
                tone: .bad,
                isScript: true,
                isIssue: true
            ))
        }
        if let err = sample.scriptSummary?.testError {
            out.append(Entry(
                id: "script-err-post",
                kind: .scriptError(.test),
                tag: "ERROR",
                phase: "POST",
                message: err,
                tone: .bad,
                isScript: true,
                isIssue: true
            ))
        }

        // 4. Script console logs
        if let logs = sample.scriptSummary?.logs {
            for log in logs {
                let tone: Tone = switch log.level {
                case .log, .info: .neutral
                case .warn: .warn
                case .error: .bad
                }
                out.append(Entry(
                    id: "log-\(log.id)",
                    kind: .scriptLog(log.level, log.phase),
                    tag: log.level.rawValue.uppercased(),
                    phase: log.phase == .prerequest ? "PRE" : "POST",
                    message: log.message,
                    tone: tone,
                    isScript: true,
                    isIssue: log.level == .warn || log.level == .error
                ))
            }
        }

        // 5. Script variable changes (secrets already redacted in ScriptRunSummary)
        if let changes = sample.scriptSummary?.variableChanges {
            for change in changes {
                let valueText = change.displayValue ?? String(localized: "(unset)")
                out.append(Entry(
                    id: "var-\(change.id)",
                    kind: .variable,
                    tag: "VAR",
                    phase: change.phase == .prerequest ? "PRE" : "POST",
                    message: "\(change.displayKey) = \(valueText)",
                    tone: .neutral,
                    isScript: true,
                    isIssue: false
                ))
            }
        }

        // 6. Response captures
        for (index, line) in sample.captures.enumerated() {
            let valueText = line.shown.map { "\($0) (\(line.note))" } ?? line.note
            out.append(Entry(
                id: "capture-\(index)-\(line.id)",
                kind: .capture,
                tag: "CAPTURE",
                phase: nil,
                message: "\(line.name) ← \(valueText)",
                tone: line.ok ? .ok : .warn,
                isScript: false,
                isIssue: !line.ok
            ))
        }

        return out
    }

    private var filteredEntries: [Entry] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        return entries.filter { entry in
            switch filter {
            case .all: break
            case .scripts: if !entry.isScript { return false }
            case .issues: if !entry.isIssue { return false }
            }
            if !query.isEmpty {
                return "\(entry.tag) \(entry.phase ?? "") \(entry.message)".lowercased().contains(query)
            }
            return true
        }
    }

    private var scriptCount: Int { entries.filter(\.isScript).count }
    private var issueCount: Int { entries.filter(\.isIssue).count }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider().overlay(Palette.line.color)

            if filteredEntries.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(filteredEntries.enumerated()), id: \.element.id) { index, entry in
                            consoleRow(entry)
                            if index < filteredEntries.count - 1 {
                                Divider().overlay(Palette.line.color.opacity(0.65))
                            }
                        }
                    }
                    .padding(.vertical, Space.xs)
                }
                .background(Palette.codeBackground.color)
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: Space.s) {
            SpeclySegmented(selection: $filter, items: [
                .init(value: .all, title: String(localized: "All"), count: entries.count),
                .init(value: .scripts, title: String(localized: "Scripts"), count: scriptCount > 0 ? scriptCount : nil),
                .init(value: .issues, title: String(localized: "Issues"), count: issueCount > 0 ? issueCount : nil, tone: issueCount > 0 ? .warn : .neutral),
            ], compact: true)
            .fixedSize()

            Spacer(minLength: Space.s)

            SpeclyFilterField(
                text: $searchText,
                placeholder: "Filter console",
                symbol: "magnifyingglass",
                accessibilityLabel: "Filter console",
                font: Typo.caption
            )
            .frame(width: 156)

            CopyActionButton(
                symbol: "doc.on.doc",
                kind: .ghost,
                size: .small,
                helpText: String(localized: "Copy console output"),
                accessibilityLabel: String(localized: "Copy console output"),
                copiedAnnouncement: String(localized: "Copied console output")
            ) {
                let text = filteredEntries.map { entry in
                    let phasePrefix = entry.phase.map { "[\($0)] " } ?? ""
                    return "[\(entry.tag)] \(phasePrefix)\(entry.message)"
                }.joined(separator: "\n")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                onCopied?()
                return true
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.xs)
    }

    private func consoleRow(_ entry: Entry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            TagBadge(text: entry.tag, tone: entry.tone)
                .frame(minWidth: 54, alignment: .leading)
                .fixedSize()

            if let phase = entry.phase {
                Text(verbatim: phase)
                    .font(Typo.badge.monospaced())
                    .foregroundStyle(Palette.faint.color)
                    .fixedSize()
            }

            Text(verbatim: entry.message)
                .font(Typo.codeSmall)
                .foregroundStyle(entry.tone == .bad ? Palette.bad.color : (entry.tone == .warn ? Palette.warn.color : Palette.ink.color))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, 6)
    }

    private var emptyState: some View {
        VStack(spacing: Space.m) {
            Image(systemName: "terminal")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Palette.faint.color)
                .accessibilityHidden(true)
            Text(filter == .scripts ? String(localized: "No script console output for this response") : String(localized: "No matching console entries"))
                .font(Typo.callout)
                .foregroundStyle(Palette.muted.color)
            if filter == .scripts, let editScripts {
                Button("Open Scripts editor", action: editScripts)
                    .buttonStyle(.specly(.secondary, size: .small))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Badge count & tone for the Console tab in `ResponsePane`.
    static func tabBadge(for sample: ResponseDisplay) -> (count: Int?, tone: Tone) {
        let logCount = sample.scriptSummary?.logs.count ?? 0
        let hasErr = (sample.scriptSummary?.hasError ?? false) || (sample.scriptSummary?.logs.contains { $0.level == .error } ?? false)
        let hasWarn = sample.scriptSummary?.logs.contains { $0.level == .warn } ?? false
        let errorExtras = (sample.scriptSummary?.prerequestError != nil ? 1 : 0) + (sample.scriptSummary?.testError != nil ? 1 : 0)
        let total = logCount + errorExtras
        guard total > 0 else { return (nil, .neutral) }
        return (total, hasErr ? .bad : (hasWarn ? .warn : .neutral))
    }
}

/// Saves a response body to a user-chosen file via native `NSSavePanel`.
@MainActor
enum ResponseFileSaver {
    /// Opens an `NSSavePanel` and writes the exact response bytes. Returns the saved filename on success.
    @discardableResult
    static func save(sample: ResponseDisplay, suggestedBaseName: String) -> String? {
        let contentType = sample.headers.first { $0.0.lowercased() == "content-type" }?.1.lowercased() ?? ""
        let (ext, utType) = inferredFileType(contentType: contentType, body: sample.rawBody ?? sample.body)

        let panel = NSSavePanel()
        panel.title = String(localized: "Save Response")
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [utType, .data]
        panel.allowsOtherFileTypes = true
        panel.nameFieldStringValue = "\(sanitized(suggestedBaseName))-\(sample.statusCode).\(ext)"

        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        let data: Data
        if let rawData = sample.rawData {
            data = rawData
        } else if let rawText = sample.rawBody {
            data = Data(rawText.utf8)
        } else {
            data = Data(JSONDocument.strippingGhostLines(sample.body).utf8)
        }
        do {
            try data.write(to: url, options: .atomic)
            return url.lastPathComponent
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Could not save response")
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: String(localized: "OK"))
            alert.runModal()
            return nil
        }
    }

    private static func inferredFileType(contentType: String, body: String) -> (String, UTType) {
        if contentType.contains("json") { return ("json", .json) }
        if contentType.contains("xml") { return ("xml", .xml) }
        if contentType.contains("html") { return ("html", .html) }
        if contentType.contains("yaml") || contentType.contains("yml") { return ("yaml", .yaml) }
        if contentType.contains("csv") { return ("csv", .commaSeparatedText) }
        if contentType.contains("pdf") { return ("pdf", .pdf) }
        if contentType.contains("png") { return ("png", .png) }
        if contentType.contains("jpeg") || contentType.contains("jpg") { return ("jpg", .jpeg) }
        if contentType.contains("text/") { return ("txt", .plainText) }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") { return ("json", .json) }
        return ("txt", .plainText)
    }

    private static func sanitized(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: #"[^A-Za-z0-9._-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-._"))
        return cleaned.isEmpty ? "response" : String(cleaned.prefix(48))
    }
}

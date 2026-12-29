import AppKit
import SpeclyOpenAPI
import SwiftUI

/// Response pane: status line with mini timeline, tabs, the AppKit JSON viewer and the
/// spec-check strip.
struct ResponsePane: View {
    private enum SpecTabMode: Hashable {
        case check
        case contract
        case schema
    }

    @Bindable var model: AppModel
    var openDrift: () -> Void = {}
    @State private var specTabMode: SpecTabMode = .check
    @State private var ignoredFindingKeys: Set<String> = []
    @State private var showingDiffSheet = false

    private var liveSpecContext: (live: LiveAPI, operation: APIOperation)? {
        guard model.isLive, let live = model.live, live.hasSpec, let operation = model.currentOperation else {
            return nil
        }
        return (live, operation)
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.isWebSocketActive {
                WebSocketPaneView(
                    session: model.webSocketSession,
                    onExitWebSocket: nil
                )
            } else {
                switch model.response {
                case .idle:
                    idle
                case .sending:
                    sending
                case let .loaded(sample, document):
                    loaded(sample: sample, document: document)
                case let .streaming(session):
                    SSEStreamView(session: session)
                case let .large(document, large, seconds):
                    largeBody(document: document, large: large, seconds: seconds)
                case let .failed(code, message, url):
                    failed(code: code, message: message, url: url)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.pane.color)
        .onReceive(NotificationCenter.default.publisher(for: .demoTriggerCopyForAI)) { _ in
            guard case .loaded(let sample, _) = model.response else { return }
            if AICopyBridge.copyForAI(model: model, sample: sample) {
                model.reloadToasts.push(
                    String(localized: "Copied for AI"),
                    detail: String(localized: "Secrets redacted"),
                    symbol: "doc.on.doc",
                    tone: .ok,
                    key: "copy-for-ai"
                )
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .speclySaveResponse)) { _ in
            guard case .loaded(let sample, _) = model.response else { return }
            saveResponse(sample)
        }
        .onReceive(NotificationCenter.default.publisher(for: .speclyOpenResponseDiff)) { _ in
            if model.defaultDiffPair() != nil {
                showingDiffSheet = true
            }
        }
        .sheet(item: $model.saveVariable) { request in
            SaveVariableSheet(model: model, request: request, onClose: { model.saveVariable = nil }).speclyTheme()
        }
        .sheet(isPresented: $showingDiffSheet) {
            if let pair = model.defaultDiffPair() {
                ResponseDiffSheet(
                    snapshots: model.snapshotsForCurrentComparison,
                    pinnedBaselineID: model.pinnedBaselineForCurrentEndpoint?.id,
                    initialLeftID: pair.left.id,
                    initialRightID: pair.right.id,
                    onClose: { showingDiffSheet = false }
                )
                .speclyTheme()
            }
        }
        .onChange(of: model.selectedRequestID) { _, _ in
            specTabMode = .check
        }
    }

    // MARK: States

    @ViewBuilder
    private var idle: some View {
        if let context = liveSpecContext {
            let missing = model.currentDraft?.missingRequired.map(\.name) ?? []
            let disabledReason = missing.isEmpty
                ? nil
                : String(localized: "Fill in \(missing.joined(separator: ", ")) to send")
            SpecPreviewView(
                live: context.live,
                operation: context.operation,
                onSend: { model.send() },
                sendDisabledReason: disabledReason,
                onCopy: { label in
                    model.reloadToasts.push(label, symbol: "doc.on.doc", tone: .ok, key: "spec-preview-copy")
                }
            )
        } else {
            VStack(spacing: Space.m) {
                Image(systemName: "paperplane")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(Palette.faint.color)
                    .frame(width: 32, height: 32)
                    .accessibilityHidden(true)
                Text("No response yet").foregroundStyle(Palette.muted.color)
                if model.isLive, let missing = model.currentDraft?.missingRequired.map(\.name), !missing.isEmpty {
                    // Send is blocked: say why instead of offering a shortcut that does nothing.
                    Text("Fill in \(missing.joined(separator: ", ")) to send")
                        .font(Typo.callout)
                        .foregroundStyle(Palette.faint.color)
                } else if model.isLive, model.currentDraft != nil {
                    HStack(spacing: Space.xs) {
                        Text("Press")
                        Keycaps(keys: ["⌘", "↩"])
                        Text("to send")
                    }
                    .font(Typo.callout)
                    .foregroundStyle(Palette.faint.color)
                }
            }
            .font(Typo.body)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var sending: some View {
        if let url = model.awaitingBrowser {
            // OAuth 2 authorization code: the sign-in continues in the browser.
            VStack(spacing: Space.m) {
                Image(systemName: "person.badge.key")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(Theme.shared.accent.base.color)
                    .accessibilityHidden(true)
                Text("Finish signing in in your browser").font(Typo.heading)
                Text(verbatim: url.host ?? url.absoluteString).font(Typo.codeSmall).foregroundStyle(Palette.faint.color)
                HStack(spacing: Space.s) {
                    Button("Open again") { NSWorkspace.shared.open(url) }
                        .buttonStyle(.specly(.secondary, size: .small))
                    Button("Cancel") { model.cancelSend() }
                        .buttonStyle(.specly(.secondary, size: .small))
                        .keyboardShortcut(.cancelAction)
                }
                Text("Specly waits up to 5 minutes for the browser to come back.")
                    .font(Typo.caption).foregroundStyle(Palette.muted.color)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let progress = model.uploadProgress, progress.total.map({ $0 > 0 }) ?? (progress.sent > 0) {
            UploadProgressView(sent: progress.sent, total: progress.total, host: host, cancel: { model.cancelSend() })
        } else {
            VStack(spacing: Space.m) {
                ProgressView().controlSize(.regular)
                Text("Sending to \(host)…")
                    .font(Typo.callout)
                    .foregroundStyle(Palette.muted.color)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var host: String {
        model.isLive ? (URL(string: model.baseURL)?.host ?? model.baseURL) : MockData.serverURL
    }

    private func failed(code: String, message: String, url: String) -> some View {
        TransportFailureView(code: code, message: message, url: url, title: failureTitle(code), sendAgain: { model.send() })
    }

    private func failureTitle(_ code: String) -> LocalizedStringKey {
        switch code {
        case "cancelled": "Request stopped"
        case "auth.missing": "Credentials missing"
        case "bodyFileChanged": "Upload stopped"
        case "bodyFile", "bodyFileMissing", "bodyFileIsDirectory", "bodyFileUnreadable": "File not sent"
        default: code.hasPrefix("auth.") ? "Sign-in failed" : "No response received"
        }
    }

    private func loaded(sample: ResponseDisplay, document: JSONDocument) -> some View {
        VStack(spacing: 0) {
            ResponseHeader(
                sample: sample,
                openTimeline: { withMotion(Motion.fast) { model.responseTab = .timeline } },
                openTests: { withMotion(Motion.fast) { model.responseTab = .tests } },
                canCompare: model.canCompareCurrentResponse,
                isPinnedBaseline: model.isCurrentResponsePinnedAsBaseline,
                openCompare: {
                    showingDiffSheet = true
                },
                togglePinBaseline: model.currentResponseSnapshot != nil ? {
                    let pinned = model.togglePinCurrentResponseAsBaseline()
                    model.reloadToasts.push(
                        pinned ? String(localized: "Pinned as baseline") : String(localized: "Baseline unpinned"),
                        detail: pinned ? String(localized: "Switch environment or send again to compare") : nil,
                        symbol: pinned ? "pin.fill" : "pin.slash",
                        tone: pinned ? .ok : .neutral,
                        key: "pin-baseline"
                    )
                } : nil,
                copyForAI: {
                    let copied = AICopyBridge.copyForAI(model: model, sample: sample)
                    if copied {
                        model.reloadToasts.push(
                            String(localized: "Copied for AI"),
                            detail: String(localized: "Secrets redacted"),
                            symbol: "doc.on.doc",
                            tone: .ok,
                            key: "copy-for-ai"
                        )
                    }
                    return copied
                }
            )
            // The verdict sits right above the body whose lines it marks, not at the far end
            // of the pane.
            let findingKey = "\(model.selectedRequestID)|\(sample.statusCode)|\(sample.issues.map(\.message).joined(separator: ";"))"
            SpecCheckStrip(
                sample: sample,
                openSpec: {
                    withMotion(Motion.fast) {
                        specTabMode = .contract
                        model.responseTab = .spec
                    }
                },
                ignoreFindings: {
                    withMotion(Motion.fast) {
                        _ = ignoredFindingKeys.insert(findingKey)
                    }
                    model.reloadToasts.push(
                        String(localized: "Findings ignored"),
                        detail: String(localized: "Click Show anytime to restore"),
                        symbol: "eye.slash",
                        tone: .neutral,
                        key: "spec-ignore"
                    )
                },
                restoreFindings: {
                    withMotion(Motion.fast) {
                        _ = ignoredFindingKeys.remove(findingKey)
                    }
                },
                isIgnored: ignoredFindingKeys.contains(findingKey),
                onCopy: {
                    model.reloadToasts.push(
                        String(localized: "Copied spec findings"),
                        symbol: "doc.on.clipboard",
                        tone: .ok,
                        key: "spec-copy"
                    )
                },
                openDrift: openDrift
            )
            .padding(.horizontal, Space.m)
            .padding(.bottom, Space.s)
            .transition(.opacity)
            tabs(sample: sample)
            Divider().overlay(Palette.line.color)
            Group {
                switch model.responseTab {
                case .body:
                    ResponseBodyView(source: document, raw: sample.rawBody, rawData: sample.rawData,
                                     contentType: sample.contentTypeHeader, notes: sample.pointerNotes,
                                     revealLine: firstAnnotatedLine(document),
                                     saveAsVariable: model.isLive && model.authStore != nil ? { pointer in
                                         model.saveVariable = SaveVariableRequest(pointer: pointer, body: sample.rawBody ?? sample.body)
                                     } : nil)
                case .headers:
                    HeadersList(headers: sample.headers)
                case .timeline:
                    ScrollView { TimelineDetail(phases: sample.timeline, requestHead: sample.requestHead, connection: sample.connection, compact: true,
                                                  authSteps: sample.authSteps, resent: sample.resent, stillUnauthorized: sample.stillUnauthorized,
                                                  captures: sample.captures).padding(Space.l) }
                case .console:
                    ResponseConsoleView(
                        sample: sample,
                        editScripts: model.isLive && model.authStore != nil ? {
                            withMotion(Motion.fast) { model.requestTab = .tests }
                        } : nil,
                        onCopied: {
                            model.reloadToasts.push(
                                String(localized: "Copied console output"),
                                symbol: "doc.on.doc",
                                tone: .ok,
                                key: "copy-console"
                            )
                        }
                    )
                case .spec:
                    specTabContent(sample: sample)
                case .tests:
                    ScriptResultsView(
                        summary: sample.scriptSummary,
                        editScripts: model.isLive && model.authStore != nil ? {
                            withMotion(Motion.fast) { model.requestTab = .tests }
                        } : nil
                    )
                }
            }
            .frame(maxHeight: .infinity)
            .clipped()
        }
    }

    @ViewBuilder
    private func specTabContent(sample: ResponseDisplay) -> some View {
        let issueCount = sample.issues.isEmpty ? nil : (sample.totalIssueCount ?? sample.issues.count)
        let issueTone: Tone = sample.issues.isEmpty ? .neutral : (sample.hasWarningsOnly ? .warn : .bad)
        let hasContract = liveSpecContext != nil
        let schemaCount: Int? = model.hasCustomSchemaForSelectedRequest ? 1 : nil

        VStack(spacing: 0) {
            HStack(spacing: Space.s) {
                SpeclySegmented(selection: $specTabMode, items: [
                    .init(value: .check, title: String(localized: "Check"), count: issueCount, tone: issueTone),
                ] + (hasContract ? [
                    .init(value: .contract, title: String(localized: "Contract")),
                ] : []) + [
                    .init(value: .schema, title: String(localized: "Schema"), count: schemaCount, tone: schemaCount != nil ? .ok : .neutral),
                ], compact: true)
                .fixedSize()
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)
            Divider().overlay(Palette.line.color)

            switch specTabMode {
            case .check:
                if hasContract || model.hasCustomSchemaForSelectedRequest {
                    LiveSpecCheckView(
                        sample: sample,
                        openContract: {
                            withMotion(Motion.fast) {
                                specTabMode = hasContract ? .contract : .schema
                            }
                        }
                    )
                } else if !model.isLive {
                    DriftView(compact: true)
                } else {
                    VStack(spacing: Space.m) {
                        Image(systemName: "checkmark.shield")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(Palette.faint.color)
                            .accessibilityHidden(true)
                        Text("No OpenAPI spec attached to this request")
                            .font(Typo.callout)
                            .foregroundStyle(Palette.muted.color)
                        Button("Add JSON Schema") {
                            withMotion(Motion.fast) { specTabMode = .schema }
                        }
                        .buttonStyle(.specly(.secondary, size: .small))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .contract:
                if let context = liveSpecContext {
                    SpecPreviewView(
                        live: context.live,
                        operation: context.operation,
                        onCopy: { label in
                            model.reloadToasts.push(label, symbol: "doc.on.doc", tone: .ok, key: "spec-preview-copy")
                        }
                    )
                }
            case .schema:
                ScrollView {
                    RequestSchemaEditorView(
                        model: model,
                        onValidated: {
                            withMotion(Motion.fast) { specTabMode = .check }
                        },
                        onToast: { title, tone in
                            model.reloadToasts.push(title, symbol: "checkmark.shield", tone: tone, key: "spec-schema")
                        }
                    )
                    .padding(Space.m)
                }
            }
        }
    }

    private func tabs(sample: ResponseDisplay) -> some View {
        let specCount: Int? = sample.issues.isEmpty ? nil : (sample.totalIssueCount ?? sample.issues.count)
        let specTone: Tone = sample.issues.isEmpty ? .neutral : (sample.hasWarningsOnly ? .warn : .bad)
        let consoleBadge = ResponseConsoleView.tabBadge(for: sample)
        let showsTestsTab = sample.scriptSummary?.hasOutput == true || (model.isLive && !model.currentScripts.isEmpty)
        let testsCount = sample.scriptSummary?.tabBadgeCount
        let testsTone = sample.scriptSummary?.pillTone ?? .neutral

        let picker = SpeclySegmented(selection: $model.responseTab, items: [
                .init(value: .body, title: String(localized: "Body")),
                .init(value: .headers, title: String(localized: "Headers"), count: sample.headers.count),
                .init(value: .timeline, title: String(localized: "Timeline")),
                .init(value: .console, title: String(localized: "Console"), count: consoleBadge.count, tone: consoleBadge.tone),
                .init(value: .spec, title: String(localized: "Spec"), count: specCount, tone: specTone),
            ] + (showsTestsTab ? [
                .init(value: .tests, title: String(localized: "Tests"), count: testsCount, tone: testsTone),
            ] : []))

        return HStack(spacing: Space.xs) {
            // Too many tabs for the pane: they scroll, with the selected one in view, and Save and Copy stay.
            ViewThatFits(in: .horizontal) {
                picker.fixedSize()
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) { picker.fixedSize() }
                        .mask {
                            HStack(spacing: 0) {
                                Color.black
                                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: Space.l)
                            }
                        }
                        .onAppear { proxy.scrollTo(model.responseTab) }
                        .onChange(of: model.responseTab) { _, tab in withMotion(Motion.fast) { proxy.scrollTo(tab) } }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ActionMorphButton(
                title: String(localized: "Save"),
                doneTitle: String(localized: "Saved"),
                systemImage: "square.and.arrow.down",
                kind: .ghost,
                size: .small,
                helpText: String(localized: "Save response body to file (⇧⌘S)")
            ) {
                saveResponse(sample)
            }
            .accessibilityLabel(String(localized: "Save response to file"))
            CopyActionButton(
                symbol: "doc.on.doc",
                kind: .ghost,
                size: .small,
                helpText: String(localized: "Copy body (without the missing-field notes)"),
                accessibilityLabel: String(localized: "Copy body"),
                copiedAnnouncement: String(localized: "Copied response body")
            ) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(JSONDocument.strippingGhostLines(sample.body), forType: .string)
                model.reloadToasts.push(String(localized: "Copied response body"), symbol: "doc.on.doc", tone: .ok, key: "copy-body")
                return true
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.bottom, Space.s)
    }

    @discardableResult
    private func saveResponse(_ sample: ResponseDisplay) -> Bool {
        let baseName = model.selectedRequest?.path ?? model.selectedRequestID
        if let filename = ResponseFileSaver.save(sample: sample, suggestedBaseName: baseName) {
            model.reloadToasts.push(
                String(localized: "Saved response"),
                detail: filename,
                symbol: "square.and.arrow.down",
                tone: .ok,
                key: "save-response"
            )
            return true
        }
        return false
    }

    private func largeBody(document: JSONDocument, large: LargeJSON.Result, seconds: Double) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.m) {
                StatusPill(tone: .ok, text: "200 OK", showsDot: false, monospacedDigits: true)
                Text(ByteCountFormatter.string(fromByteCount: Int64(document.text.utf8.count), countStyle: .file))
                    .font(Typo.digits(12))
                Text("\(document.lineCount.formatted()) lines · \(large.userCount.formatted()) users")
                    .font(Typo.digits(12))
                    .foregroundStyle(Palette.muted.color)
                Spacer()
                Text(verbatim: String(format: String(localized: "build + colour %.2f s · tokenize %.2f s"), seconds, document.tokenizeSeconds))
                    .font(Typo.digits(11))
                    .foregroundStyle(Palette.faint.color)
            }
            .padding(Space.m)
            Divider().overlay(Palette.line.color)
            ResponseBodyView(source: document, raw: nil, revealLine: large.annotations.first.map { max(0, $0.line - 4) })
            HStack(spacing: Space.s) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text("\(large.annotations.count) spec mismatches in \(large.userCount.formatted()) users · id is a string")
                Spacer()
            }
            .font(Typo.callout.weight(.medium))
            .foregroundStyle(Palette.bad.color)
            .padding(Space.m)
            .background(Palette.badSoft.color)
        }
    }
}

/// Status, time, size and the mini timeline bar.
extension ResponsePane {
    /// Scroll to the first mismatch when it is below the first screen.
    func firstAnnotatedLine(_ document: JSONDocument) -> Int? {
        guard let line = document.annotations.keys.min(), line > 30 else { return nil }
        return max(0, line - 6)
    }
}

struct ResponseHeader: View {
    let sample: ResponseDisplay
    var openTimeline: () -> Void = {}
    var openTests: () -> Void = {}
    var canCompare: Bool = false
    var isPinnedBaseline: Bool = false
    var openCompare: (() -> Void)? = nil
    var togglePinBaseline: (() -> Void)? = nil
    var copyForAI: (() -> Bool)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var findingsCount: Int {
        sample.totalIssueCount ?? sample.issues.count
    }

    /// One line at any width: when the row does not fit, the HTTP version goes first, then the
    /// timing bar, the size, the button titles, and last the buttons move into a menu. Every item
    /// keeps its own text on one line.
    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(version: true, timing: true, size: true)
            row(version: false, timing: true, size: true)
            row(version: false, timing: false, size: true)
            row(version: false, timing: false, size: false)
            row(version: false, timing: false, size: true, titles: false)
            row(version: false, timing: false, size: false, titles: false)
            compactRow
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(Typo.digits(12))
        .labelStyle(CompactLabelStyle())
        .padding(Space.m)
    }

    private var statusLine: String {
        "\(sample.statusCode) \(sample.statusText.isEmpty ? HTTPStatusText.phrase(sample.statusCode) : sample.statusText)"
    }

    private func statusPill(_ text: String) -> some View {
        StatusPill(tone: sample.statusCode < 300 ? .ok : sample.statusCode < 500 ? .warn : .bad,
                   text: text, showsDot: false, monospacedDigits: true)
            .fixedSize()
            .valueFlash(trigger: "\(sample.statusCode)-\(sample.durationMs)-\(sample.sizeBytes)")
    }

    private var latency: some View {
        RollingMetricReadout(
            symbol: "clock",
            valueText: TimelinePhase.format(Double(sample.durationMs)),
            numericValue: Double(sample.durationMs),
            minWidth: 60,
            accessibilityTitle: String(localized: "Latency")
        )
    }

    /// The narrowest pane: the code without its phrase, the latency and every action in one menu. What is
    /// left out is on the strip and the tabs below.
    private var compactRow: some View {
        HStack(spacing: Space.s) {
            statusPill(String(sample.statusCode)).help(statusLine)
            latency
            Spacer(minLength: 0)
            Menu {
                if let copyForAI {
                    Button(String(localized: "Copy for AI")) { _ = copyForAI() }
                }
                if canCompare, let openCompare {
                    Button(String(localized: "Compare…"), action: openCompare)
                }
                if let togglePinBaseline {
                    Button(isPinnedBaseline ? String(localized: "Unpin baseline") : String(localized: "Pin as baseline"),
                           action: togglePinBaseline)
                }
                Divider()
                Button(String(localized: "Show Timeline"), action: openTimeline)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(String(localized: "More response actions"))
            .accessibilityLabel(String(localized: "More response actions"))
        }
    }

    private func row(version: Bool, timing: Bool, size: Bool, titles: Bool = true) -> some View {
        HStack(spacing: Space.m) {
            statusPill(statusLine)
            // Rolling numeric latency & size odometers (Zero-CLS, monospaced digits).
            latency
            if size {
                RollingMetricReadout(
                    symbol: "arrow.down.doc",
                    valueText: ByteCountFormatter.string(fromByteCount: Int64(sample.sizeBytes), countStyle: .file),
                    numericValue: Double(sample.sizeBytes),
                    minWidth: 66,
                    accessibilityTitle: String(localized: "Size")
                )
            }
            if findingsCount > 0 {
                let tone: Tone = sample.hasWarningsOnly ? .warn : .bad
                HStack(spacing: Space.xs) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(tone.foreground)
                        .frame(width: 10, height: 10)
                        .accessibilityHidden(true)
                    Text(verbatim: "\(findingsCount)")
                        .font(Typo.digits(12, weight: .semibold))
                        .foregroundStyle(tone.foreground)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .motion(Motion.slow, value: findingsCount)
                        .oneLine()
                }
                .padding(.horizontal, Space.xs + Space.xxs)
                .frame(minHeight: 20)
                .background(tone.soft, in: RoundedRectangle(cornerRadius: Radius.xs, style: .continuous))
                .help(String(localized: "\(findingsCount) spec findings"))
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(localized: "\(findingsCount) spec findings"))
            }
            if let scriptSummary = sample.scriptSummary, scriptSummary.totalTests > 0 || scriptSummary.hasError {
                Button(action: openTests) {
                    StatusPill(
                        tone: scriptSummary.pillTone,
                        text: scriptSummary.pillText,
                        systemImage: scriptSummary.pillTone == .ok ? "checkmark" : "xmark",
                        showsDot: false,
                        monospacedDigits: true
                    )
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .help(String(localized: "Click to view script test results"))
            }
            if version {
                Text(sample.httpVersion).foregroundStyle(Palette.muted.color).oneLine()
            }
            if sample.resent || !sample.authSteps.isEmpty {
                // Sign-in happened for this send; the Timeline tab has the calls.
                Button(action: openTimeline) {
                    Label(sample.stillUnauthorized ? String(localized: "Still 401 after signing in again")
                          : sample.resent ? String(localized: "Resent after 401") : String(localized: "Signed in"),
                          systemImage: sample.stillUnauthorized ? "exclamationmark.triangle" : sample.resent ? "arrow.clockwise" : "key")
                        .foregroundStyle(sample.resent ? Palette.warn.color : Palette.muted.color)
                        .oneLine()
                }
                .buttonStyle(.plain)
                .help(sample.authSteps.map { "\($0.title): \($0.method) \($0.url) → \($0.status)" }.joined(separator: "\n")
                      + (sample.resent ? "\n" + String(localized: "Got 401, renewed the token, resent once") : ""))
            }
            Spacer(minLength: 0)
            if timing {
                // Labelled, with the phase durations in the tooltip; a click opens the Timeline tab.
                Button(action: openTimeline) {
                    HStack(spacing: Space.xs) {
                        Text("Timing").font(Typo.caption).foregroundStyle(Palette.muted.color).oneLine()
                        MiniTimeline(phases: sample.timeline)
                            .frame(width: 120, height: 6)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(MiniTimeline.summary(sample.timeline) + "\n" + String(localized: "Click to open the Timeline tab"))
                .accessibilityLabel(String(localized: "Timing: ") + MiniTimeline.summary(sample.timeline))
                .accessibilityHint("Opens the Timeline tab")
            }
            if canCompare, let openCompare {
                HStack(spacing: Space.xs) {
                    if let togglePinBaseline {
                        Button(action: togglePinBaseline) {
                            Image(systemName: isPinnedBaseline ? "pin.fill" : "pin")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(isPinnedBaseline ? Theme.shared.accent.base.color : Palette.muted.color)
                        }
                        .buttonStyle(.specly(.secondary, size: .small))
                        .help(isPinnedBaseline
                              ? String(localized: "Pinned as baseline for comparison (click to unpin)")
                              : String(localized: "Pin this response as baseline for comparison"))
                        .accessibilityLabel(isPinnedBaseline
                                            ? String(localized: "Unpin baseline")
                                            : String(localized: "Pin as baseline"))
                    }
                    Button(action: openCompare) {
                        actionLabel(String(localized: "Compare…"), systemImage: "arrow.left.arrow.right", titles: titles)
                    }
                    .buttonStyle(.specly(.secondary, size: .small))
                    .accessibilityLabel(String(localized: "Compare…"))
                    .help(String(localized: "Compare this response against baseline or previous runs"))
                }
            } else if let togglePinBaseline {
                Button(action: togglePinBaseline) {
                    actionLabel(
                        isPinnedBaseline ? String(localized: "Pinned") : String(localized: "Pin Baseline"),
                        systemImage: isPinnedBaseline ? "pin.fill" : "pin",
                        titles: titles
                    )
                    .foregroundStyle(isPinnedBaseline ? Theme.shared.accent.base.color : Palette.ink.color)
                }
                .buttonStyle(.specly(.secondary, size: .small))
                .accessibilityLabel(isPinnedBaseline ? String(localized: "Unpin baseline") : String(localized: "Pin as baseline"))
                .help(isPinnedBaseline
                      ? String(localized: "Pinned as baseline. Send another request to compare.")
                      : String(localized: "Pin this response as baseline to compare with the next send"))
            }
            if let copyForAI {
                CopyActionButton(
                    title: titles ? String(localized: "Copy for AI") : nil,
                    copiedTitle: String(localized: "Copied"),
                    symbol: "doc.on.doc",
                    kind: .secondary,
                    size: .small,
                    helpText: String(localized: "Copy Markdown bug report for AI coding agents (secrets redacted)"),
                    accessibilityLabel: String(localized: "Copy for AI"),
                    copiedAnnouncement: String(localized: "Copied bug report for AI"),
                    action: copyForAI
                )
            }
        }
    }
}

extension ResponseHeader {
    /// A button's icon and title, or the icon alone when the row is short of room.
    @ViewBuilder
    private func actionLabel(_ title: String, systemImage: String, titles: Bool) -> some View {
        if titles {
            Label(title, systemImage: systemImage).oneLine()
        } else {
            Image(systemName: systemImage).font(.system(size: 11, weight: .medium))
        }
    }
}

private extension View {
    /// Never wraps: one line at its ideal width.
    func oneLine() -> some View { lineLimit(1).fixedSize() }
}

/// Icon + text with a tight gap.
struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.foregroundStyle(Palette.faint.color).font(.system(size: 10))
            configuration.title
        }
    }
}

/// Stacked phase bar.
struct MiniTimeline: View {
    let phases: [TimelinePhase]

    var body: some View {
        let total = max(1, phases.reduce(0.0) { $0 + $1.ms })
        GeometryReader { proxy in
            HStack(spacing: 1) {
                ForEach(phases.filter { $0.ms > 0 }) { phase in
                    phase.color.frame(width: max(2, proxy.size.width * phase.ms / total))
                }
            }
            .clipShape(Capsule())
        }
        .accessibilityHidden(true)
    }

    /// `DNS lookup 4 ms · TCP connect 279 ms · ...`
    static func summary(_ phases: [TimelinePhase]) -> String {
        phases.map { "\($0.title) \($0.msText)" }.joined(separator: " · ")
    }
}

/// Response headers as a two-column list.
struct HeadersList: View {
    let headers: [(String, String)]

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(headers.enumerated()), id: \.offset) { index, header in
                    HStack(alignment: .firstTextBaseline) {
                        Text(header.0).font(Typo.codeSmall.weight(.medium)).foregroundStyle(Palette.jsonKey.color)
                            .frame(width: 150, alignment: .leading)
                        Text(header.1).font(Typo.codeSmall).textSelection(.enabled)
                        Spacer()
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, 6)
                    .background(index.isMultiple(of: 2) ? Color.clear : Palette.codeBackground.color)
                }
            }
            .padding(.vertical, Space.s)
        }
    }
}

/// While a request body is uploading: bytes and percent, a determinate bar, and Cancel.
/// The bar follows the transport's events (at most every 50 ms or 1%); no added animation.
struct UploadProgressView: View {
    let sent: Int64
    let total: Int64?
    let host: String
    let cancel: () -> Void

    private var fraction: Double? {
        guard let total, total > 0 else { return nil }
        return min(1, Double(sent) / Double(total))
    }

    var body: some View {
        VStack(spacing: Space.m) {
            Image(systemName: "arrow.up.circle")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Palette.faint.color)
                .accessibilityHidden(true)
            Text("Uploading to \(host)")
                .font(Typo.heading)
            VStack(spacing: Space.xs) {
                if let fraction {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                HStack {
                    Text(verbatim: total.map { "\(sent.fileSizeText) / \($0.fileSizeText)" } ?? sent.fileSizeText)
                    Spacer()
                    if let fraction {
                        Text(verbatim: "\(Int((fraction * 100).rounded(.down)))%")
                    }
                }
                .font(Typo.digits(11))
                .foregroundStyle(Palette.muted.color)
            }
            .frame(maxWidth: 280)
            // ⌘. (Request menu) cancels too.
            Button("Cancel upload", action: cancel)
                .buttonStyle(.specly(.secondary, size: .small))
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Uploading"))
        .accessibilityValue(fraction.map { "\(Int($0 * 100)) %" } ?? sent.fileSizeText)
    }
}

/// A failed send: the cause and one action in a short line; the raw transport text behind "Details".
private struct TransportFailureView: View {
    let code: String
    let message: String
    let url: String
    let title: LocalizedStringKey
    var sendAgain: () -> Void
    @State private var showsDetails = false

    var body: some View {
        let raw = TransportFailureCopy.showsRawMessage(code)
        let summary = TransportFailureCopy.summary(code: code, url: url)
        VStack(spacing: Space.m) {
            Image(systemName: "bolt.horizontal.circle.fill")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(Palette.bad.color)
                .accessibilityHidden(true)
            Text(title)
                .font(Typo.heading)
            if raw {
                Text(message).font(Typo.callout).foregroundStyle(Palette.muted.color).lineLimit(3)
                    .multilineTextAlignment(.center)
            } else {
                VStack(spacing: Space.xs) {
                    Text(verbatim: summary.cause).font(Typo.body.weight(.medium)).foregroundStyle(Palette.ink.color)
                    Text(verbatim: summary.action).font(Typo.callout).foregroundStyle(Palette.muted.color)
                }
                .multilineTextAlignment(.center)
            }
            Text(url).font(Typo.codeSmall).foregroundStyle(Palette.faint.color).lineLimit(1).truncationMode(.middle)
            Button("Send again", action: sendAgain)
                .buttonStyle(.specly(.secondary, size: .small))
            if !raw {
                Button {
                    withMotion(Motion.fast) { showsDetails.toggle() }
                } label: {
                    HStack(spacing: Space.xs) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(showsDetails ? 90 : 0))
                        Text("Details")
                    }
                    .font(Typo.caption.weight(.medium))
                    .foregroundStyle(Palette.muted.color)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showsDetails ? String(localized: "Hide details") : String(localized: "Show details"))
                if showsDetails {
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                        Text(verbatim: code).font(Typo.codeSmall.weight(.semibold))
                            .foregroundStyle(Palette.bad.color)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Palette.badSoft.color, in: RoundedRectangle(cornerRadius: Radius.xs, style: .continuous))
                        Text(verbatim: message).font(Typo.codeSmall).foregroundStyle(Palette.muted.color)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(Space.m)
                    .frame(maxWidth: 480, alignment: .leading)
                    .speclyCard()
                }
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

/// Live-mode validation breakdown inside the `Spec` tab (`Check` mode), paired with the
/// `Contract` switch so users can compare findings against the OpenAPI schema anytime.
private struct LiveSpecCheckView: View {
    let sample: ResponseDisplay
    let openContract: () -> Void

    private var total: Int { sample.totalIssueCount ?? sample.issues.count }

    private var tone: Tone {
        SpecCheckStrip.tone(ok: sample.issues.isEmpty, warningsOnly: sample.hasWarningsOnly, status: sample.statusCode)
    }

    private var verdictTitle: String {
        if sample.issues.isEmpty {
            if sample.notInSpec { return String(localized: "Not checked: this request is not in the spec") }
            if sample.statusCode >= 400 { return String(localized: "\(sample.statusCode) is documented in the spec") }
            return sample.unchecked
                ? String(localized: "Status matches spec · no body schema to check")
                : String(localized: "Matches spec")
        }
        if sample.hasWarningsOnly && total == sample.issues.count {
            return String(localized: "\(total) warnings")
        }
        return String(localized: "\(total) spec mismatches")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                HStack(alignment: .center, spacing: Space.s) {
                    Image(systemName: sample.issues.isEmpty && sample.statusCode < 400 ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(tone.foreground)
                        .frame(width: 14, height: 14)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(verbatim: verdictTitle)
                            .font(Typo.heading)
                            .foregroundStyle(tone.foreground)
                        if !sample.checkedAgainst.isEmpty {
                            Text(verbatim: sample.checkedAgainst)
                                .font(Typo.codeSmall)
                                .foregroundStyle(Palette.muted.color)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: Space.s)
                    Button("View Contract", action: openContract)
                        .buttonStyle(.specly(.secondary, size: .small))
                        .fixedSize()
                }
                .padding(Space.m)
                .speclyCard(fill: tone.soft, stroke: tone.foreground.opacity(0.25))

                if !sample.issues.isEmpty {
                    VStack(alignment: .leading, spacing: Space.s) {
                        HStack(spacing: Space.s) {
                            SectionLabel(text: String(localized: "Findings"))
                            Text(verbatim: "\(total)")
                                .font(Typo.digits(11, weight: .medium))
                                .foregroundStyle(Palette.faint.color)
                            Spacer()
                        }

                        VStack(spacing: 0) {
                            ForEach(Array(sample.issues.enumerated()), id: \.element.id) { index, issue in
                                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                                    TagBadge(
                                        text: issue.kind == .warning
                                            ? String(localized: "WARNING")
                                            : String(localized: "MISMATCH"),
                                        tone: issue.kind == .warning ? .warn : .bad
                                    )
                                    .fixedSize()
                                    VStack(alignment: .leading, spacing: Space.xxs) {
                                        Text(verbatim: issue.field)
                                            .font(Typo.codeSmall.weight(.semibold))
                                            .foregroundStyle(Palette.ink.color)
                                            .textSelection(.enabled)
                                        Text(verbatim: issue.message)
                                            .font(Typo.callout)
                                            .foregroundStyle(Palette.muted.color)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, Space.m)
                                .padding(.vertical, Space.s + Space.xxs)

                                if index < sample.issues.count - 1 {
                                    Divider().overlay(Palette.line.color)
                                }
                            }

                            if total > sample.issues.count {
                                Divider().overlay(Palette.line.color)
                                Text("and \(total - sample.issues.count) more, marked in the body")
                                    .font(Typo.caption)
                                    .foregroundStyle(Palette.muted.color)
                                    .padding(.horizontal, Space.m)
                                    .padding(.vertical, Space.s)
                            }
                        }
                        .speclyCard()
                    }
                }
            }
            .padding(Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

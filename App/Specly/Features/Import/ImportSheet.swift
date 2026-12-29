import AppKit
import SpeclyCore
import SpeclyImport
import SpeclyOpenAPI
import SwiftUI
import UniformTypeIdentifiers

/// File > Import (⇧⌘I): a Postman collection, a Paw document, an OpenAPI file or a cURL command. The import report (what maps, what changes, what
/// is dropped, which values look like secrets) is shown before anything is written.
struct ImportSheet: View {
    @Bindable var model: AppModel
    var initialKind: Kind = .postman
    var onOpenCollection: (URL) throws -> Void = { _ in }
    var onClose: () -> Void = {}

    enum Kind: Hashable { case postman, paw, openAPI, curl, postmanGuide }

    @State private var kind: Kind = .postman
    @State private var curlText = ""
    @State private var postman: ImportResult?
    @State private var postmanURL: URL?
    @State private var postmanEnvironmentURLs: [URL] = []
    @State private var postmanName = ""
    @State private var extractBaseURL = true
    @State private var paw: ImportResult?
    @State private var pawName = ""
    @State private var dropTargeted = false
    @State private var openAPIBuild: OpenAPICollectionBuilder.BuildResult?
    @State private var openAPISourceURL: URL?
    @State private var openAPISourceData: Data?
    @State private var openAPIName = ""
    @State private var curl: CurlImportResult?
    @State private var error: String?
    @State private var done: String?
    /// Coming from Postman, after the first Postman import (`--show-import postman-guide` for checks).
    @State private var guide = false
    @State private var writtenFolder = ""

    /// Read once when the sheet appears, instead of asking: a file opened from Finder, or `--postman-file <path>`.
    nonisolated(unsafe) static var launchFile: URL?

    var body: some View {
        Group {
            if guide, let postman {
                ComingFromPostman(report: postman.report, folder: writtenFolder,
                                  canOpenVariables: model.isLive && model.authStore != nil,
                                  openVariables: {
                                      onClose()
                                      // After this sheet has gone: the Variables panel is a sheet too.
                                      DispatchQueue.main.async { NSApp.sendAction(#selector(MainWindowController.showVariables(_:)), to: nil, from: nil) }
                                  },
                                  onClose: onClose)
            } else {
                importer
            }
        }
        .padding(Space.xl)
        .frame(width: 600)
        .sheetBackground()
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: Radius.m, style: .continuous)
                    .strokeBorder(Theme.shared.accent.base.color, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .padding(Space.s)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !guide, let file = urls.first(where: \.isFileURL) else { return false }
            read(file)
            return true
        } isTargeted: { dropTargeted = $0 && !guide }
        .onAppear {
            kind = initialKind == .postmanGuide ? .postman : initialKind
            if let file = Self.launchFile {
                Self.launchFile = nil
                read(file)
            }
            if initialKind == .postmanGuide, postman != nil { writtenFolder = String(localized: "Postman import"); guide = true }
        }
    }

    private var importer: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            HStack {
                Text("Import").font(Typo.title)
                Spacer()
                SpeclySegmented(selection: Binding(get: { kind }, set: { kind = $0; error = nil; done = nil }), items: [
                    .init(value: .postman, title: String(localized: "Postman")),
                    .init(value: .paw, title: String(localized: "Paw")),
                    .init(value: .openAPI, title: String(localized: "OpenAPI")),
                    .init(value: .curl, title: String(localized: "cURL")),
                ])
            }
            switch kind {
            case .postman, .postmanGuide: postmanPane
            case .paw: pawPane
            case .openAPI: openAPIPane
            case .curl: curlPane
            }
            if let error {
                Text(verbatim: error).font(Typo.callout).foregroundStyle(Palette.bad.color).fixedSize(horizontal: false, vertical: true)
            }
            if let done {
                Label { Text(verbatim: done) } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.ok.color) }
                    .font(Typo.callout)
            }
            HStack {
                Spacer()
                Button("Close", action: onClose).buttonStyle(.speclySecondary).keyboardShortcut(.cancelAction)
                primaryButton
            }
        }
    }

    /// A dropped or opened file: shows the tab that reads its format.
    private func read(_ url: URL) {
        let data = (try? Data(contentsOf: url, options: .mappedIfSafe)) ?? Data()
        switch ImportFile.format(of: data, fileName: url.lastPathComponent) {
        case .postman: kind = .postman; readPostman(url)
        case .paw: kind = .paw; readPaw(url)
        case .openAPI: kind = .openAPI; readOpenAPI(url)
        }
    }

    // MARK: Paw

    private var pawPane: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                Button("Choose Paw File…", action: choosePawFile).buttonStyle(.speclySecondary)
                if !pawName.isEmpty { Text(verbatim: pawName).font(Typo.callout).foregroundStyle(Palette.muted.color).lineLimit(1) }
            }
            if let paw { ReportView(report: paw.report) }
            else if error == nil {
                Text("A Paw or RapidAPI for Mac document (.paw). Its groups become folders and its environments are kept.")
                    .font(Typo.callout).foregroundStyle(Palette.muted.color)
            }
        }
    }

    private func choosePawFile() {
        let panel = NSOpenPanel()
        if let type = UTType(filenameExtension: "paw") { panel.allowedContentTypes = [type] }
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        readPaw(url)
    }

    private func readPaw(_ url: URL) {
        error = nil; done = nil; paw = nil
        pawName = url.lastPathComponent
        do {
            paw = try ImportFile.paw(contentsOf: url)
        } catch let failure as ImportError {
            error = failure.message
        } catch {
            self.error = String(localized: "Could not read \(url.lastPathComponent).")
        }
    }

    // MARK: Postman

    private var postmanPane: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                Button("Choose Collection File…", action: choosePostmanFile).buttonStyle(.speclySecondary)
                if !postmanName.isEmpty { Text(verbatim: postmanName).font(Typo.callout).foregroundStyle(Palette.muted.color).lineLimit(1) }
            }
            HStack(spacing: Space.s) {
                Button("Add Environment File…", action: choosePostmanEnvironmentFiles).buttonStyle(.speclySecondary)
                if postmanEnvironmentURLs.isEmpty {
                    Text("Optional (.postman_environment.json)")
                        .font(Typo.caption)
                        .foregroundStyle(Palette.faint.color)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Space.xs) {
                            ForEach(postmanEnvironmentURLs, id: \.self) { envURL in
                                HStack(spacing: 4) {
                                    Text(verbatim: envURL.lastPathComponent)
                                        .font(Typo.caption)
                                        .foregroundStyle(Palette.ink.color)
                                        .lineLimit(1)
                                    Button {
                                        postmanEnvironmentURLs.removeAll { $0 == envURL }
                                        if let url = postmanURL { readPostman(url) }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(Palette.muted.color)
                                    }
                                    .buttonStyle(.plain)
                                    .help(String(localized: "Remove \(envURL.lastPathComponent)"))
                                }
                                .padding(.horizontal, Space.s)
                                .padding(.vertical, 3)
                                .background(Palette.chrome.color, in: Capsule())
                                .overlay(Capsule().stroke(Palette.line.color, lineWidth: 1))
                            }
                        }
                    }
                }
            }
            Toggle(String(localized: "Extract common host into {{baseUrl}} and Environment"), isOn: $extractBaseURL)
                .toggleStyle(.checkbox)
                .font(Typo.callout)
                .foregroundStyle(Palette.ink.color)
                .onChange(of: extractBaseURL) { _, _ in
                    if let url = postmanURL { readPostman(url) }
                }
            if let postman { ReportView(report: postman.report) }
            else {
                Text("A Postman v2.1 collection (.json). Hardcoded hosts are turned into {{baseUrl}} and saved as an environment before writing.")
                    .font(Typo.callout).foregroundStyle(Palette.muted.color)
            }
        }
    }

    private func choosePostmanFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        readPostman(url)
    }

    private func choosePostmanEnvironmentFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        for url in panel.urls where !postmanEnvironmentURLs.contains(url) {
            postmanEnvironmentURLs.append(url)
        }
        if let url = postmanURL {
            readPostman(url)
        }
    }

    private func readPostman(_ url: URL) {
        error = nil; done = nil
        postmanURL = url
        postmanName = url.lastPathComponent
        do {
            let options = PostmanImport.Options(extractBaseURL: extractBaseURL)
            let envDatas = try postmanEnvironmentURLs.map { try Data(contentsOf: $0) }
            postman = try PostmanImport.collection(try Data(contentsOf: url), environments: envDatas, options: options)
        } catch let failure as ImportError {
            postman = nil; error = failure.message
        } catch {
            postman = nil; self.error = String(localized: "Could not read \(url.lastPathComponent).")
        }
    }

    // MARK: OpenAPI

    private var openAPIPane: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                Button("Choose OpenAPI File…", action: chooseOpenAPIFile).buttonStyle(.speclySecondary)
                if !openAPIName.isEmpty { Text(verbatim: openAPIName).font(Typo.callout).foregroundStyle(Palette.muted.color).lineLimit(1) }
            }
            if let built = openAPIBuild {
                VStack(alignment: .leading, spacing: Space.s) {
                    HStack(spacing: Space.l) {
                        openAPIStat(built.requestCount, String(localized: "requests"))
                        openAPIStat(built.folderCount, String(localized: "folders"))
                        openAPIStat(built.environmentNames.count, String(localized: "environments"))
                    }
                    Divider().overlay(Palette.line.color)
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(String(localized: "Default {{baseUrl}}: \(built.defaultBaseURL)"))
                            .font(Typo.codeSmall)
                            .foregroundStyle(Palette.ink.color)
                        Text(String(localized: "Environments: \(built.environmentNames.joined(separator: ", "))"))
                            .font(Typo.caption)
                            .foregroundStyle(Palette.muted.color)
                        Text(String(localized: "Every request uses {{baseUrl}} and stays linked to the OpenAPI spec for live validation."))
                            .font(Typo.caption)
                            .foregroundStyle(Palette.muted.color)
                    }
                }
                .padding(Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .speclyCard()
            } else {
                Text("An OpenAPI 3.0 / 3.1 or Swagger 2.0 file (.json, .yaml). Generates a Git YAML collection using {{baseUrl}} on every request and one environment per server.")
                    .font(Typo.callout).foregroundStyle(Palette.muted.color)
            }
        }
    }

    private func openAPIStat(_ value: Int, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: "\(value)").font(Typo.digits(15, weight: .semibold)).foregroundStyle(Palette.ink.color)
            Text(verbatim: label).font(Typo.caption).foregroundStyle(Palette.muted.color)
        }
    }

    private func chooseOpenAPIFile() {
        let panel = NSOpenPanel()
        var types: [UTType] = [.json, .yaml]
        if let yml = UTType(filenameExtension: "yml") { types.append(yml) }
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        readOpenAPI(url)
    }

    private func readOpenAPI(_ url: URL) {
        error = nil; done = nil
        let specFileName = url.lastPathComponent.isEmpty ? "openapi.yaml" : url.lastPathComponent
        openAPIName = specFileName
        do {
            let data = try Data(contentsOf: url)
            let parsed = try SpecParser.parse(data)
            let built = OpenAPICollectionBuilder.build(
                from: parsed,
                specURL: url,
                openAPISource: "\(CollectionFiles.filesDirectory)/\(specFileName)"
            )
            openAPISourceURL = url
            openAPISourceData = data
            openAPIBuild = built
        } catch {
            openAPIBuild = nil
            openAPISourceData = nil
            self.error = String(localized: "Could not parse \(url.lastPathComponent) as OpenAPI or Swagger: \(error.localizedDescription)")
        }
    }

    /// Uses the selected folder directly when empty/new; otherwise creates a clean subfolder named after the collection.
    private func resolveImportDestination(selected: URL, collectionName: String) throws -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: selected.path) {
            try fm.createDirectory(at: selected, withIntermediateDirectories: true)
            return selected
        }
        let entries = (try? fm.contentsOfDirectory(atPath: selected.path).filter { !$0.hasPrefix(".") }) ?? []
        if entries.isEmpty { return selected }

        let cleaned = collectionName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let baseName = cleaned.isEmpty ? "Imported Collection" : cleaned
        var candidate = selected.appendingPathComponent(baseName, isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = selected.appendingPathComponent("\(baseName)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        try fm.createDirectory(at: candidate, withIntermediateDirectories: true)
        return candidate
    }

    private func writeOpenAPI() {
        guard let built = openAPIBuild, let data = openAPISourceData else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Import Here")
        panel.message = String(localized: "Choose a destination folder (a new subfolder is created automatically if the folder is not empty).")
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        do {
            let root = try resolveImportDestination(selected: selected, collectionName: built.collection.name)
            let filesDir = root.appendingPathComponent(CollectionFiles.filesDirectory, isDirectory: true)
            try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
            let fileName = openAPIName.isEmpty ? "openapi.yaml" : openAPIName
            try data.write(to: filesDir.appendingPathComponent(fileName), options: .atomic)
            try CollectionWriter().write(built.collection, to: root)
            try onOpenCollection(root)
            onClose()
        } catch ImportResult.WriteError.folderNotEmpty {
            error = String(localized: "That folder is not empty. An import only writes into a new or empty folder.")
        } catch {
            self.error = String(localized: "Could not write the collection: \(error.localizedDescription)")
        }
    }

    /// Writes a Postman or Paw import to a folder the user picks and opens it.
    private func write(_ result: ImportResult?, showsPostmanGuide: Bool = false) {
        guard let result else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Import Here")
        panel.message = String(localized: "Choose a destination folder (a new subfolder is created automatically if the folder is not empty).")
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        do {
            let root = try resolveImportDestination(selected: selected, collectionName: result.collection.name)
            let written = try result.write(to: root, secretStore: SecretStoreChoice.shared)
            _ = written
            try onOpenCollection(root)
            done = String(localized: "Imported \(result.report.counts.requests) requests to \(root.lastPathComponent).")
            error = nil
            // The first Postman import explains where things went; the collection is already open behind it.
            if showsPostmanGuide, !AppSettings.shared.postmanGuideShown {
                AppSettings.shared.postmanGuideShown = true
                writtenFolder = root.lastPathComponent
                guide = true
            } else {
                onClose()
            }
        } catch ImportResult.WriteError.folderNotEmpty {
            error = String(localized: "That folder is not empty. An import only writes into a new or empty folder.")
        } catch {
            self.error = String(localized: "Could not write the collection: \(error.localizedDescription)")
        }
    }

    // MARK: cURL

    private var curlPane: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            TemplateField(text: $curlText, placeholder: "curl https://api.example.com/items -H 'Accept: application/json'",
                          multiline: true, variables: false, lookup: { _ in .runtime("") },
                          accessibilityLabel: String(localized: "cURL command"))
                .frame(minHeight: 90, maxHeight: 160)
                .speclyCard(fill: Palette.codeBackground.color)
                .onChange(of: curlText) { _, text in readCurl(text) }
            if let curl {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(verbatim: "\(curl.request.method.uppercased()) \(curl.request.url)").font(Typo.codeSmall).lineLimit(2)
                    Text(verbatim: String(localized: "\(curl.request.headers.count) headers · body: \(curl.request.body.typeName)"))
                        .font(Typo.caption).foregroundStyle(Palette.muted.color)
                }
                // One command makes one request: the counters say nothing here, only the secret warning does.
                ReportView(report: curl.report, showsCounts: false)
            } else if error == nil {
                Text("Paste any cURL command (including Copy as cURL from Chrome, Safari, or terminal).")
                    .font(Typo.callout)
                    .foregroundStyle(Palette.muted.color)
            }
        }
    }

    private func readCurl(_ text: String) {
        done = nil
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { curl = nil; error = nil; return }
        do { curl = try CurlImport.request(from: text); error = nil }
        catch let failure as ImportError { curl = nil; error = failure.message }
        catch { curl = nil; self.error = String(localized: "Not a cURL command.") }
    }

    private func curlRequestName(from urlString: String, method: String) -> String {
        if let components = URLComponents(string: urlString) {
            let parts = components.path
                .split(separator: "/")
                .map(String.init)
                .filter { !$0.isEmpty && $0.lowercased() != "api" }
            if !parts.isEmpty {
                let tail = parts.suffix(2).joined(separator: "-")
                return DiskCollectionStore.sanitiseFileName(tail, fallback: "\(method.lowercased())-request", reserved: ["collection", "folder"])
            }
            if let host = components.host, !host.isEmpty {
                return DiskCollectionStore.sanitiseFileName(host, fallback: "\(method.lowercased())-request", reserved: ["collection", "folder"])
            }
        }
        return "\(method.lowercased())-request"
    }

    private func applyCurl() {
        guard let curl else { return }
        let notes = model.applyCurl(curl.request)
        done = ([String(localized: "Applied to \(model.currentDraft.map { "\($0.method.uppercased()) \($0.pathTemplate)" } ?? "the request").")] + notes)
            .joined(separator: "\n")
    }

    private func importCurlAsNewRequest() {
        guard let curl else { return }
        var req = curl.request
        req.name = curlRequestName(from: req.url, method: req.method)
        let folder: String? = model.selectedRequestID.contains("/")
            ? model.selectedRequestID.split(separator: "/").dropLast().joined(separator: "/")
            : nil
        do {
            try model.addDiskRequest(req, folder: folder)
            onClose()
        } catch {
            self.error = String(localized: "Could not add the request: \(error.localizedDescription)")
        }
    }

    private func writeCurlAsNewCollection() {
        guard let curl else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Import Here")
        panel.message = String(localized: "Choose a destination folder (a new subfolder is created automatically if the folder is not empty).")
        guard panel.runModal() == .OK, let selected = panel.url else { return }

        var req = curl.request
        req.name = curlRequestName(from: req.url, method: req.method)

        var collectionName = "Imported cURL"
        var environments: [SpeclyCore.Environment] = []
        if let components = URLComponents(string: req.url),
           let scheme = components.scheme,
           let host = components.host, !host.isEmpty {
            collectionName = host
            var origin = "\(scheme)://\(host)"
            if let port = components.port { origin += ":\(port)" }
            let pathAndQuery = req.url.hasPrefix(origin) ? String(req.url.dropFirst(origin.count)) : components.path
            req.url = "{{baseUrl}}" + (pathAndQuery.isEmpty ? "/" : pathAndQuery)
            environments = [
                SpeclyCore.Environment(
                    name: "Default",
                    variables: [SpeclyCore.EnvironmentVariable(name: "baseUrl", value: origin)]
                )
            ]
        }

        let collection = SpeclyCollection(
            name: collectionName,
            items: [.request(req)],
            environments: environments
        )
        do {
            let root = try resolveImportDestination(selected: selected, collectionName: collectionName)
            try CollectionWriter().write(collection, to: root)
            try onOpenCollection(root)
            onClose()
        } catch {
            self.error = String(localized: "Could not write the collection: \(error.localizedDescription)")
        }
    }

    @ViewBuilder
    private var primaryButton: some View {
        switch kind {
        case .postman, .postmanGuide:
            Button("Choose Folder and Import…", action: { write(postman, showsPostmanGuide: true) })
                .buttonStyle(.speclyPrimary).disabled(postman == nil)
        case .paw:
            Button("Choose Folder and Import…", action: { write(paw) })
                .buttonStyle(.speclyPrimary).disabled(paw == nil)
        case .openAPI:
            Button("Choose Folder and Import…", action: writeOpenAPI)
                .buttonStyle(.speclyPrimary).disabled(openAPIBuild == nil)
        case .curl:
            if model.isDiskCollection {
                if model.currentDraft != nil {
                    Button("Apply to Current Request", action: applyCurl)
                        .buttonStyle(.speclySecondary).disabled(curl == nil)
                }
                Button("Import as New Request", action: importCurlAsNewRequest)
                    .buttonStyle(.speclyPrimary).disabled(curl == nil)
            } else if model.currentDraft != nil {
                Button("Save as Collection…", action: writeCurlAsNewCollection)
                    .buttonStyle(.speclySecondary).disabled(curl == nil)
                Button("Apply to This Request", action: applyCurl)
                    .buttonStyle(.speclyPrimary).disabled(curl == nil)
            } else {
                Button("Choose Folder and Import…", action: writeCurlAsNewCollection)
                    .buttonStyle(.speclyPrimary).disabled(curl == nil)
            }
        }
    }
}

/// The import report: counts, then every item that did not map as it was, then the secrets that go to the Keychain.
private struct ReportView: View {
    let report: ImportReport
    /// Postman only: a cURL command is always one request.
    var showsCounts = true

    var body: some View {
        if showsCounts || !report.attention.isEmpty {
            card.padding(Space.m).frame(maxWidth: .infinity, alignment: .leading).speclyCard()
        } else if !report.secretCandidates.isEmpty {
            card  // a single warning line needs no card
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if showsCounts { HStack(spacing: Space.m) {
                stat(report.counts.requests, String(localized: "requests"))
                stat(report.counts.folders, String(localized: "folders"))
                stat(report.counts.environments, String(localized: "environments"))
                stat(report.counts.mapped, String(localized: "mapped"), tone: .ok)
                stat(report.counts.changed, String(localized: "changed"), tone: .warn)
                stat(report.counts.dropped, String(localized: "dropped"), tone: .bad)
            } }
            if !report.attention.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        ForEach(Array(report.attention.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                                TagBadge(text: item.outcome == .dropped ? String(localized: "DROPPED") : String(localized: "CHANGED"),
                                         tone: item.outcome == .dropped ? .bad : .warn)
                                Text(verbatim: [item.path, item.what].filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(Typo.callout.weight(.medium))
                                if let why = item.why { Text(verbatim: why).font(Typo.caption).foregroundStyle(Palette.muted.color) }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
            }
            if !report.scripts.isEmpty {
                // Postman scripts: converted lines per request, as Coming from Postman shows them.
                Text(verbatim: ScriptLines.summary(report.counts)).font(Typo.caption).foregroundStyle(Palette.muted.color)
                ScrollView { ScriptLines(scripts: report.scripts) }.frame(maxHeight: 200)
            }
            if !report.movedSecrets.isEmpty {
                let names = Array(Set(report.movedSecrets.map(\.name))).sorted()
                Label {
                    Text(verbatim: String(localized: "\(names.count) secrets will be moved to Keychain: \(names.joined(separator: ", "))"))
                        .fixedSize(horizontal: false, vertical: true)
                } icon: { Image(systemName: "lock.fill") }
                    .font(Typo.caption).foregroundStyle(Palette.muted.color)
                    .help(report.movedSecrets.flatMap(\.from).joined(separator: "\n"))
            }
            if !report.secretCandidates.isEmpty {
                Text(verbatim: String(localized: "\(report.secretCandidates.count) values look like secrets: \(report.secretCandidates.prefix(3).map(\.what).joined(separator: ", "))"))
                    .font(Typo.caption).foregroundStyle(Palette.warn.color)
            }
        }
    }

    private func stat(_ value: Int, _ label: String, tone: Tone = .neutral) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // A zero is not news: muted, whatever its tone.
            Text(verbatim: "\(value)").font(Typo.digits(15, weight: .semibold))
                .foregroundStyle(value == 0 ? Palette.faint.color : tone == .neutral ? Palette.ink.color : tone.foreground)
            Text(verbatim: label).font(Typo.caption).foregroundStyle(Palette.muted.color)
        }
    }
}

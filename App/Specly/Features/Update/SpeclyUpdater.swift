import AppKit
import CryptoKit
import Foundation
import Observation
import SpeclyCore

/// Live stages of the Specly in-app self-update flow.
enum SpeclyUpdateStage: Equatable {
    case prompt
    case downloading(received: Int64, total: Int64)
    case verifying
    case installing
    case failed(String)

    var isBusy: Bool {
        switch self {
        case .downloading, .verifying, .installing: true
        case .prompt, .failed: false
        }
    }
}

/// Manages checking GitHub Releases (`speclyapp/specly`), verifying downloads (SHA-256 + matching
/// Apple Developer ID signature), staging the replacement bundle, and handing off atomic swap + relaunch.
@MainActor
@Observable
final class UpdateCoordinator {
    static let shared = UpdateCoordinator()

    var stage: SpeclyUpdateStage = .prompt
    var availableRelease: AppReleaseInfo?
    var canAutoInstall = false
    var manualInstallReason: String?
    var isChecking = false

    private var windowController: UpdateWindowController?
    private var activeInstallTask: Task<Void, Never>?

    var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.1"
    }

    /// Checks Specly's cached release proxy (with automatic fallback to GitHub `releases/latest`).
    /// Silent on background checks; presents clear native feedback when triggered manually via
    /// `Specly › Check for Updates…`. Respects `AppSettings.shared.checkForUpdatesAutomatically`.
    func checkForUpdates(interactive: Bool) {
        guard !isChecking else { return }
        isChecking = true
        let current = currentVersion
        let userAgent = AppUpdatePolicy.updateUserAgent(currentVersion: current)

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isChecking = false }

            var lastError: Error?
            var lastHTTPStatus: Int?
            var payloadData: Data?
            var sawNotFound = false

            for endpoint in AppUpdatePolicy.releaseCheckEndpoints {
                var request = URLRequest(url: endpoint)
                request.timeoutInterval = 10
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

                do {
                    let (data, response) = try await URLSession.shared.data(for: request)
                    guard let http = response as? HTTPURLResponse else { continue }
                    if http.statusCode == 200 {
                        payloadData = data
                        break
                    }
                    if http.statusCode == 404 {
                        sawNotFound = true
                        break
                    }
                    lastHTTPStatus = http.statusCode
                } catch {
                    lastError = error
                }
            }

            if sawNotFound {
                if interactive {
                    self.presentCheckNotice(
                        title: String(localized: "You're up to date"),
                        message: String(localized: "Specly \(current) is the latest version available.")
                    )
                }
                return
            }

            guard let data = payloadData else {
                if interactive {
                    let message: String
                    if let status = lastHTTPStatus {
                        message = String(localized: "Update server returned HTTP \(status). Try again in a moment.")
                    } else if let lastError {
                        message = lastError.localizedDescription
                    } else {
                        message = String(localized: "Received an unexpected response from the update server.")
                    }
                    self.presentCheckNotice(
                        title: String(localized: "Could not check for updates"),
                        message: message
                    )
                }
                return
            }

            guard let release = AppUpdatePolicy.evaluateGitHubRelease(data: data, currentVersion: current) else {
                if interactive {
                    self.presentCheckNotice(
                        title: String(localized: "You're up to date"),
                        message: String(localized: "Specly \(current) is the latest version.")
                    )
                }
                return
            }

            if !interactive, AppSettings.shared.skippedUpdateVersion == release.version {
                return
            }

            let capability = await Self.inspectAutoInstallCapability(release: release)
            self.availableRelease = release
            self.canAutoInstall = capability.allowed
            self.manualInstallReason = capability.reason
            self.stage = .prompt
            self.presentUpdateWindow()
        }
    }

    func presentUpdateWindow() {
        if windowController == nil {
            windowController = UpdateWindowController(coordinator: self)
        }
        windowController?.show()
    }

    func startInstall() {
        guard let release = availableRelease else { return }
        guard canAutoInstall, let dmgURL = release.dmgURL, let assetName = release.dmgAssetName else {
            NSWorkspace.shared.open(release.releasePageURL)
            dismissWindow()
            return
        }

        activeInstallTask?.cancel()
        stage = .downloading(received: 0, total: 0)
        let bundlePath = Bundle.main.bundlePath
        let version = currentVersion

        activeInstallTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Self.downloadVerifyAndHandoff(
                    release: release,
                    dmgURL: dmgURL,
                    assetName: assetName,
                    bundlePath: bundlePath,
                    currentVersion: version
                ) { nextStage in
                    Task { @MainActor [weak self] in
                        self?.stage = nextStage
                    }
                }
                // Handoff succeeded: quit cleanly so the detached swap script can replace & relaunch Specly.app.
                NSApp.terminate(nil)
            } catch is CancellationError {
                self.stage = .prompt
            } catch {
                self.stage = .failed(error.localizedDescription)
            }
        }
    }

    func cancelInstall() {
        activeInstallTask?.cancel()
        activeInstallTask = nil
        stage = .prompt
    }

    func skipAvailableVersion() {
        if let version = availableRelease?.version {
            AppSettings.shared.skippedUpdateVersion = version
        }
        dismissWindow()
    }

    func dismissWindow() {
        activeInstallTask?.cancel()
        activeInstallTask = nil
        windowController?.closeWindow()
    }

    func openReleasePage() {
        let url = availableRelease?.releasePageURL ?? AppUpdatePolicy.releasesPageURL
        NSWorkspace.shared.open(url)
    }

    private func presentCheckNotice(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    // MARK: Capability & Secure Handoff

    private enum UpdateFailure: LocalizedError {
        case notInstallable(String)
        case httpStatus(String, Int)
        case verificationFailed(String)
        case commandFailed(String)

        var errorDescription: String? {
            switch self {
            case let .notInstallable(reason): reason
            case let .httpStatus(name, code): String(localized: "Failed to download \(name) (HTTP \(code)).")
            case let .verificationFailed(detail): detail
            case let .commandFailed(detail): detail
            }
        }
    }

    private static func inspectAutoInstallCapability(release: AppReleaseInfo) async -> (allowed: Bool, reason: String?) {
        guard release.dmgURL != nil else {
            return (false, String(localized: "No macOS disk image (.dmg) was attached to this release."))
        }
        let bundlePath = Bundle.main.bundlePath
        guard AppUpdatePolicy.isBundlePathReplaceable(bundlePath) else {
            return (false, String(localized: "Move Specly.app into Applications first to enable one-click updates."))
        }
        let fm = FileManager.default
        let parent = (bundlePath as NSString).deletingLastPathComponent
        guard fm.isWritableFile(atPath: parent), fm.isWritableFile(atPath: bundlePath) else {
            return (false, String(localized: "Specly.app sits in a read-only folder. Download the update manually."))
        }
        guard let req = await designatedCodeSignRequirement(for: bundlePath), !req.contains("cdhash") else {
            return (false, String(localized: "This preview build is ad-hoc signed. Download the latest release manually."))
        }
        return (true, nil)
    }

    private static func designatedCodeSignRequirement(for bundlePath: String) async -> String? {
        let result = await runSystemProcess("/usr/bin/codesign", arguments: ["-d", "-r-", bundlePath])
        guard result.exitCode == 0 else { return nil }
        for line in result.output.components(separatedBy: .newlines) {
            if let range = line.range(of: "designated => ") {
                let req = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return req.isEmpty ? nil : req
            }
        }
        return nil
    }

    private static func downloadVerifyAndHandoff(
        release: AppReleaseInfo,
        dmgURL: URL,
        assetName: String,
        bundlePath: String,
        currentVersion: String,
        onStage: @escaping @Sendable (SpeclyUpdateStage) -> Void
    ) async throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("specly-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        var handedOff = false
        defer {
            if !handedOff { try? fm.removeItem(at: workDir) }
        }

        // 1. Fetch expected SHA-256 digest upfront (when attached to the release)
        var expectedDigest: String? = nil
        if let shaURL = release.checksumURL {
            var shaReq = URLRequest(url: shaURL)
            shaReq.setValue("Specly/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            let (shaData, shaResp) = try await URLSession.shared.data(for: shaReq)
            let code = (shaResp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { throw UpdateFailure.httpStatus(shaURL.lastPathComponent, code) }
            let text = String(decoding: shaData, as: UTF8.self)
            guard let digest = AppUpdatePolicy.parseSHA256Digest(from: text, assetName: assetName) else {
                throw UpdateFailure.verificationFailed(String(localized: "Checksum file did not contain a valid SHA-256 for \(assetName)."))
            }
            expectedDigest = digest
        }

        // 2. Stream DMG download with live progress & cancellation
        let safeFileName = URL(fileURLWithPath: assetName).lastPathComponent
        let dmgFile = workDir.appendingPathComponent(safeFileName)
        let httpResp = try await UpdateFileDownloader.download(from: dmgURL, to: dmgFile, userAgent: "Specly/\(currentVersion)") { received, total in
            onStage(.downloading(received: received, total: total))
        }
        try Task.checkCancellation()
        guard httpResp.statusCode == 200 else {
            throw UpdateFailure.httpStatus(safeFileName, httpResp.statusCode)
        }

        // 3. Verify SHA-256 digest
        onStage(.verifying)
        let actualDigest = try sha256Hex(of: dmgFile)
        if let expectedDigest, actualDigest != expectedDigest {
            throw UpdateFailure.verificationFailed(String(localized: "SHA-256 checksum mismatch for \(safeFileName)."))
        }

        // 4. Mount DMG read-only, extract Specly.app via ditto, always detach
        let mountDir = workDir.appendingPathComponent("mnt", isDirectory: true)
        try fm.createDirectory(at: mountDir, withIntermediateDirectories: true)
        let attach = await runSystemProcess("/usr/bin/hdiutil", arguments: [
            "attach", "-nobrowse", "-readonly", "-noautoopen", "-quiet",
            "-mountpoint", mountDir.path, dmgFile.path,
        ])
        guard attach.exitCode == 0 else {
            throw UpdateFailure.commandFailed(String(localized: "Could not mount disk image: \(attach.output)"))
        }

        let stagedApp = workDir.appendingPathComponent("Specly.app", isDirectory: true)
        let copy = await runSystemProcess("/usr/bin/ditto", arguments: [
            mountDir.appendingPathComponent("Specly.app").path,
            stagedApp.path,
        ])
        _ = await runSystemProcess("/usr/bin/hdiutil", arguments: ["detach", "-quiet", "-force", mountDir.path])
        guard copy.exitCode == 0 else {
            throw UpdateFailure.commandFailed(String(localized: "Could not extract Specly.app from disk image."))
        }

        // 5. Verify staged app is signed by the exact same Apple Developer ID certificate & matches release version
        guard let designatedReq = await designatedCodeSignRequirement(for: bundlePath), !designatedReq.contains("cdhash") else {
            throw UpdateFailure.verificationFailed(String(localized: "Running Specly.app is not release-signed."))
        }
        let verifySig = await runSystemProcess("/usr/bin/codesign", arguments: [
            "--verify", "--deep", "--strict", "-R", "=\(designatedReq)", stagedApp.path,
        ])
        guard verifySig.exitCode == 0 else {
            throw UpdateFailure.verificationFailed(String(localized: "Downloaded Specly.app signature did not match the installed app certificate."))
        }

        let infoPlistURL = stagedApp.appendingPathComponent("Contents/Info.plist")
        let stagedVersion = (NSDictionary(contentsOf: infoPlistURL)?["CFBundleShortVersionString"] as? String) ?? ""
        if let stagedSemVer = SemanticVersion.parse(stagedVersion),
           let expectedSemVer = SemanticVersion.parse(release.version),
           stagedSemVer != expectedSemVer {
            throw UpdateFailure.verificationFailed(String(localized: "Downloaded app version (\(stagedVersion)) did not match release \(release.version)."))
        }

        // 6. Hand off atomic swap + relaunch script to survive app exit
        onStage(.installing)
        let logDir = fm.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs/Specly", isDirectory: true) ?? fm.temporaryDirectory
        try? fm.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("update.log")

        let swap = Process()
        swap.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        swap.arguments = [
            "/bin/sh", "-c", AppUpdatePolicy.atomicSwapScript, "sh",
            String(ProcessInfo.processInfo.processIdentifier),
            bundlePath,
            stagedApp.path,
            workDir.path,
            logFile.path,
        ]
        swap.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        swap.standardInput = FileHandle.nullDevice
        swap.standardOutput = FileHandle.nullDevice
        swap.standardError = FileHandle.nullDevice
        try swap.run()
        handedOff = true
    }

    private static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func runSystemProcess(_ executable: String, arguments: [String]) async -> (exitCode: Int32, output: String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = arguments
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = pipe
                do {
                    try proc.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(returning: (proc.terminationStatus, text))
                } catch {
                    continuation.resume(returning: (-1, error.localizedDescription))
                }
            }
        }
    }
}

// MARK: - Streaming DMG Downloader

private final class UpdateFileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var moveError: Error?
    private var lastReportTime: TimeInterval = 0

    private init(destination: URL, onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    static func download(
        from url: URL,
        to destination: URL,
        userAgent: String,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> HTTPURLResponse {
        let delegate = UpdateFileDownloader(destination: destination, onProgress: onProgress)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 300
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: request)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.lock.withLock { delegate.continuation = continuation }
                if Task.isCancelled {
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func finish(_ result: Result<HTTPURLResponse, Error>) {
        let cont: CheckedContinuation<HTTPURLResponse, Error>? = lock.withLock {
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = Date.timeIntervalSinceReferenceDate
        let shouldEmit: Bool = lock.withLock {
            if now - lastReportTime >= 0.08 || totalBytesWritten == totalBytesExpectedToWrite {
                lastReportTime = now
                return true
            }
            return false
        }
        if shouldEmit {
            onProgress(totalBytesWritten, max(totalBytesExpectedToWrite, 0))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            lock.withLock { moveError = error }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let err = error ?? lock.withLock({ moveError }) {
            if (err as NSError).code == NSURLErrorCancelled {
                finish(.failure(CancellationError()))
            } else {
                finish(.failure(err))
            }
            return
        }
        guard let http = task.response as? HTTPURLResponse else {
            finish(.failure(URLError(.badServerResponse)))
            return
        }
        finish(.success(http))
    }
}

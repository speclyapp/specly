import AppKit
import SpeclyCore
import ScreenCaptureKit

/// `--snapshot <dir>`: opens every signature screen with mock data in light/dark and with
/// Liquid Glass on/forced fallback, saves PNGs, writes `index.md` and `perf.txt`, then quits.
///
/// Two captures per screen:
/// - `cached/…png`: `cacheDisplay` of the window. Needs no permission, but vibrancy and glass
///   do not render correctly in it.
/// - `window/…png`: ScreenCaptureKit capture of the real on-screen windows, which shows
///   glass and materials as the user sees them. Needs Screen Recording permission for the
///   process that launched the app.
@MainActor
final class SnapshotRunner {
    private let delegate: AppDelegate
    private let directory: URL
    private let captureWindows: Bool
    private var index: [String] = []
    private var perf: [String] = []
    private var windowCaptureFailures = 0
    /// Captures taken while another app was frontmost: selected rows show the inactive grey.
    private var inactiveCaptures: [String] = []
    private var largeState: AppModel.ResponseState?

    private let perfOnly: Bool
    private static let typeChipsKey = "response.showJSONTypeChips"

    private let sceneFilter: Set<String>?

    init(delegate: AppDelegate, directory: URL, captureWindows: Bool, perfOnly: Bool = false, scenes: Set<String>? = nil) {
        self.perfOnly = perfOnly
        self.sceneFilter = scenes
        self.delegate = delegate
        self.directory = directory
        self.captureWindows = captureWindows
    }

    private struct Variant {
        let name: String
        let appearance: NSAppearance.Name
        let glass: GlassMode
        /// The shipping accent; the `-indigo` variants keep the previous one for comparison.
        var accent: AccentChoice = .green
        var solid = false
        /// Limit to these scenes; nil means all.
        var only: Set<String>?
    }

    func run() async {
        // Mock data sends nothing over the network; the guard is on anyway, like every scripted run.
        model.localWritesOnly = true
        // Scenes switch the JSON type chips, which `@AppStorage` keeps in the user's own defaults: put them back.
        let savedTypeChips = UserDefaults.standard.object(forKey: Self.typeChipsKey)
        func quit() {
            UserDefaults.standard.set(savedTypeChips, forKey: Self.typeChipsKey)
            NSApp.terminate(nil)
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: directory.appendingPathComponent("cached"), withIntermediateDirectories: true)
        if captureWindows {
            try? fm.createDirectory(at: directory.appendingPathComponent("window"), withIntermediateDirectories: true)
        }
        perf.append("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        perf.append("Liquid Glass available: \(Theme.systemSupportsGlass)")
        await measureLargeJSON()
        if perfOnly {
            writeIndex()
            quit()
            return
        }

        let variants = [
            Variant(name: "light-glass", appearance: .aqua, glass: .automatic),
            Variant(name: "light-fallback", appearance: .aqua, glass: .forceFallback),
            Variant(name: "dark-glass", appearance: .darkAqua, glass: .automatic),
            Variant(name: "dark-fallback", appearance: .darkAqua, glass: .forceFallback),
            Variant(name: "light-solid", appearance: .aqua, glass: .automatic, solid: true,
                    only: ["main-drift", "spec-changed", "quick-switch", "open-server-done"]),
            Variant(name: "dark-solid", appearance: .darkAqua, glass: .automatic, solid: true,
                    only: ["main-drift", "spec-changed"]),
            Variant(name: "light-glass-indigo", appearance: .aqua, glass: .automatic, accent: .indigo,
                    only: ["welcome", "main-idle", "main-match", "main-drift", "spec-changed", "open-server-input", "open-server-done"]),
            Variant(name: "dark-glass-indigo", appearance: .darkAqua, glass: .automatic, accent: .indigo,
                    only: ["welcome", "main-idle", "main-match", "main-drift", "spec-changed", "open-server-input"]),
        ]

        for variant in variants where sceneFilter == nil || variant.only == nil {
            NSApp.appearance = NSAppearance(named: variant.appearance)
            Theme.shared.glassMode = variant.glass
            Theme.shared.accentChoice = variant.accent
            Theme.shared.simulateSolidSurfaces = variant.solid
            for scene in scenes where (variant.only?.contains(scene.name) ?? true) && (sceneFilter?.contains(scene.name) ?? true) {
                await scene.setUp()
                try? await Task.sleep(for: .milliseconds(scene.settle))
                if !NSApp.isActive {
                    inactiveCaptures.append("\(scene.name)--\(variant.name)")
                }
                let windows = scene.windows()
                await save(name: "\(scene.name)--\(variant.name)", windows: windows)
                await scene.tearDown()
            }
        }

        writeIndex()
        quit()
    }

    // MARK: Scenes

    private struct Scene {
        let name: String
        var settle = 900
        let setUp: @MainActor () async -> Void
        /// Parent window first, then child windows (sheets, panels) composited on top.
        let windows: @MainActor () -> [NSWindow]
        var tearDown: @MainActor () async -> Void = {}
    }

    private var main: MainWindowController { delegate.ensureMainWindow() }
    private var model: AppModel { delegate.model }

    private func showMain() {
        delegate.welcomeWindow?.orderOut(nil)
        main.window?.setFrame(NSRect(x: 80, y: 60, width: 1440, height: 900), display: true)
        main.showWindow(nil)
        // Front without activating: scripted runs never take focus from the owner's front app.
        Self.forceActivate()
        main.window?.makeKeyAndOrderFront(nil)
    }

    /// Snapshot-only: orders the windows front for capture without activating the app (scripted runs
    /// never take focus). Selected rows therefore draw in the inactive-window style.
    private static func forceActivate() {
        WindowCapture.forceActivate()
    }

    private func resetMain() {
        main.dismissSheet()
        main.quickSwitchPanel.close()
        model.specChangesApplied = false
        model.specSync = .inSync(ago: "2 min ago")
        model.sidebarModule = .collections
        model.requestTab = .params
        model.responseTab = .body
        model.selectedRequestID = "getUser"
        AppSettings.shared.responseLayout = .right
        UserDefaults.standard.set(false, forKey: Self.typeChipsKey)
    }

    private func mainWindows() -> [NSWindow] {
        [main.window].compactMap { $0 } + (main.window?.attachedSheet.map { [$0] } ?? [])
    }

    private var scenes: [Scene] {
        [
            Scene(name: "welcome", setUp: { [self] in
                main.window?.orderOut(nil)
                delegate.showWelcome(nil)
            }, windows: { [self] in [delegate.welcomeWindow].compactMap { $0 } }, tearDown: { [self] in
                delegate.welcomeWindow?.orderOut(nil)
            }),
            Scene(name: "onboarding-hero", settle: 1000, setUp: { [self] in
                main.window?.orderOut(nil)
                delegate.welcomeWindow?.orderOut(nil)
                delegate.ensureOnboarding().showAtStep(.hero, activate: false)
            }, windows: { [self] in [delegate.onboardingController?.window].compactMap { $0 } }, tearDown: { [self] in
                delegate.onboardingController?.dismissSilently()
            }),
            Scene(name: "onboarding-how", settle: 1000, setUp: { [self] in
                main.window?.orderOut(nil)
                delegate.welcomeWindow?.orderOut(nil)
                delegate.ensureOnboarding().showAtStep(.howItWorks, activate: false)
            }, windows: { [self] in [delegate.onboardingController?.window].compactMap { $0 } }, tearDown: { [self] in
                delegate.onboardingController?.dismissSilently()
            }),
            Scene(name: "onboarding-live", settle: 1100, setUp: { [self] in
                main.window?.orderOut(nil)
                delegate.welcomeWindow?.orderOut(nil)
                let onboarding = delegate.ensureOnboarding()
                onboarding.showAtStep(.howItWorks, activate: false)
                await onboarding.model.startDemo()
                await onboarding.model.send(.featured)
                onboarding.model.selectedEndpoint = .featured
            }, windows: { [self] in [delegate.onboardingController?.window].compactMap { $0 } }, tearDown: { [self] in
                delegate.onboardingController?.dismissSilently()
            }),
            Scene(name: "onboarding-done", settle: 1100, setUp: { [self] in
                main.window?.orderOut(nil)
                delegate.welcomeWindow?.orderOut(nil)
                delegate.ensureOnboarding().showAtStep(.ready, activate: false)
            }, windows: { [self] in [delegate.onboardingController?.window].compactMap { $0 } }, tearDown: { [self] in
                delegate.onboardingController?.dismissSilently()
            }),
            Scene(name: "main-idle", setUp: { [self] in
                showMain(); resetMain()
                model.response = .idle
            }, windows: mainWindows),
            Scene(name: "main-match", setUp: { [self] in
                showMain(); resetMain()
                model.backend = .matching
                model.send(instant: true)
            }, windows: mainWindows),
            Scene(name: "main-drift", setUp: { [self] in
                showMain(); resetMain()
                model.backend = .drifting
                model.send(instant: true)
            }, windows: mainWindows),
            Scene(name: "main-spec-tab", setUp: { [self] in
                showMain(); resetMain()
                model.backend = .drifting
                model.send(instant: true)
                try? await Task.sleep(for: .milliseconds(100))
                model.responseTab = .spec
            }, windows: mainWindows),
            Scene(name: "main-timeline-tab", setUp: { [self] in
                showMain(); resetMain()
                model.backend = .matching
                model.send(instant: true)
                try? await Task.sleep(for: .milliseconds(100))
                model.responseTab = .timeline
            }, windows: mainWindows),
            Scene(name: "spec-changed", settle: 1200, setUp: { [self] in
                showMain(); resetMain()
                model.backend = .drifting
                model.send(instant: true)
                model.simulateSpecChange()
                main.showSpecChanged(staticRows: true)
            }, windows: mainWindows, tearDown: { [self] in main.dismissSheet() }),
            Scene(name: "main-after-apply", setUp: { [self] in
                showMain(); resetMain()
                model.applySpecChanges()
                model.selectedRequestID = "uploadAvatar"
                model.response = .idle
            }, windows: mainWindows, tearDown: { [self] in resetMain() }),
            Scene(name: "drift", setUp: { [self] in
                showMain(); resetMain()
                main.showDrift()
            }, windows: { [self] in [main.auxWindows.drift].compactMap { $0 } }, tearDown: { [self] in
                main.auxWindows.drift?.orderOut(nil)
            }),
            Scene(name: "timeline", setUp: { [self] in
                showMain(); resetMain()
                main.showTimeline()
            }, windows: { [self] in [main.auxWindows.timeline].compactMap { $0 } }, tearDown: { [self] in
                main.auxWindows.timeline?.orderOut(nil)
            }),
            Scene(name: "open-server-input", settle: 1100, setUp: { [self] in
                showMain(); resetMain()
                model.response = .idle
                main.presentOpenServer(instant: false)
            }, windows: mainWindows, tearDown: { [self] in main.dismissSheet() }),
            Scene(name: "open-server-probing", settle: 1100, setUp: { [self] in
                showMain(); resetMain()
                model.response = .idle
                main.presentOpenServer(instant: false, midProbe: true)
            }, windows: mainWindows, tearDown: { [self] in main.dismissSheet() }),
            Scene(name: "open-server-done", settle: 1100, setUp: { [self] in
                showMain(); resetMain()
                model.response = .idle
                main.presentOpenServer(instant: true)
            }, windows: mainWindows, tearDown: { [self] in main.dismissSheet() }),
            Scene(name: "quick-switch", setUp: { [self] in
                showMain(); resetMain()
                model.backend = .drifting
                model.send(instant: true)
                if let window = main.window { main.quickSwitchPanel.show(over: window, query: "users") }
            }, windows: { [self] in
                [main.window, main.quickSwitchPanel.window].compactMap { $0 }
            }, tearDown: { [self] in main.quickSwitchPanel.close() }),
            Scene(name: "large-json", settle: 1200, setUp: { [self] in
                showMain(); resetMain()
                if let largeState { model.response = largeState }
            }, windows: mainWindows, tearDown: { [self] in model.response = .idle }),
            Scene(name: "main-envs", setUp: { [self] in
                showMain(); resetMain()
                model.sidebarModule = .environments
                model.backend = .drifting
                model.send(instant: true)
            }, windows: mainWindows),
            Scene(name: "main-history", setUp: { [self] in
                showMain(); resetMain()
                model.sidebarModule = .history
                model.backend = .drifting
                model.send(instant: true)
            }, windows: mainWindows),
            Scene(name: "main-types", setUp: { [self] in
                showMain(); resetMain()
                UserDefaults.standard.set(true, forKey: Self.typeChipsKey)
                model.backend = .drifting
                model.send(instant: true)
            }, windows: mainWindows, tearDown: {
                UserDefaults.standard.set(false, forKey: Self.typeChipsKey)
            }),
            Scene(name: "main-console", setUp: { [self] in
                showMain(); resetMain()
                model.backend = .drifting
                model.send(instant: true)
                model.responseTab = .console
            }, windows: mainWindows),
            Scene(name: "main-schema", setUp: { [self] in
                showMain(); resetMain()
                model.backend = .drifting
                model.send(instant: true)
                model.requestTab = .schema
                model.responseTab = .spec
            }, windows: mainWindows),
            Scene(name: "main-bottom", setUp: { [self] in
                showMain(); resetMain()
                AppSettings.shared.responseLayout = .bottom
                model.backend = .drifting
                model.send(instant: true)
            }, windows: mainWindows, tearDown: {
                AppSettings.shared.responseLayout = .right
            }),
        ] + [300, 365, 485].map(narrowResponseScene)
    }

    /// The response pane dragged down to `width` points beside the request, with findings showing.
    private func narrowResponseScene(_ width: CGFloat) -> Scene {
        Scene(name: "main-narrow-\(Int(width))", settle: 1200, setUp: { [self] in
            showMain(); resetMain()
            model.backend = .drifting
            model.send(instant: true)
            try? await Task.sleep(for: .milliseconds(400))
            main.setResponseWidth(width)
        }, windows: mainWindows, tearDown: { [self] in main.setResponseWidth(nil) })
    }

    // MARK: Large JSON

    /// Round 6 tools on the 5 MB body: fold regions, fold all and back, a JSONPath filter
    /// (parse + query + filtered document), and formatting the minified text.
    private func measureJSONTools(_ document: JSONDocument) async {
        func time(_ work: () -> Void) -> Double { let t = Date(); work(); return Date().timeIntervalSince(t) }
        var regions: [Int: Int] = [:]
        let regionSeconds = time { regions = document.foldRegions }
        var folded: JSONDocument?
        let foldSeconds = time { folded = document.folding(Set(regions.keys.filter { $0 != 0 })) }
        let unfoldSeconds = time { _ = document.folding([]) }
        var node: JSONNode?
        let parseSeconds = time { node = try? JSONNode.parseJSON(JSONDocument.strippingGhostLines(document.text)) }
        var count = 0
        var filterSeconds = 0.0
        if let node, let query = try? JSONQuery("$.data[*].email") {
            filterSeconds = time {
                let result = ResponseBodyView.filtered(node, query, notes: [])
                count = result.count
            }
        }
        let minified = JSONText.minify(document.text)
        let formatSeconds = time { _ = JSONText.format(minified, indent: 2) }
        perf.append(String(format: "Fold regions: %d in %.3f s; fold all → %d lines in %.3f s; unfold %.3f s",
                            regions.count, regionSeconds, folded?.lineCount ?? 0, foldSeconds, unfoldSeconds))
        perf.append(String(format: "JSONPath $.data[*].email: parse %.3f s (once per body), query + view %.3f s, %d matches",
                            parseSeconds, filterSeconds, count))
        perf.append(String(format: "Format 5 MB minified JSON: %.3f s", formatSeconds))
    }

    private func measureLargeJSON() async {
        showMain()
        resetMain()
        try? await Task.sleep(for: .milliseconds(400))
        let start = Date()
        let loadSeconds = await model.loadLargeResponse()
        // Let SwiftUI hand the document to the text view and lay out the first screen.
        main.window?.displayIfNeeded()
        try? await Task.sleep(for: .milliseconds(50))
        main.window?.displayIfNeeded()
        let firstPaint = Date().timeIntervalSince(start)
        largeState = model.response

        guard case let .large(document, large, _) = model.response else { return }
        perf.append(String(format: "Large JSON: %.2f MB, %d lines, %d tokens, %d users, %d annotations",
                           Double(document.text.utf8.count) / 1_048_576, document.lineCount, document.tokens.count,
                           large.userCount, large.annotations.count))
        perf.append(String(format: "Generate + tokenize (background): %.3f s (tokenize alone %.3f s)", loadSeconds, document.tokenizeSeconds))
        perf.append(String(format: "Load to first paint: %.3f s", firstPaint))
        await measureJSONTools(document)

        guard let textView = findJSONView(in: main.window?.contentView) else {
            perf.append("Scroll test: JSON view not found")
            return
        }
        // Jump scroll: 40 positions spread over the document, each forcing layout and draw.
        let height = textView.frame.height
        var worst = 0.0
        let scrollStart = Date()
        for step in 0..<40 {
            let target = height * CGFloat(step) / 40
            let t0 = Date()
            textView.scroll(NSPoint(x: 0, y: target))
            textView.enclosingScrollView?.displayIfNeeded()
            worst = max(worst, Date().timeIntervalSince(t0))
        }
        let jumpTotal = Date().timeIntervalSince(scrollStart)
        // Smooth scroll: 300 steps of 40 pt from the middle, like a trackpad flick.
        let smoothStart = Date()
        var smoothWorst = 0.0
        var y = height / 2
        for _ in 0..<300 {
            y += 40
            let t0 = Date()
            textView.scroll(NSPoint(x: 0, y: y))
            textView.enclosingScrollView?.displayIfNeeded()
            smoothWorst = max(smoothWorst, Date().timeIntervalSince(t0))
        }
        let smoothTotal = Date().timeIntervalSince(smoothStart)
        perf.append(String(format: "Jump scroll, 40 positions: total %.3f s, worst frame %.1f ms", jumpTotal, worst * 1000))
        perf.append(String(format: "Smooth scroll, 300 x 40 pt: avg %.2f ms/frame, worst %.1f ms", smoothTotal / 300 * 1000, smoothWorst * 1000))
        let rss = residentMemoryMB()
        perf.append(String(format: "Resident memory after load + scroll: %.0f MB", rss))
        textView.scroll(.zero)
        model.response = .idle
    }

    private func findJSONView(in view: NSView?) -> JSONTextView? {
        guard let view else { return nil }
        if let match = view as? JSONTextView { return match }
        for subview in view.subviews {
            if let match = findJSONView(in: subview) { return match }
        }
        return nil
    }

    private func residentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
    }

    // MARK: Capture

    private func save(name: String, windows: [NSWindow]) async {
        guard let parent = windows.first else { return }
        for window in windows { window.displayIfNeeded() }

        let cachedURL = directory.appendingPathComponent("cached/\(name).png")
        let layers = windows.compactMap { window in cachedImage(of: window).map { (window.frame, $0) } }
        if writeComposite(layers, parentFrame: parent.frame, to: cachedURL) {
            index.append("cached/\(name).png")
        }

        guard captureWindows else { return }
        // ScreenCaptureKit with only Specly's windows in the filter: real compositing (glass,
        // materials, the sheet over its window) and nothing else on screen. Falls back to
        // `screencapture -l` for a single window if ScreenCaptureKit refuses.
        var image = await screenCaptureKit(windows: windows, region: parent.frame, scale: parent.backingScaleFactor)
        if image == nil, windows.count == 1 {
            image = await screenCapture(["-l", String(parent.windowNumber)])
        }
        if let image, write(image, to: directory.appendingPathComponent("window/\(name).png")) {
            index.append("window/\(name).png")
        } else {
            windowCaptureFailures += 1
        }
    }

    private func screenCaptureKit(windows: [NSWindow], region frame: NSRect, scale: CGFloat) async -> NSBitmapImageRep? {
        do {
            return try await WindowCapture.capture(windows: windows, region: frame, scale: scale)
        } catch {
            perf.append("ScreenCaptureKit failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func cachedImage(of window: NSWindow) -> NSBitmapImageRep? {
        guard let view = window.contentView?.superview ?? window.contentView else { return nil }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private func screenCapture(_ arguments: [String]) async -> NSBitmapImageRep? {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("specly-capture.png")
        try? FileManager.default.removeItem(at: temp)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o"] + arguments + [temp.path]
        do {
            try process.run()
        } catch {
            return nil
        }
        while process.isRunning {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard process.terminationStatus == 0,
              let data = try? Data(contentsOf: temp),
              let rep = NSBitmapImageRep(data: data) else { return nil }
        return rep
    }

    /// Draws child windows over the parent at their screen offsets and writes a PNG.
    private func writeComposite(_ layers: [(NSRect, NSBitmapImageRep)], parentFrame: NSRect, to url: URL) -> Bool {
        guard let base = layers.first?.1 else { return false }
        if layers.count == 1 {
            return write(base, to: url)
        }
        let scale = CGFloat(base.pixelsWide) / parentFrame.width
        guard let canvas = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: base.pixelsWide, pixelsHigh: base.pixelsHigh,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: canvas) else { return false }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        for (frame, rep) in layers {
            let rect = NSRect(
                x: (frame.minX - parentFrame.minX) * scale,
                y: (frame.minY - parentFrame.minY) * scale,
                width: frame.width * scale,
                height: frame.height * scale)
            if frame != parentFrame {
                // A soft shadow so the sheet reads as a layer above the window.
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
                shadow.shadowBlurRadius = 24 * scale
                shadow.shadowOffset = NSSize(width: 0, height: -6 * scale)
                shadow.set()
            }
            rep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()
        return write(canvas, to: url)
    }

    private func write(_ rep: NSBitmapImageRep, to url: URL) -> Bool {
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: url)) != nil
    }

    private func writeIndex() {
        var lines = ["# Specly prototype screenshots", ""]
        lines.append("Generated \(Date().formatted(date: .abbreviated, time: .standard)).")
        lines.append("")
        if captureWindows {
            lines.append(windowCaptureFailures == 0
                ? "Window captures (`window/`): all succeeded."
                : "Window captures (`window/`): \(windowCaptureFailures) failed. Screen Recording permission is probably missing for the launching process.")
            lines.append("")
        }
        if !inactiveCaptures.isEmpty {
            lines.append("Captured while Specly was not the active app (selection shows inactive grey): " + inactiveCaptures.joined(separator: ", "))
            lines.append("")
        }
        lines.append("## Performance")
        lines.append("")
        lines += perf.map { "- \($0)" }
        lines.append("")
        lines.append("## Files")
        lines.append("")
        lines += index.map { "- `\($0)`" }
        let text = lines.joined(separator: "\n") + "\n"
        // A partial run (`--scenes`) must not replace the full index.
        let indexName = sceneFilter == nil ? "index.md" : "index-partial.md"
        try? text.write(to: directory.appendingPathComponent(indexName), atomically: true, encoding: .utf8)
        try? perf.joined(separator: "\n").appending("\n").write(to: directory.appendingPathComponent("perf.txt"), atomically: true, encoding: .utf8)
        print(text)
    }
}

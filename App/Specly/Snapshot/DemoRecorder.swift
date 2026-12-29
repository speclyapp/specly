import AppKit
import AVFoundation
import CoreMedia
import Observation
@preconcurrency import ScreenCaptureKit
import SpeclyCore
import SpeclyOpenAPI
import SwiftUI

/// `--record-demo <dir>`: drives Specly's real interactive Onboarding and Main Workspace flows
/// live in Dark Glass mode while capturing 60fps H.264 recordings via ScreenCaptureKit (`SCStream`)
/// scoped strictly to Specly's own windows (zero desktop leakage).
@MainActor
final class DemoRecorder {
    private let delegate: AppDelegate
    private let directory: URL

    init(delegate: AppDelegate, directory: URL) {
        self.delegate = delegate
        self.directory = directory
    }

    func run() async {
        delegate.model.localWritesOnly = true
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let darkMode = ProcessInfo.processInfo.environment["SPECLY_DEMO_APPEARANCE"] == "dark"
        NSApp.appearance = NSAppearance(named: darkMode ? .darkAqua : .aqua)
        Theme.shared.glassMode = .automatic
        Theme.shared.accentChoice = .green
        Theme.shared.simulateSolidSurfaces = false

        await recordOnboarding()
        await recordMainWorkspace()
        await recordLivePlayground()

        NSApp.terminate(nil)
    }

    func runPlaygroundOnly() async {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let darkMode = ProcessInfo.processInfo.environment["SPECLY_DEMO_APPEARANCE"] == "dark"
        NSApp.appearance = NSAppearance(named: darkMode ? .darkAqua : .aqua)
        Theme.shared.glassMode = .automatic
        Theme.shared.accentChoice = .green
        Theme.shared.simulateSolidSurfaces = false

        await recordLivePlayground()
        NSApp.terminate(nil)
    }

    /// Prefer a native 2x Retina display (e.g. Built-in Liquid Retina XDR) so macOS renders
    /// fonts, hairlines, and icons at true @2x rather than upscaling a 1x external monitor.
    private var recordingScreen: NSScreen? {
        NSScreen.screens.first(where: { $0.backingScaleFactor >= 2.0 })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    // MARK: Clip 1 — Interactive 4-Step Onboarding + Real 127.0.0.1 OpenAPI Validation

    private func recordOnboarding() async {
        let onboarding = delegate.ensureOnboarding()
        onboarding.showAtStep(.hero, activate: true)
        guard let window = onboarding.window else { return }
        if let screen = recordingScreen {
            let vf = screen.visibleFrame
            let x = vf.minX + floor((vf.width - window.frame.width) * 0.5)
            let y = vf.minY + floor((vf.height - window.frame.height) * 0.5)
            window.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            window.setFrameOrigin(NSPoint(x: 260, y: 180))
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        await sleepMs(450)

        let pointer = DemoPointerOverlay(hostWindow: window, cursorScale: 0.85)
        pointer.show(at: CGPoint(x: 470, y: 470))
        await sleepMs(150)

        let outURL = directory.appendingPathComponent("onboarding-live.mp4")
        let captureScale = max(2.0, window.screen?.backingScaleFactor ?? window.backingScaleFactor)
        print("[DemoRecorder] onboarding screen=\(window.screen?.localizedName ?? "nil") backingScale=\(window.backingScaleFactor) frame=\(window.frame)")
        let recorder = WindowVideoRecorder(
            windows: [window, pointer.window],
            region: window.frame,
            scale: captureScale,
            outputURL: outURL
        )

        do {
            try await recorder.start()
        } catch {
            print("[DemoRecorder] onboarding start failed: \(error)")
            pointer.close()
            onboarding.dismissSilently()
            return
        }

        // Hold Step 1 (Hero aurora + spinning tick dial + word-by-word headline)
        await sleepMs(1700)

        // Glide to "Get started" pill CTA dead-center (390, 542) & click
        await pointer.move(to: CGPoint(x: 390, y: 542), duration: 0.50)
        await pointer.click()
        onboarding.model.primaryActionNonce += 1
        await sleepMs(2100)

        // Click "Try 20-second demo" dead-center (390, 542)
        await pointer.move(to: CGPoint(x: 390, y: 542), duration: 0.25)
        await pointer.click()
        onboarding.model.primaryActionNonce += 1
        // Wait for live /items check to land
        await sleepMs(1750)

        // Glide to GET /items/featured card dead-center (162, 322) & click -> real HTTP request -> 2 mismatches
        await pointer.move(to: CGPoint(x: 162, y: 322), duration: 0.55)
        await pointer.click()
        onboarding.model.selectAndSend(.featured)
        await sleepMs(1850)

        // Glide to "Continue" pill CTA dead-center (390, 542) & click -> Step 4
        await pointer.move(to: CGPoint(x: 390, y: 542), duration: 0.52)
        await pointer.click()
        onboarding.model.primaryActionNonce += 1
        await sleepMs(1750)

        await recorder.stop()
        pointer.close()
        onboarding.dismissSilently()
        print("[DemoRecorder] wrote \(outURL.path)")
    }

    // MARK: Clip 2 — Interactive Main Workspace (Open Server, Live Drift, Copy for AI, Timeline, Spec)

    private func recordMainWorkspace() async {
        let main = delegate.ensureMainWindow()
        let model = delegate.model
        guard let window = main.window else { return }

        let mainW: CGFloat = 1440
        let mainH: CGFloat = 900
        if let screen = recordingScreen {
            let vf = screen.visibleFrame
            let x = vf.minX + floor((vf.width - mainW) * 0.5)
            let y = vf.minY + floor((vf.height - mainH) * 0.5)
            window.setFrame(NSRect(x: x, y: y, width: mainW, height: mainH), display: true)
        } else {
            window.setFrame(NSRect(x: 90, y: 80, width: mainW, height: mainH), display: true)
        }
        main.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        main.dismissSheet()
        model.specChangesApplied = false
        model.specSync = .inSync(ago: "2 min ago")
        model.responseTab = .body
        model.selectedRequestID = "getUser"
        model.backend = .matching
        model.response = .idle
        await sleepMs(400)

        let pointer = DemoPointerOverlay(hostWindow: window, cursorScale: 1.23)
        pointer.show(at: CGPoint(x: 720, y: 440))

        // Open Server sheet and auto-start probing http://localhost:3000 live
        main.presentOpenServer(instant: false, url: "http://localhost:3000", autoStart: true)
        await sleepMs(250)

        let windowsForOpen: [NSWindow] = [window] + (window.attachedSheet.map { [$0] } ?? []) + [pointer.window]
        let outURL = directory.appendingPathComponent("main-live.mp4")
        let captureScale = max(2.0, window.screen?.backingScaleFactor ?? window.backingScaleFactor)
        print("[DemoRecorder] main screen=\(window.screen?.localizedName ?? "nil") backingScale=\(window.backingScaleFactor) frame=\(window.frame)")
        let recorder = WindowVideoRecorder(
            windows: windowsForOpen,
            region: window.frame,
            scale: captureScale,
            outputURL: outURL
        )

        do {
            try await recorder.start()
        } catch {
            print("[DemoRecorder] main start failed: \(error)")
            pointer.close()
            main.dismissSheet()
            window.orderOut(nil)
            return
        }

        // Watch live OpenAPI probe discover /openapi.json (OpenAPI 3.1 · 12 endpoints)
        await sleepMs(2600)

        // Glide to "Open collection" button dead-center (954, 735) & click
        await pointer.move(to: CGPoint(x: 954, y: 735), duration: 0.48)
        await pointer.click()
        main.dismissSheet()
        await sleepMs(500)

        // Glide to "Send" button dead-center (798, 80) -> 200 OK · Matches spec
        await pointer.move(to: CGPoint(x: 798, y: 80), duration: 0.52)
        await pointer.click()
        model.backend = .matching
        model.send(instant: false)
        await sleepMs(1600)

        // Switch backend to drifting & click "Send" dead-center (798, 80) -> 3 spec mismatches
        model.backend = .drifting
        await pointer.move(to: CGPoint(x: 798, y: 80), duration: 0.22)
        await pointer.click()
        model.send(instant: false)
        await sleepMs(2000)

        // Glide to "Copy for AI" button dead-center (1372, 78) -> real StateToastStack
        await pointer.move(to: CGPoint(x: 1372, y: 78), duration: 0.52)
        await pointer.click()
        NotificationCenter.default.post(name: .demoTriggerCopyForAI, object: nil)
        await sleepMs(1350)

        // Glide to "Timeline" tab -> smooth sliding indicator & animated SwiftNIO phase bars
        await pointer.move(to: CGPoint(x: 1054, y: 232), duration: 0.45)
        await pointer.click()
        withMotion(Motion.fast) { model.responseTab = .timeline }
        await sleepMs(1700)

        // Glide to "Spec" tab -> endpoint spec preview & schema findings
        await pointer.move(to: CGPoint(x: 1110, y: 232), duration: 0.32)
        await pointer.click()
        withMotion(Motion.fast) { model.responseTab = .spec }
        await sleepMs(1400)

        await recorder.stop()
        pointer.close()
        window.orderOut(nil)
        print("[DemoRecorder] wrote \(outURL.path)")
    }

    // MARK: Clip 3 — Live Built-in Playground (GraphQL Introspection + AI SSE Stream + WebSocket Echo)

    private func recordLivePlayground() async {
        guard let baseURL = try? await BuiltInSampleServer.shared.start() else {
            print("[DemoRecorder] playground server failed to start")
            return
        }
        let specURL = baseURL.appendingPathComponent("openapi.json")
        guard let (specData, _) = try? await URLSession.shared.data(from: specURL),
              let parsed = try? SpecParser.parse(specData) else {
            print("[DemoRecorder] playground spec parse failed")
            return
        }

        let liveAPI = LiveAPI(parsed: parsed, specURL: specURL)
        let liveModel = AppModel(mode: .live)
        liveModel.localWritesOnly = false
        liveModel.open(liveAPI)

        let controller = MainWindowController(model: liveModel)
        guard let window = controller.window else { return }

        let mainW: CGFloat = 1440
        let mainH: CGFloat = 900
        if let screen = recordingScreen {
            let vf = screen.visibleFrame
            let x = vf.minX + floor((vf.width - mainW) * 0.5)
            let y = vf.minY + floor((vf.height - mainH) * 0.5)
            window.setFrame(NSRect(x: x, y: y, width: mainW, height: mainH), display: true)
        } else {
            window.setFrame(NSRect(x: 90, y: 80, width: mainW, height: mainH), display: true)
        }

        // Start on POST /graphql with GraphQL body mode ready
        liveModel.selectedRequestID = "queryGraphQL"
        liveModel.ensureDraft()
        liveModel.requestTab = .body
        if var draft = liveModel.currentDraft {
            draft.bodyKind = .graphql
            draft.graphqlQuery = """
            query ListItems {
              items {
                id
                name
                price
                inStock
              }
            }
            """
            draft.graphqlVariables = """
            {
              "limit": 3
            }
            """
            liveModel.currentDraft = draft
        }

        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        await sleepMs(450)

        let pointer = DemoPointerOverlay(hostWindow: window, cursorScale: 1.23)
        pointer.show(at: CGPoint(x: 560, y: 260))

        let outURL = directory.appendingPathComponent("playground-live.mp4")
        let captureScale = max(2.0, window.screen?.backingScaleFactor ?? window.backingScaleFactor)
        print("[DemoRecorder] playground screen=\(window.screen?.localizedName ?? "nil") backingScale=\(window.backingScaleFactor) frame=\(window.frame)")
        let recorder = WindowVideoRecorder(
            windows: [window, pointer.window],
            region: window.frame,
            scale: captureScale,
            outputURL: outURL
        )

        do {
            try await recorder.start()
        } catch {
            print("[DemoRecorder] playground start failed: \(error)")
            pointer.close()
            window.orderOut(nil)
            return
        }

        // 1. GraphQL: Fetch live __schema Introspection & expand Schema Explorer (dead-center x=344, y=248)
        await sleepMs(650)
        await pointer.move(to: CGPoint(x: 344, y: 248), duration: 0.45)
        await pointer.click()
        if let draft = liveModel.currentDraft {
            GraphQLSchemaCache.shared.fetch(model: liveModel, draft: draft)
        }
        await sleepMs(750)
        NotificationCenter.default.post(name: .demoShowGraphQLSchema, object: nil)
        await sleepMs(1150)

        // 2. GraphQL: Click Send -> real 200 OK JSON catalog response
        await pointer.move(to: CGPoint(x: 786, y: 112), duration: 0.45)
        await pointer.click()
        liveModel.send()
        await sleepMs(1550)

        // 3. SSE AI Streaming: select POST /ai/stream & Send -> watch real tokens stream live
        await pointer.move(to: CGPoint(x: 120, y: 314), duration: 0.48)
        await pointer.click()
        liveModel.selectedRequestID = "streamAITokens"
        await sleepMs(260)
        await pointer.move(to: CGPoint(x: 786, y: 112), duration: 0.40)
        await pointer.click()
        liveModel.send()
        await sleepMs(1850)

        // Switch SSE viewer to Combined Text to show assembled AI output
        await pointer.move(to: CGPoint(x: 1018, y: 112), duration: 0.40)
        await pointer.click()
        NotificationCenter.default.post(name: .demoShowSSECombined, object: nil)
        await sleepMs(1250)

        // 4. WebSocket bidirectional echo: select GET /ws -> toggle WS -> Connect -> Send JSON frame
        await pointer.move(to: CGPoint(x: 120, y: 350), duration: 0.35)
        await pointer.click()
        liveModel.selectedRequestID = "webSocketEcho"
        await sleepMs(160)
        await pointer.move(to: CGPoint(x: 822, y: 76), duration: 0.35)
        await pointer.click()
        let wsURL = "ws://127.0.0.1:\(baseURL.port ?? 0)/ws"
        liveModel.setWebSocketMode(true)
        liveModel.webSocketSession.url = wsURL
        await sleepMs(350)

        await pointer.move(to: CGPoint(x: 1326, y: 80), duration: 0.38)
        await pointer.click()
        liveModel.webSocketSession.connect(url: wsURL)
        await sleepMs(850)

        // Send a live JSON message over WebSocket and show bidirectional sent + echo frames
        await pointer.move(to: CGPoint(x: 1384, y: 738), duration: 0.38)
        await pointer.click()
        liveModel.webSocketSession.sendText(#"{"action": "subscribe", "channel": "orders"}"#)
        await sleepMs(1400)

        liveModel.webSocketSession.disconnect()
        await recorder.stop()
        pointer.close()
        window.orderOut(nil)
        BuiltInSampleServer.shared.stop()
        print("[DemoRecorder] wrote \(outURL.path)")
    }

    private func sleepMs(_ ms: Int) async {
        try? await Task.sleep(for: .milliseconds(ms))
    }
}

extension Notification.Name {
    static let demoTriggerCopyForAI = Notification.Name("dev.specly.demo.copyForAI")
    static let demoShowGraphQLSchema = Notification.Name("dev.specly.demo.showGraphQLSchema")
    static let demoShowSSECombined = Notification.Name("dev.specly.demo.showSSECombined")
}

// MARK: - Animated macOS Pointer Overlay

@MainActor
@Observable
private final class DemoPointerState {
    var position: CGPoint = .zero
    var clicking = false
    var rippleID = 0
}

@MainActor
private final class DemoPointerOverlay {
    let state = DemoPointerState()
    let window: NSWindow
    private weak var hostWindow: NSWindow?

    init(hostWindow: NSWindow, cursorScale: CGFloat = 1.0) {
        self.hostWindow = hostWindow
        let overlay = NSWindow(
            contentRect: hostWindow.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.ignoresMouseEvents = true
        overlay.hasShadow = false
        overlay.level = .floating
        overlay.isReleasedWhenClosed = false
        overlay.contentViewController = NSHostingController(
            rootView: DemoPointerView(state: state, cursorScale: cursorScale)
                .frame(width: hostWindow.frame.width, height: hostWindow.frame.height)
        )
        self.window = overlay
    }

    func show(at point: CGPoint) {
        if let frame = hostWindow?.frame {
            window.setFrame(frame, display: false)
        }
        state.position = point
        window.orderFrontRegardless()
    }

    func move(to target: CGPoint, duration: Double) async {
        let start = state.position
        let steps = max(12, Int(duration * 60))
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            // Smooth ease-in-out cubic cursor motion
            let e = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
            state.position = CGPoint(
                x: start.x + (target.x - start.x) * e,
                y: start.y + (target.y - start.y) * e
            )
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    func click() async {
        state.clicking = true
        state.rippleID += 1
        try? await Task.sleep(for: .milliseconds(110))
        state.clicking = false
        try? await Task.sleep(for: .milliseconds(60))
    }

    func close() {
        window.orderOut(nil)
    }
}

private struct DemoPointerView: View {
    @Bindable var state: DemoPointerState
    let cursorScale: CGFloat
    @State private var rippleScale: CGFloat = 0.5
    @State private var rippleOpacity: Double = 0

    private static let arrowImage: NSImage = {
        let img = NSCursor.arrow.image
        return img
    }()
    private static let arrowSize: CGSize = NSCursor.arrow.image.size
    private static let arrowHotSpot: CGPoint = NSCursor.arrow.hotSpot

    var body: some View {
        let baseW = Self.arrowSize.width * cursorScale
        let baseH = Self.arrowSize.height * cursorScale
        let hotX = Self.arrowHotSpot.x * cursorScale
        let hotY = Self.arrowHotSpot.y * cursorScale
        let clickScale: CGFloat = state.clicking ? 0.90 : 1.0

        ZStack(alignment: .topLeading) {
            // Crisp tactile click ripple centered on the cursor hot-spot tip
            Circle()
                .strokeBorder(Color(nsColor: NSColor(hex: 0x5CCDB6)), lineWidth: 2.0 * cursorScale)
                .frame(width: 26 * cursorScale, height: 26 * cursorScale)
                .scaleEffect(rippleScale)
                .opacity(rippleOpacity)
                .position(x: state.position.x, y: state.position.y)

            // Real native macOS arrow cursor (Retina @2x crisp, identical physical size across clips)
            Image(nsImage: Self.arrowImage)
                .resizable()
                .interpolation(.high)
                .frame(width: baseW, height: baseH)
                .scaleEffect(clickScale, anchor: UnitPoint(x: hotX / max(baseW, 1), y: hotY / max(baseH, 1)))
                .position(
                    x: state.position.x - hotX + baseW * 0.5,
                    y: state.position.y - hotY + baseH * 0.5
                )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: state.rippleID) { _, _ in
            rippleScale = 0.45
            rippleOpacity = 0.88
            withMotion(Motion.slow) {
                rippleScale = 1.60
                rippleOpacity = 0
            }
        }
    }
}

// MARK: - ScreenCaptureKit 60fps Window Recorder -> AVAssetWriter (H.264 MP4)

private final class WindowVideoRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let windows: [NSWindow]
    private let region: NSRect
    private let scale: CGFloat
    private let outputURL: URL

    private let queue = DispatchQueue(label: "dev.specly.demo-recorder")
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var startedSession = false
    private var firstPTS: CMTime?
    private var lastPTS: CMTime = .zero
    private var isFinished = false

    @MainActor
    init(windows: [NSWindow], region: NSRect, scale: CGFloat, outputURL: URL) {
        self.windows = windows
        self.region = region
        self.scale = scale
        self.outputURL = outputURL
    }

    @MainActor
    func start() async throws {
        try? FileManager.default.removeItem(at: outputURL)

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ids = Set(windows.map { CGWindowID($0.windowNumber) })
        let included = content.windows.filter { ids.contains($0.windowID) }
        guard !included.isEmpty else { throw WindowCapture.Failure.windowsNotOnScreen }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? region.maxY
        let globalRect = CGRect(
            x: region.minX,
            y: primaryHeight - region.maxY,
            width: region.width,
            height: region.height
        )
        guard let display = content.displays.first(where: { $0.frame.intersects(globalRect) }) ?? content.displays.first else {
            throw WindowCapture.Failure.noDisplay
        }

        // Ensure even pixel dimensions for H.264
        let pixelW = (Int(region.width * scale) / 2) * 2
        let pixelH = (Int(region.height * scale) / 2) * 2

        let assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: pixelW,
            AVVideoHeightKey: pixelH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 32_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: 60,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        let bufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: pixelW,
            kCVPixelBufferHeightKey as String: pixelH,
        ]
        let pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: bufferAttrs
        )
        guard assetWriter.canAdd(input) else { throw WindowCapture.Failure.windowsNotOnScreen }
        assetWriter.add(input)
        assetWriter.startWriting()

        self.writer = assetWriter
        self.videoInput = input
        self.adaptor = pixelAdaptor

        let filter = SCContentFilter(display: display, including: included)
        let config = SCStreamConfiguration()
        config.sourceRect = globalRect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        config.width = pixelW
        config.height = pixelH
        config.scalesToFit = true
        if #available(macOS 14.0, *) {
            config.captureResolution = .best
        }
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.capturesAudio = false
        config.queueDepth = 6

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await scStream.startCapture()
        self.stream = scStream
    }

    func stop() async {
        if let stream {
            try? await stream.stopCapture()
            self.stream = nil
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self else { continuation.resume(); return }
                self.isFinished = true
                guard let writer = self.writer, let input = self.videoInput else {
                    continuation.resume()
                    return
                }
                if self.startedSession {
                    input.markAsFinished()
                    writer.finishWriting {
                        continuation.resume()
                    }
                } else {
                    writer.cancelWriting()
                    continuation.resume()
                }
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !isFinished, sampleBuffer.isValid else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let writer, let input = videoInput, let adaptor else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !startedSession {
            firstPTS = pts
            writer.startSession(atSourceTime: .zero)
            startedSession = true
        }
        guard let origin = firstPTS else { return }
        let relativePTS = CMTimeSubtract(pts, origin)
        if relativePTS < lastPTS { return }
        guard input.isReadyForMoreMediaData else { return }

        if adaptor.append(pixelBuffer, withPresentationTime: relativePTS) {
            lastPTS = relativePTS
        }
    }
}

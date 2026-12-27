import CoreGraphics
import Carbon.HIToolbox
import Foundation
import AppKit
import SwiftUI
import Testing
import UniformTypeIdentifiers
@preconcurrency import ScreenCaptureKit
@testable import MacPilot

/// Geometry coverage for the source-migrated Snapzy frozen-display pipeline.
struct SnapzyCaptureTests {
    @Test(arguments: [CGFloat(0), CGFloat(28)])
    @MainActor func recordingSelectionKeepsTheDraggedScreenCoordinates(contentInset: CGFloat) throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.first)
        let controller = SnapzyAreaSelectionController.shared
        defer { controller.cancelSelection() }
        var selectedRect: CGRect?
        controller.startSelection(
            mode: .recording,
            initialInteractionMode: .smartElement,
            recordingConfiguration: RecordingSelectionBarConfiguration(
                language: .simplifiedChinese,
                capturesMicrophone: false,
                capturesSystemAudio: false,
                videoQuality: .high,
                cameraEnabled: false
            ),
            selectionPreview: { selectedRect = $0.rect },
            completion: { _ in }
        )
        let selectionWindow = try #require(controller.testWindows.first)
        for window in controller.testWindows { window.orderOut(nil) }
        let overlay = selectionWindow.overlayView
        // AppKit may inset the content view; input is in view coordinates,
        // while the controller and recorder must receive screen coordinates.
        overlay.frame.origin.y = contentInset
        overlay.setLivePassthroughInputEnabled(true)
        let start = CGPoint(x: screen.frame.minX + 100, y: screen.frame.minY + 180)
        let end = CGPoint(x: start.x + 240, y: start.y + 140)
        let expected = CGRect(x: start.x, y: start.y, width: 240, height: 140)
        overlay.handleLivePassthroughMouseDown(atScreenPoint: start)
        overlay.handleLivePassthroughMouseDragged(atScreenPoint: end)
        let draggedBorder = overlay.testSelectionBorderPathBounds
        overlay.handleLivePassthroughMouseUp(atScreenPoint: end)
        overlay.layoutSubtreeIfNeeded()
        #expect(selectedRect == expected)
        #expect(overlay.testSelectionBorderPathBounds == draggedBorder)
        #expect(selectionWindow.convertToScreen(overlay.convert(try #require(overlay.testSelectionBorderPathBounds), to: nil)) == expected)
        let committedRect = try #require(selectedRect)
        let quartzRect = try #require(SmartCaptureCoordinateConversion.quartzRect(fromAppKitRect: committedRect))
        let displayFrame = CGDisplayBounds(try #require(screen.displayID))
        #expect(quartzRect.offsetBy(dx: -displayFrame.minX, dy: -displayFrame.minY) == CGRect(
            x: expected.minX - screen.frame.minX,
            y: screen.frame.maxY - expected.maxY,
            width: expected.width,
            height: expected.height
        ))

        // Moving the finalized frame must use the same conversion as the
        // initial drag; otherwise starting recording uses another offset.
        let center = CGPoint(x: expected.midX, y: expected.midY)
        let movedCenter = CGPoint(x: center.x + 20, y: center.y + 30)
        overlay.handleLivePassthroughMouseDown(atScreenPoint: center)
        overlay.handleLivePassthroughMouseDragged(atScreenPoint: movedCenter)
        overlay.handleLivePassthroughMouseUp(atScreenPoint: movedCenter)
        let movedRect = expected.offsetBy(dx: 20, dy: 30)
        #expect(selectedRect == movedRect)
        #expect(selectionWindow.convertToScreen(overlay.convert(try #require(overlay.testSelectionBorderPathBounds), to: nil)) == movedRect)
    }

    @Test func interactiveDisplayCaptureIncludesMacPilotWindows() {
        #expect(!SnapzyCaptureApplicationVisibilityPolicy.excludesOwnApplicationFromDisplaySnapshot)
    }

    /// Window recognition must reach MacPilot's own windows while its capture
    /// chrome — which is always presented above ordinary windows — stays unlisted.
    @Test func applicationWindowTargetsAcceptMacPilotWindowsButNotItsOverlayPanels() {
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_920, height: 1_080)
        func kind(windowLayer: Int, frame: CGRect) -> WindowCaptureTargetKind? {
            WindowCaptureSelectionPolicy.targetKind(
                windowLayer: windowLayer,
                frame: frame,
                visibleFrame: visibleFrame,
                alpha: 1,
                isOwnApplication: true,
                isSystemOwned: false
            )
        }

        #expect(kind(windowLayer: 0, frame: CGRect(x: 120, y: 90, width: 900, height: 620)) == .normal)
        #expect(kind(windowLayer: 1_000, frame: CGRect(x: 0, y: 0, width: 1_920, height: 1_080)) == nil)
    }

    @Test @MainActor func singleFrameCaptureConfigurationKeepsOnlyOneQueuedFrame() {
        let configuration = SnapzyCaptureConfiguration.display(
            width: 1_920,
            height: 1_080,
            showsCursor: false,
            colorSpaceName: nil
        )

        #expect(configuration.queueDepth == 1)
        #expect(configuration.queueDepth == SnapzyCaptureConfiguration.singleFrameQueueDepth)
    }

    @Test func terminalActionsCommitTheInlineAnnotationSession() {
        // While the chrome-less session is live every terminal action commits:
        // pin, copy, save, OCR and upload all render and route the image.
        for action: AreaSelectionAction in [.pin, .copy, .save, .ocr, .upload, .capture] {
            #expect(
                SnapzyInlineAnnotationShortcutRouting.shouldCommitInlineAnnotation(
                    action: action,
                    hasInlineAnnotationEditor: true
                ),
                "expected \(action) to commit the live session"
            )
        }
        // Without a live session nothing is intercepted.
        #expect(!SnapzyInlineAnnotationShortcutRouting.shouldCommitInlineAnnotation(
            action: .pin,
            hasInlineAnnotationEditor: false
        ))
        // Non-terminal HUD actions never end the session.
        for action: AreaSelectionAction in [.toggleRoundedCorners, .toggleShadow, .refreshCapture, .newSelection] {
            #expect(
                !SnapzyInlineAnnotationShortcutRouting.shouldCommitInlineAnnotation(
                    action: action,
                    hasInlineAnnotationEditor: true
                ),
                "expected \(action) to keep the session alive"
            )
        }
    }

    @Test @MainActor func pinShortcutPastesClipboardWithoutStartingSelection() {
        var didInvokeClipboardPin = false
        let controller = SmartScreenshotController(
            language: { .simplifiedChinese },
            onCapture: { _, _, _ in },
            onError: { _ in },
            screenCaptureAccessProvider: { false },
            pinClipboardShortcutOverride: {
                didInvokeClipboardPin = true
            }
        )
        defer { controller.stop() }

        controller.handleShortcutEvent(id: 12)

        #expect(didInvokeClipboardPin)
    }

    @Test @MainActor func clipboardPinReaderAcceptsImagesAndRejectsText() throws {
        let pasteboard = NSPasteboard(name: .init("MacPilotTests-\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString("text only", forType: .string)
        #expect(SmartCaptureClipboard.image(from: pasteboard) == nil)

        let sourceImage = image(width: 4, height: 3)
        let pngData = try #require(
            NSBitmapImageRep(cgImage: sourceImage).representation(using: .png, properties: [:])
        )
        pasteboard.clearContents()
        pasteboard.setData(pngData, forType: .png)

        let pastedImage = try #require(SmartCaptureClipboard.image(from: pasteboard))
        #expect(pastedImage.image.width == sourceImage.width)
        #expect(pastedImage.image.height == sourceImage.height)
        #expect(pastedImage.scaleFactor == 1)
    }

    @Test @MainActor func clipboardPinReaderHonoursTheDeclaredImageDensity() throws {
        // Retina 截图的 PNG 写着 144 DPI，那是 2 倍像素密度。贴图必须按声明的
        // 密度换算成点，否则一张 150x100 点的截图会以 300x200 打开 —— 小图放大。
        let sourceImage = image(width: 300, height: 200)
        let pasteboard = NSPasteboard(name: .init("MacPilotTests-\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setData(
            try #require(pngData(from: sourceImage, dpi: 144)),
            forType: .png
        )

        let pasted = try #require(SmartCaptureClipboard.image(from: pasteboard))
        #expect(pasted.image.width == 300)
        #expect(pasted.scaleFactor == 2)
    }

    private func pngData(from source: CGImage, dpi: Double? = nil) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ) else { return nil }
        let properties = dpi.map {
            [kCGImagePropertyDPIWidth: $0, kCGImagePropertyDPIHeight: $0] as CFDictionary
        }
        CGImageDestinationAddImage(destination, source, properties)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    private final class InitialTargetResolverRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var observedMainThread: Bool?

        func record() {
            lock.lock()
            observedMainThread = Thread.isMainThread
            lock.unlock()
        }

        var result: Bool? {
            lock.lock()
            defer { lock.unlock() }
            return observedMainThread
        }
    }

    private func image(width: Int, height: Int, color: CGColor = CGColor(gray: 0.5, alpha: 1)) -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private func pngData(from image: NSImage) -> Data? {
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            return nil
        }
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
    }

    private final class OverlaySelectionRecorder: AreaSelectionOverlayViewDelegate {
        var manualBegan: [CGPoint] = []
        var manualChanged: [CGPoint] = []
        var manualEnded: [CGPoint] = []
        var selectedWindows: [WindowCaptureTarget] = []
        var displayActivationRequests = 0

        func overlayView(
            _ view: AreaSelectionOverlayView,
            manualSelectionBeganAt point: CGPoint
        ) {
            manualBegan.append(point)
        }

        func overlayView(
            _ view: AreaSelectionOverlayView,
            manualSelectionChangedTo point: CGPoint
        ) {
            manualChanged.append(point)
        }

        func overlayView(
            _ view: AreaSelectionOverlayView,
            manualSelectionEndedAt point: CGPoint
        ) {
            manualEnded.append(point)
        }

        func overlayView(_ view: AreaSelectionOverlayView, didSelectRect rect: CGRect) {}
        func overlayView(_ view: AreaSelectionOverlayView, didSelectWindow target: WindowCaptureTarget) {
            selectedWindows.append(target)
        }
        func overlayView(_ view: AreaSelectionOverlayView, didRequestAction action: AreaSelectionAction) {}
        func overlayView(_ view: AreaSelectionOverlayView, didChangeSelectionRect rect: CGRect) {}
        func overlayViewDidCancel(_ view: AreaSelectionOverlayView) {}
        func overlayViewDidRequestDisplayActivation(_ view: AreaSelectionOverlayView) {
            displayActivationRequests += 1
        }
        func overlayViewDidRequestImmediateManualSelection(_ view: AreaSelectionOverlayView) {}
    }

    @Test func frozenSnapshotCropUsesNativePixelScaleAndScreenCoordinates() throws {
        let snapshot = FrozenDisplaySnapshot(
            displayID: 1,
            screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
            scaleFactor: 2,
            colorSpaceName: nil,
            image: image(width: 200, height: 200)
        )
        let session = FrozenAreaCaptureSession.fromSnapshot(snapshot)
        let selection = AreaSelectionResult(
            target: .rect(CGRect(x: 10, y: 20, width: 30, height: 25)),
            displayID: 1,
            mode: .screenshot
        )

        let result = try session.cropImage(for: selection)
        #expect(result.image.width == 60)
        #expect(result.image.height == 50)
        #expect(result.screenRect == CGRect(x: 10, y: 20, width: 30, height: 25))
    }

    @Test func invalidatingFrozenSessionReleasesItsSnapshots() {
        let snapshot = FrozenDisplaySnapshot(
            displayID: 1,
            screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
            scaleFactor: 2,
            colorSpaceName: nil,
            image: image(width: 200, height: 200)
        )
        let session = FrozenAreaCaptureSession.fromSnapshot(snapshot)

        #expect(!session.allSnapshots().isEmpty)
        session.invalidate()

        #expect(session.allSnapshots().isEmpty)
        #expect(session.backdrops.isEmpty)
    }

    @Test func frozenSnapshotCompositeCropsAcrossDisplays() throws {
        let left = FrozenDisplaySnapshot(
            displayID: 1,
            screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
            scaleFactor: 1,
            colorSpaceName: nil,
            image: image(width: 100, height: 100, color: CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        )
        let right = FrozenDisplaySnapshot(
            displayID: 2,
            screenFrame: CGRect(x: 100, y: 0, width: 100, height: 100),
            scaleFactor: 1,
            colorSpaceName: nil,
            image: image(width: 100, height: 100, color: CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        )
        let session = FrozenAreaCaptureSession.fromSnapshots([left, right])
        let selection = AreaSelectionResult(
            target: .rect(CGRect(x: 50, y: 10, width: 100, height: 20)),
            displayID: 1,
            mode: .screenshot,
            displayIDs: [1, 2]
        )

        let result = try session.cropCompositeImage(for: selection)
        #expect(result.image.width == 100)
        #expect(result.image.height == 20)
        #expect(result.screenRect == CGRect(x: 50, y: 10, width: 100, height: 20))
    }

    @Test @MainActor func areaSelectionWindowIsPresentedBeforeFrozenBackdropCompletes() async throws {
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { return }

        let controller = SmartScreenshotController(
            language: { .simplifiedChinese },
            onCapture: { _, _, _ in },
            onError: { _ in },
            screenCaptureAccessProvider: { true }
        )
        let delayedImage = image(width: 1, height: 1)
        let delayedPreparation: @MainActor () async throws -> FrozenAreaCaptureSession = {
            try await Task.sleep(for: .milliseconds(150))
            return FrozenAreaCaptureSession.fromSnapshot(
                FrozenDisplaySnapshot(
                    displayID: NSScreen.main?.displayID ?? 1,
                    screenFrame: NSScreen.main?.frame ?? .zero,
                    scaleFactor: 1,
                    colorSpaceName: nil,
                    image: delayedImage
                )
            )
        }

        defer {
            controller.cancelSelection()
            controller.stop()
        }

        let startedAt = Date()
        // The probe is pinned to "no popup": a menu someone happens to have open
        // on this machine must not turn this fast-path assertion into the
        // capture-first order.
        controller.startSnapzySelection(
            mode: .manualArea,
            popupIsOnScreen: { false },
            preparation: delayedPreparation
        )
        let elapsed = Date().timeIntervalSince(startedAt)

        #expect(elapsed < 0.1)
        #expect(SnapzyAreaSelectionController.shared.isPresenting)
    }

    @Test @MainActor func activeSelectionPanelUsesOneCombinedPresentationStep() throws {
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { return }

        let controller = SnapzyAreaSelectionController.shared
        controller.cancelSelection()
        defer { controller.cancelSelection() }

        _ = controller.startSelection { _ in }
        let pointer = NSEvent.mouseLocation
        let activeWindow = controller.testWindows.first(where: { $0.frame.contains(pointer) })
            ?? controller.testWindows.first
        let events = try #require(activeWindow?.testPresentationEvents)

        // Showing the active panel with separate orderFront + makeKey calls
        // creates an extra WindowServer composition step in the shortcut's
        // first run-loop turn and is the source of the initial screen flash.
        #expect(events.first == "makeKeyAndOrderFront")
        #expect(!events.contains("orderFrontRegardless"))
    }

    @Test @MainActor func postSelectionToolbarStaysAnchoredToTheSelectedFrame() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }

        let selectionRect = CGRect(
            x: screen.frame.minX + screen.frame.width * 0.28,
            y: screen.frame.minY + screen.frame.height * 0.42,
            width: screen.frame.width * 0.32,
            height: screen.frame.height * 0.18
        )
        window.overlayView.showSelectionResult(
            screenRect: selectionRect,
            showsActions: true,
            actionHandler: { _ in }
        )

        let toolbar = try #require(
            window.overlayView.subviews.first(where: { $0 is AreaSelectionActionBar })
        )
        let localSelection = CGRect(
            x: selectionRect.minX - screen.frame.minX,
            y: selectionRect.minY - screen.frame.minY,
            width: selectionRect.width,
            height: selectionRect.height
        )
        #expect(toolbar.frame.midX == localSelection.midX)
        #expect(toolbar.frame.maxY < localSelection.minY || toolbar.frame.minY > localSelection.maxY)
    }

    @Test @MainActor func firstPostSelectionButtonStartsRectangleAnnotation() throws {
        _ = NSApplication.shared
        var requestedAction: AreaSelectionAction?
        let bar = AreaSelectionActionBar { requestedAction = $0 }

        func buttons(in view: NSView) -> [NSButton] {
            view.subviews.flatMap { subview in
                (subview as? NSButton).map { [$0] } ?? buttons(in: subview)
            }
        }

        let rectangleButton = try #require(
            buttons(in: bar).first(where: {
                $0.toolTip == AppText.value("scAnnotationRectangle", language: .system)
            })
        )
        rectangleButton.performClick(nil)

        #expect(requestedAction == .annotateTool(.rectangle))
    }

    @Test @MainActor func moreMenuCarriesTheFormerSideBarCommands() throws {
        _ = NSApplication.shared
        var requestedActions: [AreaSelectionAction] = []
        let bar = AreaSelectionActionBar { requestedActions.append($0) }

        func item(_ titleKey: String) throws -> NSMenuItem {
            let title = AppText.value(titleKey, language: .system)
            return try #require(bar.makeMoreMenu().items.first { $0.title == title })
        }

        // 原右侧竖栏的命令现在都在「更多」菜单里，逐条路由到同一个动作回调。
        bar.handleMoreItem(tag: try item("scAdjustSelection").tag)
        bar.handleMoreItem(tag: try item("scToolRefresh").tag)
        bar.handleMoreItem(tag: try item("scScrollingCaptureNow").tag)
        bar.handleMoreItem(tag: try item("scToolReselect").tag)
        bar.handleMoreItem(tag: try item("scToolRoundedCorners").tag)
        bar.handleMoreItem(tag: try item("scToolShadow").tag)

        #expect(requestedActions == [
            .adjustSelection,
            .refreshCapture,
            .scrollingCapture,
            .newSelection,
            .toggleRoundedCorners,
            .toggleShadow,
        ])
    }

    @Test @MainActor func moreMenuTicksTheOutputStyleStateItMirrors() throws {
        _ = NSApplication.shared
        let bar = AreaSelectionActionBar { _ in }

        func state(_ titleKey: String) throws -> NSControl.StateValue {
            let title = AppText.value(titleKey, language: .system)
            return try #require(bar.makeMoreMenu().items.first { $0.title == title }).state
        }

        #expect(try state("scToolRoundedCorners") == .off)
        #expect(try state("scToolShadow") == .off)

        bar.outputStyleState = (roundedCorners: true, shadow: false)
        #expect(try state("scToolRoundedCorners") == .on)
        #expect(try state("scToolShadow") == .off)
    }

    @Test @MainActor func moreMenuKeepsOnlyStyleTogglesDuringALiveAnnotationSession() throws {
        _ = NSApplication.shared
        var committedActions: [AreaSelectionAction] = []
        let bar = AreaSelectionActionBar { _ in }
        // The binding holds the model weakly, so the session only counts as
        // live while the test keeps the model alive.
        let model = SmartAnnotationModel(initialTool: .rectangle)
        bar.bindAnnotationSession(.init(model: model) { action in
            committedActions.append(action)
        })

        let titles = bar.makeMoreMenu().items.map(\.title)
        let styleTitles = ["scToolRoundedCorners", "scToolShadow"].map {
            AppText.value($0, language: .system)
        }
        // 样式开关是非终止动作，标注会话中保留并走会话提交。
        for title in styleTitles {
            #expect(titles.contains(title))
        }
        // 画布接管了选区：改框/刷新/重选/裁剪在会话中没有意义，不再展示
        // （此前它们留在界面上但点了没反应）。
        for titleKey in ["scAdjustSelection", "scToolRefresh", "scToolReselect", "scAnnotationCrop", "scScrollingCaptureNow"] {
            #expect(!titles.contains(AppText.value(titleKey, language: .system)))
        }

        let rounded = try #require(
            bar.makeMoreMenu().items.first { $0.title == AppText.value("scToolRoundedCorners", language: .system) }
        )
        bar.handleMoreItem(tag: rounded.tag)
        #expect(committedActions == [.toggleRoundedCorners])
    }

    /// Flattens a resolved colour to comparable integers. Layer colours are
    /// concrete `CGColor`s, so both sides have to be resolved under the same
    /// appearance before they can be compared at all.
    private func chromeComponents(_ color: CGColor?) -> [Int] {
        guard let color,
              let resolved = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return [] }
        return [
            resolved.redComponent, resolved.greenComponent,
            resolved.blueComponent, resolved.alphaComponent,
        ].map { Int(($0 * 1_000).rounded()) }
    }

    /// Every Swift file that draws the pinned-screenshot surface, with comment
    /// lines stripped.  A pin may *talk about* the capture palette in a doc
    /// comment; what must not happen is it reading its geometry or colours from
    /// it, because then retuning the toolbar retunes the pin.
    private var pinSurfaceSources: [(file: String, code: String)] {
        get throws {
            let root = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()  // Tests/MacPilotTests
                .deletingLastPathComponent()  // Tests
                .deletingLastPathComponent()  // repository root
                .appendingPathComponent("Sources/MacPilot/SnapzyQuickAccess")
            let walker = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
            let files = (walker?.compactMap { $0 as? URL } ?? []).filter { $0.pathExtension == "swift" }
            return try files.map { url in
                let code = try String(contentsOf: url, encoding: .utf8)
                    .components(separatedBy: "\n")
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                    .joined(separator: "\n")
                return (url.lastPathComponent, code)
            }
        }
    }

    @Test func pinnedSurfaceNeverDrawsFromTheCaptureToolbarPalette() throws {
        let sources = try pinSurfaceSources
        // 目录被搬走时扫描不能变成空跑。
        #expect(!sources.isEmpty)
        for source in sources {
            #expect(
                !source.code.contains("CaptureChromeStyle"),
                "\(source.file) still styles itself from the capture toolbar"
            )
        }
    }

    @Test @MainActor func selectionBarChipsComeFromCaptureChromeStyle() throws {
        _ = NSApplication.shared
        let bar = AreaSelectionActionBar { _ in }
        // Two passes: the bar declares its size from the rows' fitting size,
        // which is only exact once the first pass has laid the rows out.
        bar.frame = NSRect(origin: .zero, size: bar.intrinsicContentSize)
        bar.layoutSubtreeIfNeeded()
        bar.frame = NSRect(origin: .zero, size: bar.intrinsicContentSize)
        bar.layoutSubtreeIfNeeded()

        // 工具栏的每个圆 chip 都按同一份 token 长出来，不是各自写死的数字。
        #expect(bar.chipButtons.count >= 10)
        for chip in bar.chipButtons {
            #expect(chip.frame.width == CaptureChromeStyle.chipSide)
            #expect(chip.frame.height == CaptureChromeStyle.chipSide)
            #expect(chip.layer?.cornerRadius == CaptureChromeStyle.chipCornerRadius)
        }
        #expect(bar.layer?.cornerRadius == CaptureChromeStyle.cardCornerRadius)
    }

    @Test func pinChromeGeometryIsOneTokenSet() {
        // 贴图的控制岛属于贴图自己那套语言：hit area、玻璃高度、离图边的距离
        // 全部只由 PinnedScreenshotChromeStyle 定义，`QuickAccessPinWindowSizing`
        // 不再转发第二份数字。数值偶然相同不算解耦，
        // 「不引用 CaptureChromeStyle」由上面的源码扫描把守。
        #expect(PinnedScreenshotChromeStyle.outerInset > 0)
        #expect(PinnedScreenshotChromeStyle.controlHeight > PinnedScreenshotChromeStyle.controlSide)
        // 锁定后唯一可点的热点比画出来的控件大一圈：目标要好找，视觉要小。
        #expect(PinnedScreenshotChromeStyle.lockHotspotSide > PinnedScreenshotChromeStyle.controlHeight)
        // 胶囊与贴图外框同心：半径 = 窗口半径 - 离边距离。这条等式一旦不成立，
        // 两圈曲线就会各自为政，浮层立刻显得是贴上去的。
        #expect(PinnedScreenshotChromeStyle.controlCornerRadius
            == NSWindow.defaultCornerRadius - PinnedScreenshotChromeStyle.outerInset)
        // 浮层压在任意截图上，对比只能来自填充本身：白字要有足够暗的底撑着。
        #expect(PinnedScreenshotChromeStyle.capsuleFillOpacity >= 0.5)
    }

    @Test @MainActor func selectionBarCardFollowsTheAppearanceInsteadOfBeingPaintedBlack() throws {
        _ = NSApplication.shared
        let bar = AreaSelectionActionBar { _ in }
        var fills: [[Int]] = []
        for name in [NSAppearance.Name.aqua, NSAppearance.Name.darkAqua] {
            guard let appearance = NSAppearance(named: name) else { continue }
            bar.appearance = appearance
            var fill: [Int] = []
            appearance.performAsCurrentDrawingAppearance {
                fill = chromeComponents(bar.layer?.backgroundColor)
                #expect(fill == chromeComponents(CaptureChromeStyle.cardFill.cgColor))
            }
            fills.append(fill)
        }
        // 浅色/深色下底色必须不同：写死黑色正是这次要拦住的回归。
        #expect(fills.count == 2)
        #expect(fills[0] != fills[1])
    }

    @Test @MainActor func onlyTheActiveToolChipIsFilledWithTheAccent() throws {
        _ = NSApplication.shared
        let bar = AreaSelectionActionBar { _ in }
        // The binding holds the model weakly, so the session only counts as
        // live while the test keeps the model alive.
        let model = SmartAnnotationModel(initialTool: .rectangle)
        bar.bindAnnotationSession(.init(model: model) { _ in })

        func chip(_ tool: SmartAnnotationTool) throws -> NSButton {
            let title = AppText.value(tool.titleKey, language: .system)
            return try #require(bar.chipButtons.first { $0.toolTip == title })
        }
        func accentFills(of chips: [NSButton]) -> [Bool] {
            var result: [Bool] = []
            bar.effectiveAppearance.performAsCurrentDrawingAppearance {
                let accent = chromeComponents(NSColor.controlAccentColor.cgColor)
                result = chips.map { chromeComponents($0.layer?.backgroundColor) == accent }
            }
            return result
        }

        let rectangle = try chip(.rectangle)
        let pencil = try chip(.pencil)
        #expect(accentFills(of: [rectangle, pencil]) == [true, false])

        pencil.performClick(nil)
        #expect(accentFills(of: [rectangle, pencil]) == [false, true])
    }

    @Test @MainActor func adjustSelectionButtonEntersFrameEditingState() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let selectionRect = CGRect(
            x: screen.frame.minX + 120,
            y: screen.frame.minY + 160,
            width: 320,
            height: 220
        )
        window.overlayView.showSelectionResult(
            screenRect: selectionRect,
            showsActions: true,
            actionHandler: { _ in }
        )

        #expect(!window.overlayView.isSelectionAdjustmentActive)
        window.overlayView.beginSelectionAdjustment()
        #expect(window.overlayView.isSelectionAdjustmentActive)
    }

    @Test @MainActor func postSelectionHudInstallsTheToolDeckAndSideActionColumn() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let selection = CGRect(
            x: screen.frame.minX + 160,
            y: screen.frame.minY + 200,
            width: 320,
            height: 220
        )
        window.overlayView.showSelectionResult(
            screenRect: selection,
            showsActions: true,
            actionHandler: { _ in }
        )

        // Two AppKit cards: the horizontal tool deck and the vertical action
        // column beside the screenshot. Actions must not be folded back into
        // the deck or into the More menu.
        let cards = window.overlayView.subviews.compactMap { $0 as? AreaSelectionActionBar }
        #expect(cards.count == 2)
        let deck = try #require(cards.first {
            $0.chipButtons.contains {
                $0.toolTip == AppText.value("scAnnotationRectangle", language: .system)
            }
        })
        let rail = try #require(cards.first {
            $0.chipButtons.contains {
                $0.toolTip == AppText.value("scPin", language: .system)
            }
        })
        #expect(deck !== rail)
        #expect(!deck.chipButtons.contains {
            $0.toolTip == AppText.value("scPin", language: .system)
        })

        let localSelection = CGRect(
            x: selection.minX - screen.frame.minX,
            y: selection.minY - screen.frame.minY,
            width: selection.width,
            height: selection.height
        )
        #expect(rail.frame.minX >= localSelection.maxX - 0.5, "the action column sits beside the screenshot")
        #expect(!rail.frame.intersects(localSelection))
        #expect(!deck.frame.intersects(rail.frame), "the deck and the column must not overlap")
    }

    @Test @MainActor func hoveringAToolbarChipNamesItWithoutTheSystemTooltipTimer() throws {
        _ = NSApplication.shared
        let bar = AreaSelectionActionBar { _ in }
        let container = NSView(frame: CGRect(x: 0, y: 0, width: 900, height: 160))
        container.addSubview(bar)
        bar.frame = CGRect(origin: CGPoint(x: 20, y: 40), size: bar.intrinsicContentSize)
        bar.layoutSubtreeIfNeeded()

        let title = AppText.value("scAnnotationText", language: .system)
        let chip = try #require(bar.chipButtons.first { $0.toolTip == title })
        let enter = try #require(
            NSEvent.enterExitEvent(
                with: .mouseEntered,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                eventNumber: 0,
                trackingNumber: 0,
                userData: nil
            )
        )
        chip.mouseEntered(with: enter)
        #expect(bar.visibleHoverTitle == title)

        func allSubviews(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(allSubviews)
        }
        let label = try #require(
            allSubviews(container)
                .compactMap { $0 as? NSTextField }
                .first { $0.stringValue == title }
        )
        // The cell reserves internal padding beyond the bare glyph width.
        // Sizing the bubble from `intrinsicContentSize` truncated the title.
        let textWidth = label.sizeThatFits(NSSize(width: 1_000, height: 1_000)).width
        #expect(
            label.frame.width >= textWidth,
            "the hover title must not collapse into an ellipsis"
        )

        let exit = try #require(
            NSEvent.enterExitEvent(
                with: .mouseExited,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                eventNumber: 0,
                trackingNumber: 0,
                userData: nil
            )
        )
        chip.mouseExited(with: exit)
        #expect(bar.visibleHoverTitle == nil)
    }

    @Test @MainActor func toolbarDragHandleMovesTheDeckAndRelayoutKeepsTheUsersPlacement() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let selection = CGRect(
            x: screen.frame.minX + 160,
            y: screen.frame.minY + 200,
            width: 320,
            height: 220
        )
        window.overlayView.showSelectionResult(
            screenRect: selection,
            showsActions: true,
            actionHandler: { _ in }
        )

        let deck = try #require(
            window.overlayView.subviews.compactMap { $0 as? AreaSelectionActionBar }
                .first {
                    $0.chipButtons.contains {
                        $0.toolTip == AppText.value("scAnnotationRectangle", language: .system)
                    }
                }
        )
        let dragTitle = AppText.value("scToolDragBar", language: .system)
        func allSubviews(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(allSubviews)
        }
        let handle = try #require(
            allSubviews(deck).first { $0.toolTip == dragTitle }
        )
        let original = deck.frame
        let topLeft = handle.convert(handle.bounds, to: window.contentView).origin
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type,
                    location: point,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: 1,
                    pressure: type == .leftMouseUp ? 0 : 1
                )
            )
        }
        handle.mouseDown(with: try event(.leftMouseDown, at: topLeft))
        handle.mouseDragged(
            with: try event(
                .leftMouseDragged,
                at: NSPoint(x: topLeft.x + 34, y: topLeft.y + 22)
            )
        )
        handle.mouseUp(
            with: try event(
                .leftMouseUp,
                at: NSPoint(x: topLeft.x + 34, y: topLeft.y + 22)
            )
        )

        #expect(deck.frame.origin != original.origin)
        #expect(abs(deck.frame.minX - original.minX - 34) < 0.5)
        #expect(abs(deck.frame.minY - original.minY - 22) < 0.5)

        let moved = deck.frame.origin
        window.overlayView.layout()
        #expect(deck.frame.origin == moved, "a later layout pass must not snap the deck back")
    }

    @Test @MainActor func deckInsideSelectionStaysAboveTheInlineCanvasForHitTesting() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let selection = CGRect(
            x: screen.frame.minX + 160,
            y: screen.frame.minY + 200,
            width: 420,
            height: 300
        )
        window.overlayView.showSelectionResult(
            screenRect: selection,
            showsActions: true,
            actionHandler: { _ in }
        )
        let deck = try #require(
            window.overlayView.subviews.compactMap { $0 as? AreaSelectionActionBar }
                .first {
                    $0.chipButtons.contains {
                        $0.toolTip == AppText.value("scAnnotationRectangle", language: .system)
                    }
                }
        )
        let rail = try #require(
            window.overlayView.subviews.compactMap { $0 as? AreaSelectionActionBar }
                .first {
                    $0.chipButtons.contains {
                        $0.toolTip == AppText.value("scPin", language: .system)
                    }
                }
        )
        let localSelection = CGRect(
            x: selection.minX - screen.frame.minX,
            y: selection.minY - screen.frame.minY,
            width: selection.width,
            height: selection.height
        )
        deck.frame.origin = CGPoint(
            x: localSelection.midX - deck.frame.width / 2,
            y: localSelection.midY - deck.frame.height / 2
        )
        deck.layoutSubtreeIfNeeded()
        #expect(deck.frame.intersects(localSelection))

        let inlineCanvas = NSView(frame: .zero)
        window.overlayView.showEmbeddedAnnotationEditor(
            inlineCanvas,
            screenRect: selection,
            showsToolbar: false
        )

        let editorIndex = try #require(
            window.overlayView.subviews.firstIndex { $0 === inlineCanvas }
        )
        let deckIndex = try #require(
            window.overlayView.subviews.firstIndex { $0 === deck }
        )
        let railIndex = try #require(
            window.overlayView.subviews.firstIndex { $0 === rail }
        )
        #expect(railIndex > editorIndex)
        #expect(deckIndex > editorIndex)

        func allSubviews(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(allSubviews)
        }
        let handle = try #require(
            allSubviews(deck).first {
                $0.toolTip == AppText.value("scToolDragBar", language: .system)
            }
        )
        let handleFrame = handle.convert(handle.bounds, to: window.contentView)
        let hit = window.overlayView.hitTest(
            NSPoint(x: handleFrame.midX, y: handleFrame.midY)
        )
        let hitDescription = hit.map { String(describing: type(of: $0)) } ?? "nil"
        #expect(
            hit === handle || hit?.isDescendant(of: deck) == true,
            "the drag grip, not the full-selection canvas, must win the hit test (hit=\(hitDescription))"
        )
    }

    @Test @MainActor func annotationEditorToolbarIsMountedOutsideTheSelectedFrame() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let selectionRect = CGRect(
            x: screen.frame.minX + 180,
            y: screen.frame.minY + 200,
            width: 360,
            height: 240
        )
        window.overlayView.showSelectionResult(
            screenRect: selectionRect,
            showsActions: true,
            actionHandler: { _ in }
        )
        let editor = NSView(
            frame: CGRect(
                x: 0,
                y: 0,
                width: 760,
                height: selectionRect.height + SmartAnnotationEditor.embeddedToolbarExtent
            )
        )
        window.overlayView.showEmbeddedAnnotationEditor(
            editor,
            screenRect: selectionRect,
            toolbarPlacement: .above
        )

        let expectedFrame = CGRect(
            x: selectionRect.minX - screen.frame.minX,
            y: selectionRect.minY - screen.frame.minY,
            width: selectionRect.width,
            height: selectionRect.height
        )
        #expect(editor.superview === window.overlayView)
        let expectedEditorX = max(
            8,
            min(
                window.overlayView.bounds.width - editor.frame.width - 8,
                expectedFrame.midX - editor.frame.width / 2
            )
        )
        #expect(editor.frame.minX == expectedEditorX)
        #expect(editor.frame.minY == expectedFrame.minY)
        #expect(editor.frame.height > expectedFrame.height)
        #expect(editor.frame.maxY > expectedFrame.maxY)
        #expect(window.overlayView.subviews.contains { $0 is AreaSelectionActionBar } == false)
    }

    @Test @MainActor func draggingSelectionDoesNotReactivateTheOverlayWindow() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }

        let recorder = OverlaySelectionRecorder()
        window.overlayView.delegate = recorder
        window.overlayView.setInteractionMode(.manualRegion)
        window.overlayView.setLivePassthroughInputEnabled(true)

        let start = CGPoint(
            x: screen.frame.minX + 100,
            y: screen.frame.minY + 100
        )
        window.overlayView.handleLivePassthroughMouseDown(atScreenPoint: start)
        for step in 1...5 {
            let point = CGPoint(
                x: start.x + CGFloat(step * 20),
                y: start.y + CGFloat(step * 12)
            )
            window.overlayView.handleLivePassthroughMouseMoved(atScreenPoint: point)
            window.overlayView.handleLivePassthroughMouseDragged(atScreenPoint: point)
        }
        window.overlayView.handleLivePassthroughMouseUp(atScreenPoint: CGPoint(x: start.x + 100, y: start.y + 60))

        // The selection controller activates the non-activating panel before
        // the first pointer event. Re-activating it from the first mouseDown
        // races the shortcut-start WindowServer transition and makes an
        // immediate drag flash; pointer handling must stay activation-free.
        #expect(recorder.displayActivationRequests == 0)
    }

    @Test @MainActor func lateBackdropDoesNotReplaceTheScreenDuringImmediateDrag() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main, let displayID = screen.displayID else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }

        window.overlayView.setInteractionMode(.manualRegion)
        window.overlayView.setLivePassthroughInputEnabled(true)
        let start = CGPoint(x: screen.frame.minX + 100, y: screen.frame.minY + 100)
        let end = CGPoint(x: screen.frame.minX + 260, y: screen.frame.minY + 220)
        window.overlayView.handleLivePassthroughMouseDown(atScreenPoint: start)
        window.overlayView.handleLivePassthroughMouseDragged(atScreenPoint: end)

        window.overlayView.applyBackdrop(
            AreaSelectionBackdrop(
                displayID: displayID,
                image: image(width: 320, height: 240),
                scaleFactor: 1
            )
        )

        #expect(window.overlayView.isManualSelectionInProgress)
        #expect(window.overlayView.testSnapshotLayer.contents == nil)

        window.overlayView.handleLivePassthroughMouseUp(atScreenPoint: end)
        window.overlayView.showSelectionResult(
            screenRect: CGRect(x: start.x, y: start.y, width: 160, height: 120),
            showsActions: false,
            actionHandler: { _ in }
        )
        #expect(window.overlayView.testSnapshotLayer.contents == nil)
    }

    @Test @MainActor func lateBackdropDoesNotSwapTheVisibleResultState() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main, let displayID = screen.displayID else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }

        let selectionRect = CGRect(
            x: screen.frame.minX + 100,
            y: screen.frame.minY + 100,
            width: 160,
            height: 120
        )
        window.overlayView.showSelectionResult(
            screenRect: selectionRect,
            showsActions: true,
            actionHandler: { _ in }
        )

        window.overlayView.applyBackdrop(
            AreaSelectionBackdrop(
                displayID: displayID,
                image: image(width: 320, height: 240),
                scaleFactor: 1
            )
        )

        // A capture that finishes after the quick drag must not replace the
        // already-visible result frame. That full-screen layer swap is the
        // remaining shortcut-start flash.
        #expect(window.overlayView.testSnapshotLayer.contents == nil)

        // The deferred frame is still available for the next selection once
        // the result state has been dismissed at a stable transition point.
        window.overlayView.hideSelectionResult()
        #expect(window.overlayView.testSnapshotLayer.contents != nil)
    }

    @Test @MainActor func embeddedAnnotationCanvasRemainsAlignedWhenToolbarIsClamped() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let selectionRect = CGRect(
            x: screen.frame.minX + 180,
            y: screen.frame.minY + 200,
            width: 360,
            height: 240
        )
        window.overlayView.showSelectionResult(
            screenRect: selectionRect,
            showsActions: true,
            actionHandler: { _ in }
        )

        let model = SmartAnnotationModel(initialTool: .rectangle)
        let editor = NSHostingView(rootView: SmartAnnotationEditor(
            image: image(width: 360, height: 240),
            language: .simplifiedChinese,
            model: model,
            embedded: true,
            embeddedToolbarPlacement: .above,
            embeddedCanvasSize: selectionRect.size,
            onCancel: {},
            onComplete: {}
        ))
        window.overlayView.showEmbeddedAnnotationEditor(
            editor,
            screenRect: selectionRect,
            toolbarPlacement: .above
        )

        let localSelection = CGRect(
            x: selectionRect.minX - screen.frame.minX,
            y: selectionRect.minY - screen.frame.minY,
            width: selectionRect.width,
            height: selectionRect.height
        )
        let centeredCanvasX = editor.frame.minX + (editor.frame.width - localSelection.width) / 2
        let expectedOffset = localSelection.minX - centeredCanvasX

        #expect(editor.frame.height >= localSelection.height + SmartAnnotationEditor.embeddedToolbarExtent)
        #expect(editor.rootView.embeddedCanvasHorizontalOffset == expectedOffset)
    }

    @Test @MainActor func smartElementSelectionKeepsTheCrosshairCursor() throws {
        let overlay = AreaSelectionOverlayView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        var observedCursor: NSCursor?
        overlay.cursorSetEffect = { observedCursor = $0 }
        let key = PreferencesKeys.screenshotShowSelectionAreaOverlay
        let originalPreference = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer {
            if let originalPreference {
                UserDefaults.standard.set(originalPreference, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        overlay.setInteractionMode(.smartElement)

        let expected = NSCursor.vectorScreenshotCrosshairLight
        let observed = try #require(observedCursor)
        #expect(pngData(from: observed.image) == pngData(from: expected.image))
        #expect(observed.hotSpot == expected.hotSpot)
    }

    @Test @MainActor func smartElementDragCommitsARectangularSelection() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }

        let recorder = OverlaySelectionRecorder()
        window.overlayView.delegate = recorder
        window.overlayView.setElementTargetResolver { _ in nil }
        window.overlayView.setInteractionMode(.smartElement)
        window.overlayView.setLivePassthroughInputEnabled(true)

        let start = CGPoint(
            x: screen.frame.minX + 100,
            y: screen.frame.minY + 100
        )
        let end = CGPoint(
            x: screen.frame.minX + 220,
            y: screen.frame.minY + 180
        )

        window.overlayView.handleLivePassthroughMouseDown(atScreenPoint: start)
        window.overlayView.handleLivePassthroughMouseDragged(atScreenPoint: end)
        window.overlayView.handleLivePassthroughMouseUp(atScreenPoint: end)

        let localStart = window.overlayView.convert(window.convertPoint(fromScreen: start), from: nil)
        let localEnd = window.overlayView.convert(window.convertPoint(fromScreen: end), from: nil)
        #expect(recorder.manualBegan == [localStart])
        #expect(recorder.manualEnded == [localEnd])
        #expect(recorder.manualChanged.first == localEnd)
    }

    @Test @MainActor func initialSmartTargetResolutionRunsOnMainActor() async throws {
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { return }

        let recorder = InitialTargetResolverRecorder()
        let controller = SmartScreenshotController(
            language: { .simplifiedChinese },
            onCapture: { _, _, _ in },
            onError: { _ in },
            screenCaptureAccessProvider: { true },
            initialTargetResolver: { _, _ in
                recorder.record()
                return nil
            }
        )

        defer {
            controller.stop()
        }

        controller.startSelection(mode: .smartElement)
        for _ in 0..<50 {
            if recorder.result != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(recorder.result == true)
    }

    @Test @MainActor func smartElementDragRendersLiveSelectionFrame() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }

        let recorder = OverlaySelectionRecorder()
        window.overlayView.delegate = recorder
        window.overlayView.setElementTargetResolver { _ in nil }
        window.overlayView.setInteractionMode(.smartElement)
        window.overlayView.setLivePassthroughInputEnabled(true)

        let start = CGPoint(
            x: screen.frame.minX + 100,
            y: screen.frame.minY + 100
        )
        let end = CGPoint(
            x: screen.frame.minX + 220,
            y: screen.frame.minY + 180
        )

        // Drive the F1 smart-element drag far enough that the view promotes
        // it to a manual frame drag (the same threshold the app uses).
        window.overlayView.handleLivePassthroughMouseDown(atScreenPoint: start)
        window.overlayView.handleLivePassthroughMouseDragged(atScreenPoint: end)
        let localStart = window.overlayView.convert(window.convertPoint(fromScreen: start), from: nil)
        #expect(recorder.manualBegan == [localStart])

        // Reproduce the controller's render step for manual-selection drag
        // updates (`SnapzyAreaSelectionController.manualSelectionChangedTo`).
        let expectedRect = CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
        window.overlayView.renderManualSelection(
            screenRect: expectedRect,
            currentScreenPoint: end
        )

        // The live frame box must be on screen during an F1 drag, matching
        // PixPin's drag preview (previously smartElement was excluded here).
        #expect(window.overlayView.lastRenderedManualSelectionRect == expectedRect)

        window.overlayView.handleLivePassthroughMouseUp(atScreenPoint: end)
    }

    @Test @MainActor func smartElementRecognitionCannotOverwriteManualDragFrame() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }

        let elementRect = CGRect(
            x: screen.frame.minX + 420,
            y: screen.frame.minY + 300,
            width: 120,
            height: 90
        )
        window.overlayView.setElementTargetResolver { _ in elementRect }
        window.overlayView.setInteractionMode(.smartElement)
        window.overlayView.setLivePassthroughInputEnabled(true)

        let start = CGPoint(
            x: screen.frame.minX + 100,
            y: screen.frame.minY + 100
        )
        let end = CGPoint(
            x: screen.frame.minX + 220,
            y: screen.frame.minY + 180
        )

        // Finish the initial delayed hover resolution so the mouse-down below
        // schedules the same-element follow-up that used to race the drag.
        window.overlayView.handleLivePassthroughMouseMoved(atScreenPoint: start)
        try await Task.sleep(for: .milliseconds(120))

        window.overlayView.handleLivePassthroughMouseDown(atScreenPoint: start)
        window.overlayView.handleLivePassthroughMouseDragged(atScreenPoint: end)

        let expectedRect = CGRect(
            x: start.x - screen.frame.minX,
            y: start.y - screen.frame.minY,
            width: end.x - start.x,
            height: end.y - start.y
        )
        window.overlayView.renderManualSelection(
            screenRect: CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y),
            currentScreenPoint: end
        )
        #expect(window.overlayView.testSelectionBorderPathBounds == expectedRect)

        // The pending AX follow-up must not replace the manual frame with the
        // earlier element preview after the drag has crossed its threshold.
        try await Task.sleep(for: .milliseconds(120))
        #expect(window.overlayView.testSelectionBorderPathBounds == expectedRect)

        window.overlayView.handleLivePassthroughMouseUp(atScreenPoint: end)
    }

    @Test @MainActor func inFlightSmartElementRecognitionCannotCommitAfterManualDragBegins() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }

        let start = CGPoint(
            x: screen.frame.minX + 100,
            y: screen.frame.minY + 100
        )
        let end = CGPoint(
            x: screen.frame.minX + 220,
            y: screen.frame.minY + 180
        )
        let staleElementRect = CGRect(
            x: screen.frame.minX + 420,
            y: screen.frame.minY + 300,
            width: 120,
            height: 90
        )
        let expectedRect = CGRect(
            x: start.x - screen.frame.minX,
            y: start.y - screen.frame.minY,
            width: end.x - start.x,
            height: end.y - start.y
        )
        var beganManualDragDuringRecognition = false

        window.overlayView.setElementTargetResolver { _ in
            if !beganManualDragDuringRecognition {
                beganManualDragDuringRecognition = true
                window.overlayView.handleLivePassthroughMouseDown(atScreenPoint: start)
                window.overlayView.handleLivePassthroughMouseDragged(atScreenPoint: end)
                window.overlayView.renderManualSelection(
                    screenRect: CGRect(
                        x: start.x,
                        y: start.y,
                        width: end.x - start.x,
                        height: end.y - start.y
                    ),
                    currentScreenPoint: end
                )
            }
            return staleElementRect
        }
        window.overlayView.setInteractionMode(.smartElement)
        window.overlayView.setLivePassthroughInputEnabled(true)

        window.overlayView.handleLivePassthroughMouseMoved(atScreenPoint: start)
        try await Task.sleep(for: .milliseconds(120))

        #expect(beganManualDragDuringRecognition)
        #expect(window.overlayView.testSelectionBorderPathBounds == expectedRect)
        window.overlayView.handleLivePassthroughMouseUp(atScreenPoint: end)
    }

    @Test @MainActor func smartElementStartupNeverPresentsAFullScreenDimFrame() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }

        let target = CGRect(
            x: screen.frame.minX + 160,
            y: screen.frame.minY + 140,
            width: 480,
            height: 320
        )
        window.overlayView.setElementTargetResolver { _ in target }
        window.overlayView.setInteractionMode(.smartElement)

        // The panel is presented before the delayed AX query runs. Its first
        // composited frame must stay transparent instead of dimming the whole
        // display with a nil mask.
        #expect(window.overlayView.testDimLayerIsHidden)
        #expect(!window.overlayView.testDimLayerHasMask)

        try await Task.sleep(for: .milliseconds(120))

        // Recognition reveals the dim layer only after its target cutout has
        // been installed, so WindowServer never sees a full-screen dark frame.
        #expect(!window.overlayView.testDimLayerIsHidden)
        #expect(window.overlayView.testDimLayerHasMask)
    }

    // MARK: - iShot-style in-place annotation session

    @Test @MainActor func chromelessAnnotationSessionKeepsTheFrameVisualsAndTheHUDToolbar() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }

        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let selectionRect = CGRect(
            x: screen.frame.minX + 140,
            y: screen.frame.minY + 180,
            width: 320,
            height: 200
        )
        window.overlayView.showSelectionResult(
            screenRect: selectionRect,
            showsActions: true,
            actionHandler: { _ in }
        )
        let model = SmartAnnotationModel(initialTool: .rectangle)
        let editor = NSHostingView(rootView: SmartAnnotationEditor(
            image: image(width: 320, height: 200),
            language: .simplifiedChinese,
            model: model,
            embedded: true,
            showsToolbar: false,
            embeddedCanvasSize: selectionRect.size,
            onCancel: {},
            onComplete: {}
        ))
        window.overlayView.showEmbeddedAnnotationEditor(
            editor,
            screenRect: selectionRect,
            toolbarPlacement: .above,
            showsToolbar: false
        )
        window.overlayView.attachAnnotationSession(model: model) { _ in }

        let localSelection = CGRect(
            x: selectionRect.minX - screen.frame.minX,
            y: selectionRect.minY - screen.frame.minY,
            width: selectionRect.width,
            height: selectionRect.height
        )
        // The canvas sits exactly over the selected frame…
        #expect(editor.frame == localSelection)
        // …the HUD toolbar stays mounted for tool switching and commits…
        #expect(window.overlayView.subviews.contains { $0 is AreaSelectionActionBar })
        // …and the selection border remains visible, matching iShot.
        #expect(window.overlayView.testSelectionBorderPathBounds != nil)
        #expect(window.overlayView.isAnnotationSessionActive)
    }

    @Test @MainActor func everyToolIsADirectButtonBeforeASessionStarts() throws {
        _ = NSApplication.shared
        var started: [AreaSelectionAction] = []
        let bar = AreaSelectionActionBar { started.append($0) }

        func chip(_ titleKey: String) throws -> NSButton {
            let title = AppText.value(titleKey, language: .system)
            return try #require(bar.chipButtons.first { $0.toolTip == title })
        }

        // Snapzy parity: the tool deck is always on screen. No stage gate, no
        // primary-button-plus-chevron group, no hidden variants.
        for key in [
            "scAnnotationRectangle", "scAnnotationFilledRectangle", "scAnnotationEllipse",
            "scAnnotationArrow", "scAnnotationLine", "scAnnotationPencil", "scAnnotationHighlighter",
            "scAnnotationText", "scAnnotationWatermark", "scAnnotationCounter",
            "scAnnotationBlur", "scAnnotationSpotlight", "scAnnotationEraser",
        ] {
            #expect(!(try chip(key)).isHiddenOrHasHiddenAncestor, "\(key) must be directly visible")
        }
        #expect(bar.chipButtons.contains {
            $0.toolTip == AppText.value("scToolPickVariant", language: .system)
        } == false, "tool variants must not hide behind a dropdown chevron")
        // Actions live in their own vertical column beside the screenshot, not
        // inside the tool deck.
        var startedActions: [AreaSelectionAction] = []
        let rail = AreaSelectionActionBar(mode: .actions) { startedActions.append($0) }
        func actionChip(_ titleKey: String) throws -> NSButton {
            let title = AppText.value(titleKey, language: .system)
            return try #require(rail.chipButtons.first { $0.toolTip == title })
        }
        #expect(!(try actionChip("scToolOCR")).isHiddenOrHasHiddenAncestor)
        #expect(!(try actionChip("scPin")).isHiddenOrHasHiddenAncestor)
        #expect(!(try actionChip("scImageHostingUpload")).isHiddenOrHasHiddenAncestor)
        #expect(!(try actionChip("scToolSave")).isHiddenOrHasHiddenAncestor)
        #expect(!(try actionChip("scCopy")).isHiddenOrHasHiddenAncestor)
        // Terminal annotation actions stay contextual.
        #expect((try actionChip("scToolFinish")).isHiddenOrHasHiddenAncestor)
        #expect((try actionChip("scCopyAndClose")).isHiddenOrHasHiddenAncestor)
        #expect(!bar.chipButtons.contains {
            $0.toolTip == AppText.value("scPin", language: .system)
        })

        // The first tool click starts the session with exactly that tool.
        try chip("scAnnotationEllipse").performClick(nil)
        #expect(started == [.annotateTool(.ellipse)])
        started.removeAll()
        try chip("scAnnotationPencil").performClick(nil)
        #expect(started == [.annotateTool(.pencil)])
        started.removeAll()
        try chip("scAnnotationFilledRectangle").performClick(nil)
        #expect(started == [.annotateTool(.filledRectangle)])
        started.removeAll()
        try chip("scAnnotationWatermark").performClick(nil)
        #expect(started == [.annotateTool(.watermark)])
    }

    @Test @MainActor func aLiveSessionKeepsEveryToolVisibleAndAddsTerminalActions() throws {
        _ = NSApplication.shared
        var committed: [AreaSelectionAction] = []
        let bar = AreaSelectionActionBar { _ in }
        let rail = AreaSelectionActionBar(mode: .actions) { _ in }
        let model = SmartAnnotationModel(initialTool: .rectangle)
        let binding = AreaSelectionActionBar.AnnotationBinding(model: model) { committed.append($0) }
        bar.bindAnnotationSession(binding)
        rail.bindAnnotationSession(binding)

        func chip(_ titleKey: String) throws -> NSButton {
            let title = AppText.value(titleKey, language: .system)
            return try #require(bar.chipButtons.first { $0.toolTip == title })
        }
        func actionChip(_ titleKey: String) throws -> NSButton {
            let title = AppText.value(titleKey, language: .system)
            return try #require(rail.chipButtons.first { $0.toolTip == title })
        }

        // The tool deck keeps every tool; the action column reveals its
        // terminal actions while the session is live.
        #expect(!(try chip("scAnnotationRectangle")).isHiddenOrHasHiddenAncestor)
        #expect(!(try chip("scAnnotationText")).isHiddenOrHasHiddenAncestor)
        #expect(!(try chip("scAnnotationEraser")).isHiddenOrHasHiddenAncestor)
        #expect(!(try actionChip("scToolOCR")).isHiddenOrHasHiddenAncestor)
        #expect(!(try actionChip("scToolSave")).isHiddenOrHasHiddenAncestor)
        #expect(!(try actionChip("scCopy")).isHiddenOrHasHiddenAncestor)
        #expect(!(try actionChip("scToolFinish")).isHiddenOrHasHiddenAncestor)
        #expect(!(try actionChip("scCopyAndClose")).isHiddenOrHasHiddenAncestor)

        try actionChip("scToolFinish").performClick(nil)
        try actionChip("scClose").performClick(nil)
        #expect(committed == [.capture, .cancel])

        // Ending the session removes only the terminal annotation actions.
        bar.bindAnnotationSession(nil)
        rail.bindAnnotationSession(nil)
        #expect(!(try chip("scAnnotationText")).isHiddenOrHasHiddenAncestor)
        #expect((try actionChip("scToolFinish")).isHiddenOrHasHiddenAncestor)
        #expect((try actionChip("scCopyAndClose")).isHiddenOrHasHiddenAncestor)
    }

    @Test @MainActor func annotationSessionToolbarSwitchesToolsWithoutEndingTheSession() throws {
        _ = NSApplication.shared
        var committedActions: [AreaSelectionAction] = []
        var startedSessions: [AreaSelectionAction] = []
        let bar = AreaSelectionActionBar { action in
            startedSessions.append(action)
        }
        let model = SmartAnnotationModel(initialTool: .rectangle)
        let binding = AreaSelectionActionBar.AnnotationBinding(model: model) { action in
            committedActions.append(action)
        }
        bar.bindAnnotationSession(binding)
        let rail = AreaSelectionActionBar(mode: .actions) { action in
            startedSessions.append(action)
        }
        rail.bindAnnotationSession(binding)

        func buttons(in view: NSView) -> [NSButton] {
            view.subviews.flatMap { subview in
                (subview as? NSButton).map { [$0] } ?? buttons(in: subview)
            }
        }

        // A tool press with a live session switches the model's tool; the
        // capture pipeline is never asked to start another session.
        let textButton = try #require(
            buttons(in: bar).first(where: {
                $0.toolTip == AppText.value("scAnnotationText", language: .system)
            })
        )
        textButton.performClick(nil)
        #expect(model.tool == .text)
        #expect(startedSessions.isEmpty)
        #expect(committedActions.isEmpty)

        // Action presses route through the session commit, not the HUD start.
        let saveButton = try #require(
            buttons(in: rail).first(where: {
                $0.toolTip == AppText.value("scToolSave", language: .system)
            })
        )
        saveButton.performClick(nil)
        #expect(committedActions == [.save])
        #expect(startedSessions.isEmpty)
    }

    @Test @MainActor func annotationOptionsRowCanBeCollapsedAndReopened() throws {
        _ = NSApplication.shared
        let bar = AreaSelectionActionBar { _ in }
        let model = SmartAnnotationModel(initialTool: .rectangle)
        bar.bindAnnotationSession(.init(model: model) { _ in })

        func buttons(in view: NSView) -> [NSButton] {
            view.subviews.flatMap { subview in
                (subview as? NSButton).map { [$0] } ?? buttons(in: subview)
            }
        }

        let rootStack = try #require(bar.subviews.compactMap { $0 as? NSStackView }.first)
        let optionsRow = try #require(rootStack.arrangedSubviews.last)
        let collapseButton = try #require(
            buttons(in: optionsRow).first {
                $0.toolTip == AppText.value("scAnnotationHideOptions", language: .system)
            }
        )
        #expect(!optionsRow.isHidden)
        // The tool deck owns only the tool row and the contextual properties
        // row; the action column is a separate card beside the screenshot.
        let expandedHeight = bar.intrinsicContentSize.height
        #expect(expandedHeight >= CaptureChromeStyle.chipSide)

        collapseButton.performClick(nil)
        #expect(optionsRow.isHidden)
        let collapsedHeight = bar.intrinsicContentSize.height
        #expect(collapsedHeight < expandedHeight)
        #expect(collapsedHeight >= CaptureChromeStyle.chipSide)

        // The action column stays mounted and tall enough for its vertical
        // list, independent of the properties row state.
        let rail = AreaSelectionActionBar(mode: .actions) { _ in }
        #expect(rail.intrinsicContentSize.height > expandedHeight)
        #expect(rail.intrinsicContentSize.width <= CaptureChromeStyle.chipSide * 2)

        let rectangleButton = try #require(
            buttons(in: bar).first {
                $0.toolTip == AppText.value("scAnnotationRectangle", language: .system)
            }
        )
        rectangleButton.performClick(nil)
        #expect(!optionsRow.isHidden)
    }

    @Test func emptyTextEntryFieldHasAnEditableTarget() {
        let size = SmartAnnotationEditor.inlineTextFieldSize(
            for: "",
            style: .default(for: .text)
        )
        #expect(size.width >= 40)
        #expect(size.height >= 28)
    }

    @Test func textEntryFieldUsesTheExactGlyphBoundsAfterTyping() {
        let style = SmartAnnotationStyle.default(for: .text)
        let size = SmartAnnotationEditor.inlineTextFieldSize(
            for: "Test",
            style: style
        )
        let font = NSFont.boldSystemFont(ofSize: SmartAnnotationEditor.inlineTextFontSize(for: style))
        let measured = ("Test" as NSString).size(withAttributes: [.font: font])
        let lineHeight = max(measured.height, font.ascender - font.descender + font.leading)
        #expect(size.width == max(2, ceil(measured.width) + 2))
        #expect(size.height == max(10, ceil(lineHeight)))
        #expect(size.height < 28, "the typed box no longer keeps the empty-field floor")
    }

    @Test func typedTextAndFinalGlyphsShareTheSameTopLeadingAnchor() {
        let anchor = CGPoint(x: 0.3, y: 0.4)
        let size = SmartAnnotationEditor.inlineTextFieldSize(
            for: "Hello",
            style: .default(for: .text)
        )
        let frame = SmartAnnotationEditor.inlineTextFieldFrame(
            anchor: anchor,
            size: size
        )
        #expect(frame.origin == anchor)
        #expect(frame.maxY == anchor.y + size.height)
    }

    @Test func inlineTextFontMatchesTheRenderedImageAtAnyDisplayScale() {
        let style = SmartAnnotationStyle.default(for: .text)
        let imageWidth: CGFloat = 2_560
        let displayWidth: CGFloat = 800
        let font = SmartAnnotationEditor.inlineTextFontSize(
            for: style,
            imageWidth: imageWidth,
            displayWidth: displayWidth
        )
        let expected = max(18, imageWidth / 35)
            * max(0.75, min(1.5, style.lineWidth / 3))
            * displayWidth / imageWidth
        #expect(abs(font - expected) < 0.001)
    }

    @Test func draggingTheTextFieldHandleScalesTheTextWithItsBox() {
        let size = CGSize(width: 60, height: 24)
        let enlarged = SmartAnnotationEditor.inlineTextScale(
            startingScale: 1,
            fieldSize: size,
            translation: CGSize(width: 60, height: 24)
        )
        let reduced = SmartAnnotationEditor.inlineTextScale(
            startingScale: 1,
            fieldSize: size,
            translation: CGSize(width: -30, height: -12)
        )
        #expect(enlarged > 1.5)
        #expect(reduced < 0.8)
    }

    @Test @MainActor func undoRedoControlsTrackTheHistoryStacksNotTheAnnotationCount() throws {
        let bar = AreaSelectionActionBar { _ in }

        func buttons(in view: NSView) -> [NSButton] {
            view.subviews.flatMap { subview in
                (subview as? NSButton).map { [$0] } ?? buttons(in: subview)
            }
        }

        let eraserTooltip = AppText.value("scAnnotationEraser", language: .system)
        let undoTooltip = AppText.value("scUndo", language: .system)
        let redoTooltip = AppText.value("scRedo", language: .system)
        // Tools (including the eraser) are always visible; history controls are
        // visible too, just disabled until there is history.
        let eraserBefore = try #require(buttons(in: bar).first(where: { $0.toolTip == eraserTooltip }))
        let undoBefore = try #require(buttons(in: bar).first(where: { $0.toolTip == undoTooltip }))
        #expect(!eraserBefore.isHidden)
        #expect(!undoBefore.isEnabled)

        let model = SmartAnnotationModel(initialTool: .rectangle)
        bar.bindAnnotationSession(.init(model: model) { _ in })

        let undo = try #require(buttons(in: bar).first(where: { $0.toolTip == undoTooltip }))
        let redo = try #require(buttons(in: bar).first(where: { $0.toolTip == redoTooltip }))
        #expect(!undo.isEnabled)
        #expect(!redo.isEnabled)

        model.append(.rectangle(CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(undo.isEnabled)

        // The historical bug: erasing the last annotation emptied the array and
        // disabled Undo even though a snapshot remained. The button must stay
        // enabled, and using it must bring the rectangle back.
        model.removeAnnotation(at: 0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(model.annotations.isEmpty)
        #expect(undo.isEnabled, "erasing the last object still leaves an undoable step")
        undo.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(model.annotations.count == 1)
        #expect(redo.isEnabled)

        redo.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(model.annotations.isEmpty)
    }

    @Test @MainActor func eraserRemovesTheAnnotationUnderThePointerAsOneUndoableStep() {
        let model = SmartAnnotationModel(initialTool: .rectangle)
        model.append(.rectangle(CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3)))
        model.append(.rectangle(CGRect(x: 0.4, y: 0.4, width: 0.3, height: 0.3)))
        #expect(model.annotations.count == 2)

        model.removeAnnotation(at: 0)
        #expect(model.annotations.count == 1)

        // The eraser stroke is a single undo step, like iShot.
        model.undo()
        #expect(model.annotations.count == 2)
    }

    @Test @MainActor func removingTheLastCounterResetsTheSequence() {
        let model = SmartAnnotationModel(initialTool: .counter)
        let counter = model.nextCounter
        model.append(.counter(counter, CGPoint(x: 0.5, y: 0.5)))
        #expect(model.nextCounter == counter + 1)

        model.removeAnnotation(at: 0)
        #expect(model.nextCounter == 1)
    }

    @Test func doubleEscapeWithinWindowDismissesThePins() {
        let first = Date(timeIntervalSinceReferenceDate: 100)
        // 第一按下：仅记录时间点，不关闭任何贴图。
        #expect(!QuickAccessPinEscapeRouting.shouldDismissPins(lastEscapeAt: nil, now: first))
        // 0.8 秒窗口内的第二下：关闭全部贴图。
        #expect(QuickAccessPinEscapeRouting.shouldDismissPins(
            lastEscapeAt: first,
            now: first.addingTimeInterval(0.5)
        ))
        // 恰好在窗口边界上也算连按。
        #expect(QuickAccessPinEscapeRouting.shouldDismissPins(
            lastEscapeAt: first,
            now: first.addingTimeInterval(QuickAccessPinEscapeRouting.doublePressInterval)
        ))
        // 超出窗口：不关闭，重新开始计时。
        #expect(!QuickAccessPinEscapeRouting.shouldDismissPins(
            lastEscapeAt: first,
            now: first.addingTimeInterval(1.5)
        ))
    }

    @Test @MainActor func clipboardTextPinsGetTheirOwnUnzoomedSurface() {
        // The unified pin window hosts clipboard text as a card: it declares
        // itself unzoomable and grows with the text while keeping a floor so
        // the close/lock chrome always fits.
        let short = QuickAccessPinTextMetrics.baseSize(for: "hi")
        let long = QuickAccessPinTextMetrics.baseSize(
            for: String(repeating: "a much longer clipboard line ", count: 8)
        )
        #expect(short.width >= QuickAccessPinTextMetrics.minimumSize.width)
        #expect(short.height >= QuickAccessPinTextMetrics.minimumSize.height)
        #expect(long.height > short.height)
        #expect(long.width <= QuickAccessPinTextMetrics.maximumTextWidth + QuickAccessPinTextMetrics.horizontalPadding * 2 + 1)

        let state = QuickAccessPinWindowState(id: UUID(), text: "hi", baseSize: short)
        #expect(state.isText)
        #expect(!state.supportsZoom)
        #expect(state.applyZoomStep(0.5) == short)
    }

    @Test func barLayoutPlacesTheSingleHudBarAroundTheSelection() {
        let bounds = CGSize(width: 1_440, height: 900)
        let barSize = CGSize(width: 460, height: 38)

        func assertInsideScreen(_ frame: CGRect, name: String) {
            #expect(frame.minX >= AreaSelectionBarLayout.edgeMargin - 0.5, "\(name) minX")
            #expect(frame.minY >= AreaSelectionBarLayout.edgeMargin - 0.5, "\(name) minY")
            #expect(frame.maxX <= bounds.width - AreaSelectionBarLayout.edgeMargin + 0.5, "\(name) maxX")
            #expect(frame.maxY <= bounds.height - AreaSelectionBarLayout.edgeMargin + 0.5, "\(name) maxY")
        }

        // 屏幕中部的小选区：横栏贴在选区下方，水平居中。
        let centered = CGRect(x: 700, y: 430, width: 60, height: 40)
        let centeredBar = AreaSelectionBarLayout.resolve(
            selectionRect: centered, barSize: barSize, bounds: bounds
        )
        #expect(centeredBar.midX == centered.midX)
        #expect(centeredBar.maxY <= centered.minY)
        assertInsideScreen(centeredBar, name: "centered")

        // 贴屏幕底部：下方放不下，翻到选区上方。
        let nearBottom = CGRect(x: 700, y: 8, width: 60, height: 40)
        let above = AreaSelectionBarLayout.resolve(
            selectionRect: nearBottom, barSize: barSize, bounds: bounds
        )
        #expect(above.minY >= nearBottom.maxY)
        assertInsideScreen(above, name: "near bottom")

        // 贴屏幕右缘的小选区：水平方向夹回屏幕内。
        let rightEdge = CGRect(x: 1_380, y: 430, width: 50, height: 40)
        let clamped = AreaSelectionBarLayout.resolve(
            selectionRect: rightEdge, barSize: barSize, bounds: bounds
        )
        assertInsideScreen(clamped, name: "right edge")

        // 近全屏选区：上下都没有空间，操作栏收进选区内侧而非骑跨边框。
        let huge = CGRect(x: 8, y: 8, width: 1_424, height: 884)
        let inside = AreaSelectionBarLayout.resolve(
            selectionRect: huge, barSize: barSize, bounds: bounds
        )
        #expect(inside.minY >= huge.minY + AreaSelectionBarLayout.insideInset)
        #expect(inside.maxY <= huge.maxY)
        assertInsideScreen(inside, name: "huge")
    }

    @Test func roundedCornerOutputKeepsTheCanvasSizeWhileShadowExpandsIt() throws {
        let source = image(width: 40, height: 30)

        let rounded = try #require(SmartCaptureOutputStyling.roundedCorners(source, radius: 8))
        #expect(rounded.width == source.width)
        #expect(rounded.height == source.height)

        let styled = SmartCaptureOutputStyling.apply(
            to: source,
            style: SmartCaptureOutputStyle(roundedCorners: true, cornerRadius: 6, shadow: true),
            scaleFactor: 2
        )
        // The 18pt shadow padding at 2× expands the canvas on both axes.
        #expect(styled.width == source.width + 72)
        #expect(styled.height == source.height + 72)

        let untouched = SmartCaptureOutputStyling.apply(
            to: source,
            style: .inactive,
            scaleFactor: 2
        )
        #expect(untouched == source)
    }

    private func pixelComponents(
        in image: CGImage,
        x: Int,
        y: Int
    ) -> (red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        let rep = NSBitmapImageRep(cgImage: image)
        guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
            return (0, 0, 0, 0)
        }
        return (color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent)
    }

    private func windowCandidate(
        id: CGWindowID,
        frame: CGRect,
        displayID: CGDirectDisplayID,
        ownerPID: Int32? = 100
    ) -> WindowSelectionCandidate {
        WindowSelectionCandidate(
            target: WindowCaptureTarget(
                windowID: id,
                frame: frame,
                displayID: displayID,
                title: "Window \(id)",
                bundleIdentifier: "com.example.window\(id)",
                ownerPID: ownerPID
            ),
            ownerName: "Example",
            windowLayer: 0
        )
    }

    private func keyEvent(
        windowNumber: Int,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = [],
        characters: String,
        type: NSEvent.EventType = .keyDown
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    @Test func shadowFollowsTheAlphaSilhouetteAndKeepsTransparentInterior() throws {
        let transparent = image(
            width: 40,
            height: 30,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0)
        )
        let transparentShadow = try #require(
            SmartCaptureOutputStyling.apply(
                to: transparent,
                style: SmartCaptureOutputStyle(roundedCorners: false, cornerRadius: 0, shadow: true),
                scaleFactor: 2
            )
        )
        #expect(transparentShadow.width == transparent.width + 72)
        #expect(transparentShadow.height == transparent.height + 72)
        #expect(pixelComponents(in: transparentShadow, x: transparentShadow.width / 2, y: transparentShadow.height / 2).alpha == 0)

        let light = image(
            width: 40,
            height: 30,
            color: CGColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1)
        )
        let styled = SmartCaptureOutputStyling.apply(
            to: light,
            style: SmartCaptureOutputStyle(roundedCorners: true, cornerRadius: 6, shadow: true),
            scaleFactor: 2
        )
        let center = pixelComponents(in: styled, x: styled.width / 2, y: styled.height / 2)
        #expect(center.alpha > 0.99)
        #expect(center.red > 0.85)
        let corners = [
            (36, 36), (styled.width - 37, 36),
            (36, styled.height - 37), (styled.width - 37, styled.height - 37),
        ]
        for (x, y) in corners {
            #expect(
                pixelComponents(in: styled, x: x, y: y).alpha < 0.95,
                "a rounded transparent corner must not be filled with opaque black"
            )
        }
    }

    @Test func crossDisplayRefreshIsAtomicAndRejectsPartialFrames() throws {
        let oldLeft = FrozenDisplaySnapshot(
            displayID: 1,
            screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
            scaleFactor: 1,
            colorSpaceName: nil,
            image: image(width: 100, height: 100, color: CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        )
        let oldRight = FrozenDisplaySnapshot(
            displayID: 2,
            screenFrame: CGRect(x: 100, y: 0, width: 100, height: 100),
            scaleFactor: 1,
            colorSpaceName: nil,
            image: image(width: 100, height: 100, color: CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        )
        let newLeft = FrozenDisplaySnapshot(
            displayID: 1,
            screenFrame: oldLeft.screenFrame,
            scaleFactor: 1,
            colorSpaceName: nil,
            image: image(width: 100, height: 100, color: CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        )
        let newRight = FrozenDisplaySnapshot(
            displayID: 2,
            screenFrame: oldRight.screenFrame,
            scaleFactor: 1,
            colorSpaceName: nil,
            image: image(width: 100, height: 100, color: CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        )
        let session = FrozenAreaCaptureSession.fromSnapshots([oldLeft, oldRight])

        #expect(!session.replaceSnapshots([newLeft]))
        let retainedLeft = try #require(session.backdrop(for: 1)?.image)
        let retainedRight = try #require(session.backdrop(for: 2)?.image)
        #expect(pixelComponents(in: retainedLeft, x: 50, y: 50).blue > 0.9)
        #expect(pixelComponents(in: retainedRight, x: 50, y: 50).blue > 0.9)

        #expect(session.replaceSnapshots([newLeft, newRight]))
        let refreshedLeft = try #require(session.backdrop(for: 1)?.image)
        let refreshedRight = try #require(session.backdrop(for: 2)?.image)
        #expect(pixelComponents(in: refreshedLeft, x: 50, y: 50).red > 0.9)
        #expect(pixelComponents(in: refreshedRight, x: 50, y: 50).red > 0.9)
    }

    @Test func displayCoverageDistinguishesDisconnectedFromTemporarilyUnavailableDisplays() {
        do {
            try SnapzyDisplaySnapshotCoverage.validate(
                requested: [1, 2],
                captured: [1],
                availableDisplayIDs: [1, 2],
                language: .english
            )
            Issue.record("a missing captured display must fail")
        } catch let error as SnapzyDisplaySnapshotError {
            #expect(error == .displaysTemporarilyUnavailable([2], language: .english))
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        do {
            try SnapzyDisplaySnapshotCoverage.validate(
                requested: [1, 2],
                captured: [1],
                availableDisplayIDs: [1],
                language: .simplifiedChinese
            )
            Issue.record("a disconnected display must fail")
        } catch let error as SnapzyDisplaySnapshotError {
            #expect(error == .displayDisconnected([2], language: .simplifiedChinese))
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        #expect(throws: Never.self) {
            try SnapzyDisplaySnapshotCoverage.validate(
                requested: [1, 2],
                captured: [1, 2],
                availableDisplayIDs: [1, 2],
                language: .english
            )
        }
    }

    @Test func shareableContentRetryIsBoundedAndStopsOnPermissionOrCancellation() async throws {
        actor Attempts {
            var prefetched = 0
            var fresh = 0
            func bumpPrefetched() { prefetched += 1 }
            func bumpFresh() { fresh += 1 }
        }
        struct SampleError: Error, Sendable {}

        #expect(ShareableContentRetryPolicy.maximumAttempts == 2)

        let successAttempts = Attempts()
        let value: Int = try await ShareableContentRetryPolicy.load(
            prefetched: {
                await successAttempts.bumpPrefetched()
                throw SampleError()
            },
            freshQuery: {
                await successAttempts.bumpFresh()
                return 42
            },
            preflightPermission: { true },
            waitBeforeRetry: {}
        )
        #expect(value == 42)
        #expect(await successAttempts.prefetched == 1)
        #expect(await successAttempts.fresh == 1)

        let failingAttempts = Attempts()
        do {
            _ = try await ShareableContentRetryPolicy.load(
                prefetched: {
                    await failingAttempts.bumpPrefetched()
                    throw SampleError()
                },
                freshQuery: {
                    await failingAttempts.bumpFresh()
                    throw SampleError()
                },
                preflightPermission: { true },
                waitBeforeRetry: {}
            ) as Int
            Issue.record("persistent failures must surface")
        } catch let error as ShareableContentLoadError {
            #expect(error == .unavailable)
        }
        #expect(await failingAttempts.prefetched == 1)
        #expect(await failingAttempts.fresh == 1, "only one bounded fresh retry is allowed")

        let permissionAttempts = Attempts()
        do {
            _ = try await ShareableContentRetryPolicy.load(
                prefetched: {
                    await permissionAttempts.bumpPrefetched()
                    throw SampleError()
                },
                freshQuery: {
                    await permissionAttempts.bumpFresh()
                    return 7
                },
                preflightPermission: { false },
                waitBeforeRetry: {}
            ) as Int
            Issue.record("missing permission must surface separately")
        } catch let error as ShareableContentLoadError {
            #expect(error == .permissionRequired)
        }
        #expect(await permissionAttempts.fresh == 0)

        let cancelAttempts = Attempts()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let task = Task { () -> Int in
            try await ShareableContentRetryPolicy.load(
                prefetched: {
                    continuation.yield()
                    try await Task.sleep(for: .seconds(30))
                    return 1
                },
                freshQuery: {
                    await cancelAttempts.bumpFresh()
                    return 2
                },
                preflightPermission: { true },
                waitBeforeRetry: {}
            )
        }
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("cancellation must abort the query")
        } catch is CancellationError {
        } catch {
            Issue.record("unexpected cancellation error: \(error)")
        }
        #expect(await cancelAttempts.fresh == 0)
    }

    @Test @MainActor func loadingWindowClickRemembersTheOriginalPointAndDeliversOnce() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main, let displayID = screen.displayID else { return }
        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let overlay = window.overlayView
        let recorder = OverlaySelectionRecorder()
        overlay.delegate = recorder
        overlay.setLivePassthroughInputEnabled(true)
        overlay.setInteractionMode(.applicationWindow)
        overlay.setWindowSelectionSnapshot(nil, state: .loading)

        let pointA = CGPoint(x: screen.frame.minX + 120, y: screen.frame.minY + 120)
        let pointB = CGPoint(x: screen.frame.minX + 420, y: screen.frame.minY + 320)
        let frameA = CGRect(x: pointA.x - 20, y: pointA.y - 20, width: 180, height: 140)
        let frameB = CGRect(x: pointB.x - 20, y: pointB.y - 20, width: 180, height: 140)
        let candidateA = windowCandidate(id: 11, frame: frameA, displayID: displayID)
        let candidateB = windowCandidate(id: 22, frame: frameB, displayID: displayID)

        overlay.handleLivePassthroughMouseDown(atScreenPoint: pointA)
        overlay.handleLivePassthroughMouseDragged(atScreenPoint: pointB)
        overlay.handleLivePassthroughMouseUp(atScreenPoint: pointB)
        overlay.setWindowSelectionSnapshot(
            WindowSelectionSnapshot(orderedCandidates: [candidateA, candidateB]),
            state: .ready
        )
        #expect(recorder.selectedWindows == [candidateA.target])
        #expect(recorder.manualBegan.isEmpty)

        overlay.setWindowSelectionSnapshot(
            WindowSelectionSnapshot(orderedCandidates: [candidateA, candidateB]),
            state: .ready
        )
        #expect(recorder.selectedWindows.count == 1)
    }

    @Test @MainActor func loadingWindowMissOrFailureEntersManualSelectionAtTheOriginalClick() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main, let displayID = screen.displayID else { return }
        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let overlay = window.overlayView
        let recorder = OverlaySelectionRecorder()
        overlay.delegate = recorder
        overlay.setLivePassthroughInputEnabled(true)
        overlay.setInteractionMode(.applicationWindow)

        let click = CGPoint(x: screen.frame.minX + 180, y: screen.frame.minY + 160)
        let expectedLocal = overlay.convert(window.convertPoint(fromScreen: click), from: nil)

        overlay.setWindowSelectionSnapshot(nil, state: .loading)
        overlay.handleLivePassthroughMouseDown(atScreenPoint: click)
        overlay.handleLivePassthroughMouseUp(atScreenPoint: click)
        overlay.setWindowSelectionSnapshot(WindowSelectionSnapshot(orderedCandidates: []), state: .ready)
        #expect(recorder.selectedWindows.isEmpty)
        #expect(recorder.manualBegan == [expectedLocal])

        recorder.manualBegan.removeAll()
        overlay.setInteractionMode(.applicationWindow)
        overlay.setWindowSelectionSnapshot(nil, state: .loading)
        overlay.handleLivePassthroughMouseDown(atScreenPoint: click)
        overlay.handleLivePassthroughMouseUp(atScreenPoint: click)
        overlay.setWindowSelectionSnapshot(nil, state: .failed)
        #expect(recorder.selectedWindows.isEmpty)
        #expect(recorder.manualBegan == [expectedLocal])

        recorder.manualBegan.removeAll()
        overlay.setInteractionMode(.applicationWindow)
        overlay.setWindowSelectionSnapshot(nil, state: .loading)
        overlay.handleLivePassthroughMouseDown(atScreenPoint: click)
        overlay.setWindowSelectionSnapshot(nil, state: .failed)
        let drag = CGPoint(x: click.x + 120, y: click.y + 80)
        overlay.handleLivePassthroughMouseDragged(atScreenPoint: drag)
        overlay.handleLivePassthroughMouseUp(atScreenPoint: drag)
        #expect(recorder.manualBegan == [expectedLocal])
        #expect(recorder.manualChanged.count == 1)
        #expect(recorder.manualEnded.count == 1)

        _ = displayID
    }

    @Test @MainActor func returnKeyStagesOneApplicationWindowClickWhileLoading() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main, let displayID = screen.displayID else { return }
        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let overlay = window.overlayView
        let recorder = OverlaySelectionRecorder()
        overlay.delegate = recorder
        overlay.setLivePassthroughInputEnabled(true)
        overlay.setInteractionMode(.applicationWindow)
        overlay.setWindowSelectionSnapshot(nil, state: .loading)

        let pointer = CGPoint(x: screen.frame.minX + 240, y: screen.frame.minY + 220)
        overlay.handleLivePassthroughMouseMoved(atScreenPoint: pointer)
        let candidate = windowCandidate(
            id: 33,
            frame: CGRect(x: pointer.x - 30, y: pointer.y - 30, width: 180, height: 140),
            displayID: displayID
        )
        overlay.keyDown(with: try keyEvent(windowNumber: window.windowNumber, keyCode: UInt16(kVK_Return), characters: "\r"))
        overlay.setWindowSelectionSnapshot(
            WindowSelectionSnapshot(orderedCandidates: [candidate]),
            state: .ready
        )
        #expect(recorder.selectedWindows == [candidate.target])
        #expect(recorder.manualBegan.isEmpty)
    }

    @Test @MainActor func activeRefreshReplacesVisibleBackdropWhileLateFirstFrameStaysDeferred() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main, let displayID = screen.displayID else { return }
        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let overlay = window.overlayView
        let selection = CGRect(
            x: screen.frame.minX + 120,
            y: screen.frame.minY + 120,
            width: 180,
            height: 120
        )
        overlay.showSelectionResult(screenRect: selection, showsActions: true, actionHandler: { _ in })
        let late = AreaSelectionBackdrop(
            displayID: displayID,
            image: image(width: 4, height: 4),
            scaleFactor: 1
        )
        overlay.applyBackdrop(late)
        #expect(overlay.testSnapshotLayer.contents == nil)

        let refreshed = AreaSelectionBackdrop(
            displayID: displayID,
            image: image(width: 8, height: 8, color: CGColor(red: 1, green: 0, blue: 0, alpha: 1)),
            scaleFactor: 2
        )
        overlay.applyRefreshedBackdrop(refreshed)
        #expect(overlay.testSnapshotLayer.contents != nil)
        #expect(overlay.testCurrentBackdropImage?.width == 8)
        overlay.hideSelectionResult()
        #expect(overlay.testCurrentBackdropImage?.width == 8, "the stale late frame must not overwrite the refreshed frame")

        overlay.showSelectionResult(screenRect: selection, showsActions: true, actionHandler: { _ in })
        window.setReceivesKeyboardInput(true)
        window.setPanelHiddenForRefresh(true)
        window.setPanelHiddenForRefresh(false)
        #expect(window.testPresentationEvents.contains("orderFrontRegardless"))
        #expect(window.testPresentationEvents.contains("makeKey"))
    }

    @Test @MainActor func firstFrameRecalculatesFinalizedPixelSizeWithoutSwappingTheBackdrop() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main, let displayID = screen.displayID else { return }
        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let overlay = window.overlayView
        let selection = CGRect(
            x: screen.frame.minX + 120,
            y: screen.frame.minY + 120,
            width: 180,
            height: 120
        )
        overlay.showSelectionResult(screenRect: selection, showsActions: true, actionHandler: { _ in })
        #expect(overlay.testSelectionDimensionText?.contains("pt") == true)
        overlay.applyBackdrop(AreaSelectionBackdrop(
            displayID: displayID,
            image: image(width: 8, height: 8),
            scaleFactor: 2
        ))
        #expect(overlay.testSnapshotLayer.contents == nil)
        overlay.updateFinalizedPixelSize(CGSize(width: 360, height: 240))
        #expect(overlay.testSelectionDimensionText?.contains("360 × 240 px") == true)
        #expect(overlay.testSnapshotLayer.contents == nil)
    }

    @Test @MainActor func draggingToolbarCannotCoverTheSideActionRail() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }
        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let selection = CGRect(
            x: screen.frame.minX + screen.frame.width * 0.42,
            y: screen.frame.minY + screen.frame.height * 0.35,
            width: screen.frame.width * 0.24,
            height: screen.frame.height * 0.2
        )
        window.overlayView.showSelectionResult(
            screenRect: selection,
            showsActions: true,
            actionHandler: { _ in }
        )
        let cards = window.overlayView.subviews.compactMap { $0 as? AreaSelectionActionBar }
        let deck = try #require(cards.first {
            $0.chipButtons.contains { $0.toolTip == AppText.value("scAnnotationRectangle", language: .system) }
        })
        let rail = try #require(cards.first {
            $0.chipButtons.contains { $0.toolTip == AppText.value("scPin", language: .system) }
        })
        let dragTitle = AppText.value("scToolDragBar", language: .system)
        func allSubviews(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(allSubviews)
        }
        let handle = try #require(allSubviews(deck).first { $0.toolTip == dragTitle })
        let start = handle.convert(handle.bounds, to: window.contentView).origin
        let destination = NSPoint(
            x: start.x + rail.frame.midX - deck.frame.midX,
            y: start.y + rail.frame.midY - deck.frame.midY
        )
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1
            ))
        }
        handle.mouseDown(with: try event(.leftMouseDown, at: start))
        handle.mouseDragged(with: try event(.leftMouseDragged, at: destination))
        handle.mouseUp(with: try event(.leftMouseUp, at: destination))

        #expect(!deck.frame.intersects(rail.frame), "dragging the tool deck must leave the action rail clickable")
        #expect(deck.frame.minX >= AreaSelectionBarLayout.edgeMargin - 0.5)
        #expect(deck.frame.minY >= AreaSelectionBarLayout.edgeMargin - 0.5)
        #expect(deck.frame.maxX <= window.overlayView.bounds.width - AreaSelectionBarLayout.edgeMargin + 0.5)
        #expect(deck.frame.maxY <= window.overlayView.bounds.height - AreaSelectionBarLayout.edgeMargin + 0.5)
    }

    @Test @MainActor func plainCRoutesColorCopyOnlyWhenMagnifierIsActiveAndNoTextIsEdited() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main, let displayID = screen.displayID else { return }
        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let overlay = window.overlayView
        overlay.setInteractionMode(.manualRegion)
        var copyCalls = 0
        overlay.testCopyColorEffect = {
            copyCalls += 1
            return true
        }
        let plainC = try keyEvent(windowNumber: window.windowNumber, keyCode: 8, characters: "c")
        #expect(!overlay.copyMagnifierColorIfActive(for: plainC))
        #expect(copyCalls == 0)

        overlay.applyBackdrop(AreaSelectionBackdrop(
            displayID: displayID,
            image: image(width: 4, height: 4, color: CGColor(red: 1, green: 0, blue: 0, alpha: 1)),
            scaleFactor: 1
        ))
        overlay.testMagnifierShowsColorPanel = true
        overlay.testMagnifierZoom = 4
        overlay.testTreatsMouseAsOver = true
        overlay.testUpdateMagnifier(at: CGPoint(x: 10, y: 10))
        #expect(overlay.testMagnifierLastHexColor != nil)
        #expect(overlay.copyMagnifierColorIfActive(for: plainC))
        #expect(copyCalls == 1)
        let commandC = try keyEvent(windowNumber: window.windowNumber, keyCode: 8, modifiers: .command, characters: "c")
        #expect(!overlay.copyMagnifierColorIfActive(for: commandC))
        #expect(copyCalls == 1)
        overlay.keyDown(with: plainC)
        #expect(copyCalls == 2)

        let textView = NSTextView(frame: .zero)
        overlay.addSubview(textView)
        if window.makeFirstResponder(textView) {
            #expect(!overlay.copyMagnifierColorIfActive(for: plainC))
        }
        #expect(!L10n.ScreenCapture.magnifierCopyColorHintSuffixText(language: .english).contains("⌘C"))
        #expect(!L10n.ScreenCapture.magnifierCopyColorHintSuffixText(language: .simplifiedChinese).contains("⌘C"))
    }

    @Test func selectionHintsFollowTheRequestedLanguageAndNeverExposeKeys() {
        let zhLoading = L10n.ScreenCapture.windowSelectionLoadingHintText(language: .simplifiedChinese)
        let enLoading = L10n.ScreenCapture.windowSelectionLoadingHintText(language: .english)
        #expect(zhLoading != enLoading)
        #expect(!zhLoading.contains("scWindow"))
        #expect(!enLoading.contains("scWindow"))

        let zhMode = L10n.ScreenCapture.applicationModeHint("⌃⌘A", language: .simplifiedChinese)
        let enMode = L10n.ScreenCapture.applicationModeHint("⌃⌘A", language: .english)
        #expect(zhMode != enMode)
        #expect(zhMode.contains("⌃⌘A"))
        #expect(enMode.contains("⌃⌘A"))
        #expect(!enMode.contains("(shortcut)"))
        #expect(L10n.ScreenCapture.manualModeHint("⌥⌘4", language: .english).contains("⌥⌘4"))
    }

    @Test func frozenCropErrorsFollowTheRequestedLanguage() throws {
        let snapshot = FrozenDisplaySnapshot(
            displayID: 1,
            screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
            scaleFactor: 1,
            colorSpaceName: nil,
            image: image(width: 100, height: 100)
        )
        let session = FrozenAreaCaptureSession.fromSnapshot(snapshot)
        let outside = AreaSelectionResult(
            target: .rect(CGRect(x: 200, y: 200, width: 20, height: 20)),
            displayID: 1,
            mode: .screenshot
        )
        func message(_ language: AppLanguage) -> String {
            do {
                _ = try session.cropImage(for: outside, language: language)
                return ""
            } catch {
                return error.localizedDescription
            }
        }
        let zh = message(.simplifiedChinese)
        let en = message(.english)
        #expect(zh != en)
        #expect(zh.contains("显示器"))
        #expect(en.lowercased().contains("display"))
    }

    @Test func windowCaptureNeverFallsBackToAnUnconfirmedDesktopRect() {
        #expect(
            WindowCaptureImagePath.resolve(targetKind: .normal, hasShareableWindow: false)
                == .unavailable
        )
        #expect(
            WindowCaptureImagePath.resolve(targetKind: .normal, hasShareableWindow: true)
                == .screenCaptureKit
        )
        #expect(
            WindowCaptureImagePath.resolve(
                targetKind: .menuBarPopover,
                hasShareableWindow: false,
                hasRetainedMenuBarPopover: true
            ) == .retainedMenuBarPopover
        )
        #expect(
            WindowCaptureImagePath.resolve(
                targetKind: .menuBarPopover,
                hasShareableWindow: false,
                hasRetainedMenuBarPopover: false
            ) == .coreGraphicsWindow
        )
        #expect(WindowCaptureSelectionPolicy.matchesTargetWindow(ownerPID: 100, isOnScreen: true, expectedOwnerPID: 100))
        #expect(!WindowCaptureSelectionPolicy.matchesTargetWindow(ownerPID: 200, isOnScreen: true, expectedOwnerPID: 100))
        #expect(!WindowCaptureSelectionPolicy.matchesTargetWindow(ownerPID: 100, isOnScreen: false, expectedOwnerPID: 100))
        #expect(!WindowCaptureSelectionPolicy.matchesTargetWindow(ownerPID: nil, isOnScreen: true, expectedOwnerPID: 100))
        #expect(WindowCaptureSelectionPolicy.matchesTargetWindow(ownerPID: 100, isOnScreen: true, expectedOwnerPID: nil))
    }

    @Test @MainActor func diagnosticLoggerForwardsMessages() {
        #if DEBUG
        var lines: [String] = []
        DiagnosticLogger.testSink = { lines.append($0) }
        defer { DiagnosticLogger.testSink = nil }
        DiagnosticLogger.shared.log(.debug, .capture, "hello", context: ["k": "v"])
        DiagnosticLogger.shared.logError(.capture, NSError(domain: "test", code: 1), "failed")
        #expect(lines.count == 2)
        #expect(lines[0].contains("hello"))
        #expect(lines[0].contains("k=v"))
        #expect(lines[1].contains("failed"))
        #endif
    }

    @Test @MainActor func holdingQuestionMarkShowsStageHelpAndTextInputWins() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }
        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let overlay = window.overlayView
        overlay.setInteractionMode(.manualRegion)
        let questionDown = try keyEvent(
            windowNumber: window.windowNumber,
            keyCode: 44,
            modifiers: .shift,
            characters: "?",
            type: .keyDown
        )
        let questionUp = try keyEvent(
            windowNumber: window.windowNumber,
            keyCode: 44,
            modifiers: .shift,
            characters: "?",
            type: .keyUp
        )

        overlay.keyDown(with: questionDown)
        let selectionHelp = overlay.testModeHintText
        #expect(selectionHelp == L10n.ScreenCapture.selectionHelpHintText(language: overlay.language))
        overlay.keyUp(with: questionUp)
        #expect(overlay.testModeHintText == nil, "releasing ? must hide the help hint")

        overlay.selectionMode = .scrollingCapture
        overlay.keyDown(with: questionDown)
        #expect(overlay.testModeHintText == L10n.ScreenCapture.scrollingHelpHintText(language: overlay.language))
        #expect(overlay.testModeHintText != selectionHelp)
        overlay.keyUp(with: questionUp)

        overlay.selectionMode = .screenshot
        let selection = CGRect(
            x: screen.frame.minX + 100,
            y: screen.frame.minY + 100,
            width: 180,
            height: 120
        )
        overlay.showSelectionResult(screenRect: selection, showsActions: true, actionHandler: { _ in })
        overlay.keyDown(with: questionDown)
        #expect(overlay.testModeHintText == L10n.ScreenCapture.resultHelpHintText(language: overlay.language))
        overlay.keyUp(with: questionUp)

        overlay.showEmbeddedAnnotationEditor(NSView(frame: .zero), screenRect: selection, showsToolbar: false)
        overlay.keyDown(with: questionDown)
        #expect(overlay.testModeHintText == L10n.ScreenCapture.annotationHelpHintText(language: overlay.language))
        overlay.keyUp(with: questionUp)

        overlay.showSelectionResult(screenRect: selection, showsActions: true, actionHandler: { _ in })
        overlay.isTextEditingProvider = { true }
        overlay.keyDown(with: questionDown)
        #expect(overlay.testModeHintText == nil, "text editing must keep ? for the editor")
        overlay.isTextEditingProvider = nil

        let textView = NSTextView(frame: .zero)
        overlay.addSubview(textView)
        if window.makeFirstResponder(textView) {
            overlay.keyDown(with: questionDown)
            #expect(overlay.testModeHintText == nil)
        }
    }

    @Test func helpHintsDistinguishStagesAndLanguages() {
        let zhHints = [
            L10n.ScreenCapture.selectionHelpHintText(language: .simplifiedChinese),
            L10n.ScreenCapture.applicationHelpHintText(language: .simplifiedChinese),
            L10n.ScreenCapture.scrollingHelpHintText(language: .simplifiedChinese),
            L10n.ScreenCapture.annotationHelpHintText(language: .simplifiedChinese),
            L10n.ScreenCapture.resultHelpHintText(language: .simplifiedChinese),
            L10n.ScreenCapture.recordingHelpHintText(language: .simplifiedChinese),
        ]
        let enHints = [
            L10n.ScreenCapture.selectionHelpHintText(language: .english),
            L10n.ScreenCapture.applicationHelpHintText(language: .english),
            L10n.ScreenCapture.scrollingHelpHintText(language: .english),
            L10n.ScreenCapture.annotationHelpHintText(language: .english),
            L10n.ScreenCapture.resultHelpHintText(language: .english),
            L10n.ScreenCapture.recordingHelpHintText(language: .english),
        ]
        #expect(Set(zhHints).count == zhHints.count)
        #expect(Set(enHints).count == enHints.count)
        for (zh, en) in zip(zhHints, enHints) {
            #expect(zh != en)
            #expect(!zh.contains("scHelp"))
            #expect(!en.contains("scHelp"))
            #expect(zh.contains("Esc"))
            #expect(en.contains("Esc"))
        }
    }

    @Test func pixelNudgeUsesOnePhysicalPixelAndKeepsShrinkExpandSemantics() {
        let rect = CGRect(x: 100, y: 100, width: 200, height: 120)
        #expect(SelectionNudgePolicy.adjustedRect(rect, direction: .left, modifiers: [], scaleFactor: 2)
            == CGRect(x: 99, y: 100, width: 200, height: 120))
        #expect(SelectionNudgePolicy.adjustedRect(rect, direction: .left, modifiers: [.pixelFine], scaleFactor: 2)
            == CGRect(x: 99.5, y: 100, width: 200, height: 120))
        #expect(SelectionNudgePolicy.adjustedRect(rect, direction: .left, modifiers: [.pixelFine, .shrink], scaleFactor: 2)
            == CGRect(x: 100, y: 100, width: 199.5, height: 120))
        #expect(SelectionNudgePolicy.adjustedRect(rect, direction: .right, modifiers: [.pixelFine, .expand], scaleFactor: 2)
            == CGRect(x: 99.5, y: 100, width: 200.5, height: 120))
        #expect(SelectionNudgePolicy.adjustedRect(rect, direction: .up, modifiers: [.pixelFine, .expand], scaleFactor: 2)
            == CGRect(x: 100, y: 99.5, width: 200, height: 120.5))

        let minimum = CGRect(x: 0, y: 0, width: 4, height: 4)
        #expect(SelectionNudgePolicy.adjustedRect(minimum, direction: .left, modifiers: [.shrink], scaleFactor: 2) == nil)
        #expect(SelectionNudgePolicy.adjustedRect(minimum, direction: .left, modifiers: [.expand], scaleFactor: 2)
            == CGRect(x: 0, y: 0, width: 5, height: 4))
        #expect(SelectionNudgeDirection(keyCode: 123) == .left)
        #expect(SelectionNudgeDirection(keyCode: 126) == .up)
        #expect(SelectionNudgeDirection(keyCode: 0) == nil)
        let flags = SelectionNudgeModifiers(eventFlags: [.option, .shift])
        #expect(flags.contains(.pixelFine))
        #expect(flags.contains(.shrink))
        #expect(!flags.contains(.expand))
    }

    @Test @MainActor func compactEmbeddedEditorFitsNarrowOverlayAndCrossDisplayKeepsUnifiedFrame() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }
        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer { window.close() }
        let overlay = window.overlayView

        overlay.updateBounds(CGRect(x: 0, y: 0, width: 320, height: 400))
        let narrowSelection = CGRect(
            x: screen.frame.minX + 40,
            y: screen.frame.minY + 40,
            width: 200,
            height: 120
        )
        overlay.showSelectionResult(screenRect: narrowSelection, showsActions: true, actionHandler: { _ in })
        let compactEditor = NSView(frame: .zero)
        overlay.showEmbeddedAnnotationEditor(compactEditor, screenRect: narrowSelection, showsToolbar: true)
        #expect(compactEditor.frame.width == 320)
        #expect(compactEditor.frame.minX >= 0)
        #expect(compactEditor.frame.maxX <= overlay.bounds.width + 0.5)

        overlay.updateBounds(CGRect(origin: .zero, size: screen.frame.size))
        let crossDisplaySelection = CGRect(
            x: screen.frame.minX - 120,
            y: screen.frame.minY + 100,
            width: 300,
            height: 150
        )
        overlay.showSelectionResult(screenRect: crossDisplaySelection, showsActions: true, actionHandler: { _ in })
        let inlineEditor = NSView(frame: .zero)
        overlay.showEmbeddedAnnotationEditor(inlineEditor, screenRect: crossDisplaySelection, showsToolbar: false)
        #expect(inlineEditor.frame.minX == -120)
        #expect(inlineEditor.frame.width == 300)
        #expect(inlineEditor.frame.height == 150)
    }

    @Test @MainActor func windowAndInlineEditorLanguageFollowSettings() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { return }
        let window = AreaSelectionWindow(screen: screen, pooled: true)
        defer {
            window.setLanguage(.system)
            window.close()
        }
        let overlay = window.overlayView

        window.setLanguage(.simplifiedChinese)
        #expect(overlay.language == .simplifiedChinese)
        #expect(overlay.testMagnifierLanguage == .simplifiedChinese)
        overlay.setAllowsApplicationWindowSelection(true)
        overlay.setInteractionMode(.applicationWindow)
        overlay.setWindowSelectionSnapshot(nil, state: .loading)
        #expect(overlay.testModeHintText == L10n.ScreenCapture.windowSelectionLoadingHintText(language: .simplifiedChinese))

        window.setLanguage(.english)
        #expect(overlay.language == .english)
        #expect(overlay.testMagnifierLanguage == .english)
        #expect(overlay.testModeHintText == L10n.ScreenCapture.windowSelectionLoadingHintText(language: .english))

        let selection = CGRect(
            x: screen.frame.minX + 120,
            y: screen.frame.minY + 120,
            width: 180,
            height: 120
        )
        overlay.showSelectionResult(screenRect: selection, showsActions: true, actionHandler: { _ in })
        let englishDeck = try #require(overlay.subviews.compactMap { $0 as? AreaSelectionActionBar }.first {
            $0.chipButtons.contains { $0.toolTip == AppText.value("scAnnotationRectangle", language: .english) }
        })
        window.setLanguage(.simplifiedChinese)
        let chineseDeck = try #require(overlay.subviews.compactMap { $0 as? AreaSelectionActionBar }.first {
            $0.chipButtons.contains { $0.toolTip == AppText.value("scAnnotationRectangle", language: .simplifiedChinese) }
        })
        #expect(chineseDeck !== englishDeck)

        let editor = NSHostingView(rootView: SmartAnnotationEditor(
            image: image(width: 100, height: 80),
            language: .english,
            model: SmartAnnotationModel(initialTool: .rectangle),
            embedded: true,
            showsToolbar: false,
            embeddedCanvasSize: selection.size,
            onCancel: {},
            onComplete: {}
        ))
        overlay.showEmbeddedAnnotationEditor(editor, screenRect: selection, showsToolbar: false)
        #expect(overlay.language == .english)
        #expect(overlay.testMagnifierLanguage == .english)
        #expect(editor.rootView.language == .english)
        window.setLanguage(.simplifiedChinese)
        #expect(overlay.language == .simplifiedChinese)
        #expect(editor.rootView.language == .simplifiedChinese)
    }
}

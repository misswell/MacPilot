import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import MacPilot

/// Coverage for the source-migrated Snapzy QuickAccess preview flow.
struct QuickAccessTests {
    private func image(width: Int, height: Int) -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    @MainActor
    @Test func tempCaptureSaveProducesAPngInsideTheTempDirectory() throws {
        let manager = TempCaptureManager.shared
        guard let url = manager.saveScreenshot(image(width: 40, height: 30)) else {
            Issue.record("temp screenshot save failed")
            return
        }
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(manager.isTempFile(url))
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(url.pathExtension.lowercased() == "png")
        #expect(try Data(contentsOf: url).isEmpty == false)
    }

    @MainActor
    @Test func quickAccessItemRoundTripsScreenshotAndVideoTypes() {
        let fileURL = URL(fileURLWithPath: "/tmp/preview.png")
        let screenshot = QuickAccessItem(url: fileURL, thumbnail: NSImage(size: NSSize(width: 10, height: 10)))
        #expect(screenshot.itemType == .screenshot)
        #expect(screenshot.isVideo == false)

        let video = QuickAccessItem(
            url: fileURL,
            thumbnail: NSImage(size: NSSize(width: 10, height: 10)),
            duration: 12.5
        )
        #expect(video.itemType == .video)
        #expect(video.isVideo)
        #expect(video.formattedDuration == "00:12s")
    }

    @MainActor
    @Test func quickAccessInsertsProvidedThumbnailBeforeFileExists() {
        let manager = QuickAccessManager.shared
        let previousEnabled = manager.isEnabled
        let previousAutoDismiss = manager.autoDismissEnabled
        manager.isEnabled = true
        manager.autoDismissEnabled = false
        manager.dismissAll()
        defer {
            manager.dismissAll()
            manager.autoDismissEnabled = previousAutoDismiss
            manager.isEnabled = previousEnabled
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacPilot-preview-\(UUID().uuidString).png")
        let thumbnail = NSImage(size: NSSize(width: 120, height: 80))
        let item = manager.addScreenshot(url: url, thumbnail: thumbnail)

        #expect(item?.url == url)
        #expect(item?.thumbnail.size == thumbnail.size)
        #expect(manager.items.first?.id == item?.id)
        #expect(FileManager.default.fileExists(atPath: url.path) == false)
    }

    @MainActor @Test func shortcutConfigEncodesAndDecodesCarbonModifiers() throws {
        let original = ShortcutConfig(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey))
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ShortcutConfig.self, from: data)
        #expect(decoded == original)
        #expect(decoded.displayString.contains("⌘"))
    }

    @MainActor @Test func keyboardLayoutTranslatorReceivesAlignedCompleteOffsetBlob() {
        let headerSize = MemoryLayout<UCKeyboardLayout>.size
        var layoutData = Data(repeating: 0, count: headerSize + 32)
        let tailOffset = headerSize + 19
        layoutData[tailOffset] = 0xA7
        let expectedLength = layoutData.count
        var receivedAlignedPointer = false
        var receivedCompleteBlob = false
        var receivedTailByte = false

        let translated = ShortcutConfig.printableKeyDisplayString(
            for: UInt32(kVK_ANSI_C),
            layoutData: layoutData
        ) { layout, byteCount, _, _, output, length in
            receivedAlignedPointer = Int(bitPattern: UnsafeRawPointer(layout))
                .isMultiple(of: MemoryLayout<UCKeyboardLayout>.alignment)
            receivedCompleteBlob = byteCount == expectedLength
            let bytes = UnsafeRawBufferPointer(start: layout, count: byteCount)
            receivedTailByte = bytes[tailOffset] == 0xA7
            output[0] = UniChar("C".utf16.first!)
            length = 1
            return noErr
        }

        #expect(translated == "C")
        #expect(receivedAlignedPointer)
        #expect(receivedCompleteBlob)
        #expect(receivedTailByte)
    }

    @MainActor @Test func keyboardLayoutTranslatorRejectsDataShorterThanItsHeader() {
        var translatorCalled = false
        let translated = ShortcutConfig.printableKeyDisplayString(
            for: UInt32(kVK_ANSI_C),
            layoutData: Data(repeating: 0, count: MemoryLayout<UCKeyboardLayout>.size - 1)
        ) { _, _, _, _, _, _ in
            translatorCalled = true
            return noErr
        }

        #expect(translated == nil)
        #expect(!translatorCalled)
    }

    @MainActor @Test func keyboardLayoutTranslatorRejectsKeyCodesOutsideCarbonRange() {
        var translatorCalled = false
        let translated = ShortcutConfig.printableKeyDisplayString(
            for: .max,
            layoutData: Data(repeating: 0, count: MemoryLayout<UCKeyboardLayout>.size)
        ) { _, _, _, _, _, _ in
            translatorCalled = true
            return noErr
        }

        #expect(translated == nil)
        #expect(!translatorCalled)
    }

    @Test func ocrToastPreviewCollapsesAndTruncatesRecognizedText() {
        // OCR 复制后的轻提示只显示一行摘要，长文本必须被收敛。
        #expect(SmartCaptureToast.preview(of: "发票 金额\n合计 128.00 元") == "发票 金额 合计 128.00 元")
        #expect(SmartCaptureToast.preview(of: "   ") == "")

        let long = String(repeating: "识", count: 200)
        let preview = SmartCaptureToast.preview(of: long, limit: 20)
        #expect(preview == String(repeating: "识", count: 20) + "…")
        #expect(SmartCaptureToast.preview(of: long).count == 81)
    }

    @Test func ocrFailureToastHasItsOwnCopyInBothLanguages() {
        // 识别失败与「没识别到文字」是两回事，两种语言都得各自的文案。
        #expect(AppText.value("scOCRFailed", language: .simplifiedChinese) == "文字识别失败。")
        #expect(AppText.value("scOCRFailed", language: .english) == "Text recognition failed.")
        #expect(AppText.value("scOCRFailed", language: .english)
            != AppText.value("scOCRNoText", language: .english))
    }

    @Test @MainActor func zoomHUDBecomesVisibleWhileZooming() {
        // 滚轮、pinch 和 HUD 自己的 +/− 最后都落在缩放值上，
        // 所以「刚刚缩放过」就是 HUD 出现的信号。
        let state = Self.makeZoomablePinState()
        #expect(!state.isZoomInteractionLive)

        _ = state.applyZoomStep(PinnedScreenshotChromeStyle.zoomHUDStep)
        #expect(state.isZoomInteractionLive)
        #expect(QuickAccessPinZoomHUDPolicy.isVisible(pointerInZone: false, interactionIsLive: true))

        // 指针探到图片底部中央，也是把它留下来的正当理由。
        let zone = QuickAccessPinZoomHUDPolicy.zone(in: CGSize(width: 900, height: 600))
        #expect(zone.contains(CGPoint(x: 450, y: 588)))
        #expect(QuickAccessPinZoomHUDPolicy.isVisible(pointerInZone: true, interactionIsLive: false))
    }

    @Test func zoomHUDHidesWhenIdle() {
        // 静止下来的贴图必须只是一张图：HUD 是缩放期间的读数，不是常驻控件。
        #expect(!QuickAccessPinZoomHUDPolicy.isVisible(pointerInZone: false, interactionIsLive: false))

        let zone = QuickAccessPinZoomHUDPolicy.zone(in: CGSize(width: 900, height: 600))
        #expect(!zone.contains(CGPoint(x: 20, y: 20)))
        #expect(!zone.contains(CGPoint(x: 20, y: 588)))
        #expect(zone.maxY == 600)
        // 读数只在底部一小条里等着，不会盖住画面中间。
        #expect(zone.height <= 600 * 0.1)

        // 它自己会走：出现后由一个有限的时间决定何时淡掉。
        #expect(PinnedScreenshotChromeStyle.zoomHUDIdleInterval > 0)
    }

    @MainActor
    private static func makeZoomablePinState(
        image size: NSSize = NSSize(width: 900, height: 600)
    ) -> QuickAccessPinWindowState {
        let image = NSImage(size: size)
        return QuickAccessPinWindowState(
            id: UUID(),
            url: nil,
            image: image,
            thumbnail: image,
            baseSize: CGSize(width: size.width, height: size.height),
            maxSize: CGSize(width: 1_440, height: 920)
        )
    }

    @Test @MainActor func zoomOnlyOffersReachableScales() {
        // 1000x700 on a 1440x920 stage: the screen fit caps the top at 131%,
        // the interactive floor leaves the 40% bottom intact.
        let state = Self.makeZoomablePinState(image: NSSize(width: 1_000, height: 700))
        #expect(Int((state.minimumZoomFactor * 100).rounded()) == 40)
        #expect(Int((state.maximumZoomFactor * 100).rounded(.down)) == 131)

        for percent in [40, 100, 131] {
            let size = state.setZoomPercent(percent)
            #expect(state.zoomPercent == percent)
            #expect(abs(size.width - 1_000 * CGFloat(percent) / 100) < 0.5)
        }

        // Shrinking the stage below the current scale pulls the ceiling in but
        // never drops the value the HUD is showing.
        _ = state.updateSizing(baseSize: CGSize(width: 1_000, height: 700), maxSize: CGSize(width: 1_010, height: 707))
        #expect(state.zoomFactor >= state.minimumZoomFactor)
        #expect(state.zoomFactor <= state.maximumZoomFactor)
    }

    @Test @MainActor func zoomStepNeverEscapesReachableScale() {
        // +/− 每次 10%，一路按到底也不能越过可达范围：缩到底还能停住，
        // 放到头也不会越过屏幕能装下的那个比例。
        let state = Self.makeZoomablePinState(image: NSSize(width: 1_000, height: 700))
        let step = PinnedScreenshotChromeStyle.zoomHUDStep

        for _ in 0..<40 { _ = state.applyZoomStep(-step) }
        #expect(state.zoomFactor == state.minimumZoomFactor)
        #expect(state.zoomPercent == 40)

        for _ in 0..<60 { _ = state.applyZoomStep(step) }
        #expect(state.zoomFactor == state.maximumZoomFactor)
        #expect(state.zoomPercent == 131)
        #expect(state.displaySize.width <= 1_440 + 0.5)
        #expect(state.displaySize.height <= 920 + 0.5)
    }

    @Test func pinOpensAtTheSizeItWasCaptured() {
        // 默认贴图 = 实际大小：小图不再被抬到「可交互最小尺寸」，大图只在屏幕
        // 装不下时按比例缩，上限就是屏幕能装下的那块地方。
        let screen = CGSize(width: 1_512, height: 950)

        let small = QuickAccessPinWindowSizing.sizes(
            for: CGSize(width: 150, height: 100), visibleSize: screen)
        #expect(small.base == CGSize(width: 150, height: 100))

        let fits = QuickAccessPinWindowSizing.sizes(
            for: CGSize(width: 900, height: 600), visibleSize: screen)
        #expect(fits.base == CGSize(width: 900, height: 600))

        let large = QuickAccessPinWindowSizing.sizes(
            for: CGSize(width: 3_000, height: 1_000), visibleSize: screen)
        #expect(large.max == CGSize(width: 1_512 - 48, height: 950 - 48))
        #expect(large.base.width <= large.max.width + 0.5)
        #expect(large.base.height <= large.max.height + 0.5)
        // 缩的是比例，不是把图压扁。
        #expect(abs(large.base.width / large.base.height - 3) < 0.01)
    }

    @Test @MainActor func smallPinKeepsHundredPercentReachable() {
        // 小于交互下限时，缩放下限不能被那个下限顶过 100%：否则「放大」会从缩放
        // 钳制里偷偷回来，`resetZoom()` 也不再是截下来的那个尺寸。
        let image = NSImage(size: NSSize(width: 150, height: 100))
        let state = QuickAccessPinWindowState(
            id: UUID(),
            url: nil,
            image: image,
            thumbnail: image,
            baseSize: CGSize(width: 150, height: 100),
            maxSize: CGSize(width: 1_464, height: 902)
        )
        #expect(state.zoomPercent == 100)
        #expect(state.minimumZoomFactor == 1)
        #expect(state.displaySize == CGSize(width: 150, height: 100))

        // 放大依旧可以，但那是用户主动要的比例，不是打开时强加的。
        #expect(state.maximumZoomFactor == 2)
        #expect(state.setZoomPercent(200) == CGSize(width: 300, height: 200))
        #expect(state.resetZoom() == CGSize(width: 150, height: 100))
    }

    @Test @MainActor func pinChromeFollowsThePointerAndSurvivesTheDrag() {
        // 控制岛是 hover 才出现的 affordance；拖文件时窗口被藏起来、指针状态
        // 停在拖走的那一刻，岛不能从光标底下消失。
        #expect(QuickAccessPinChromeVisibility.isVisible(mouseInside: true, isDraggingFile: false))
        #expect(QuickAccessPinChromeVisibility.isVisible(mouseInside: false, isDraggingFile: true))
        #expect(!QuickAccessPinChromeVisibility.isVisible(mouseInside: false, isDraggingFile: false))
    }

    @Test @MainActor func firstPressOnAPinDragsInsteadOfOnlyActivatingTheWindow() {
        // 贴图浮在别的 App 上时窗口是 inactive 的。拖动面若拒绝 first mouse，
        // 第一次按下只会把窗口激活、事件被吞掉，用户得再拖一次才动。
        let view = QuickAccessPinWindowDragNSView(
            isEnabled: true,
            onDoubleClick: {},
            onContextMenu: { _ in }
        )
        #expect(view.acceptsFirstMouse(for: nil))

        // 锁定的贴图要让点击穿过去，不能替下面的 App 接住这一下。
        view.isEnabled = false
        #expect(!view.acceptsFirstMouse(for: nil))
    }

    @Test @MainActor func pinHoverYieldsThePointerToAWindowDrawnOnTopOfIt() {
        // 贴图的 hover 只认「指针真的落在贴图上」。WPS 之类下拉选项悬在贴图上方时，
        // 指针虽然在贴图 frame 内，像素却属于那个弹窗；贴图一旦现身、抢下 key window，
        // 弹窗就被关掉，用户永远点不到被贴图盖住的那一项。
        let pin = QuickAccessPinHoverCoverage.Surface(
            windowNumber: 100,
            frame: CGRect(x: 0, y: 0, width: 200, height: 200)
        )
        let popup = QuickAccessPinHoverCoverage.Surface(
            windowNumber: 200,
            frame: CGRect(x: 150, y: 150, width: 300, height: 300)
        )
        let overlappingPoint = CGPoint(x: 170, y: 170)

        // 扫描表自前向后排序：弹窗在前就是弹窗的像素。
        #expect(!QuickAccessPinHoverCoverage.isPinExposed(
            at: overlappingPoint, pinWindowNumber: 100, surfaces: [popup, pin]
        ))
        // 贴图在前时一切照旧，hover 该来就来。
        #expect(QuickAccessPinHoverCoverage.isPinExposed(
            at: overlappingPoint, pinWindowNumber: 100, surfaces: [pin, popup]
        ))
        // 指针只在贴图里：没有别的东西盖住它。
        #expect(QuickAccessPinHoverCoverage.isPinExposed(
            at: CGPoint(x: 20, y: 20), pinWindowNumber: 100, surfaces: [popup, pin]
        ))
        // 读不到贴图自己（窗口列表短了一截）时不许把贴图打死，仍按几何判断走。
        #expect(QuickAccessPinHoverCoverage.isPinExposed(
            at: overlappingPoint, pinWindowNumber: 100, surfaces: []
        ))
    }

    @Test @MainActor func theDockContainerDoesNotCountAsCoveringAPin() {
        // 主屏上 Dock 进程有一个铺满整屏的容器窗口（layer 20），贴图只有 layer 5。
        // 覆盖扫描按层级从前到后取第一个包含指针的窗口；把 Dock 的容器当成遮挡，
        // 主屏上任何位置的贴图都永远不 hover —— 副屏没有这个窗口，所以此前
        // 只有副屏正常。
        let dockPID: pid_t = 4_242
        let pinNumber: CGWindowID = 100
        let mainHeight: CGFloat = 1080
        let pointer = CGPoint(x: 500, y: 400)

        func entry(number: CGWindowID, ownerPID: pid_t, level: Int, bounds: CGRect) -> [String: Any] {
            [
                kCGWindowNumber as String: NSNumber(value: number),
                kCGWindowOwnerPID as String: NSNumber(value: ownerPID),
                kCGWindowLayer as String: NSNumber(value: level),
                kCGWindowAlpha as String: NSNumber(value: 1),
                kCGWindowBounds as String: bounds.dictionaryRepresentation
            ]
        }

        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        let dock = entry(
            number: 1, ownerPID: dockPID, level: dockLevel,
            bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080)
        )
        // Quartz bounds 换算回 AppKit 后正好落在 pointer 上：y = 1080 - (480 + 300) = 300。
        let pin = entry(
            number: pinNumber, ownerPID: 8_888, level: 5,
            bounds: CGRect(x: 400, y: 480, width: 400, height: 300)
        )

        let pinOnly = QuickAccessPinHoverCoverage.surfaces(
            from: [dock, pin], mainDisplayHeight: mainHeight, dockPID: dockPID
        )
        #expect(pinOnly.count == 1)
        #expect(QuickAccessPinHoverCoverage.isPinExposed(
            at: pointer, pinWindowNumber: pinNumber, surfaces: pinOnly
        ))

        // Dock 自己弹出的菜单在弹层上，仍然是合法的遮挡。
        let dockMenu = entry(
            number: 2, ownerPID: dockPID, level: 101,
            bounds: CGRect(x: 450, y: 630, width: 200, height: 100)
        )
        let withMenu = QuickAccessPinHoverCoverage.surfaces(
            from: [dock, dockMenu, pin], mainDisplayHeight: mainHeight, dockPID: dockPID
        )
        #expect(withMenu.count == 2)
        #expect(!QuickAccessPinHoverCoverage.isPinExposed(
            at: pointer, pinWindowNumber: pinNumber, surfaces: withMenu
        ))

        // 别的 App 铺满屏幕的窗口仍然算遮挡：只放过 Dock 的容器窗口。
        let foreign = entry(
            number: 3, ownerPID: 9_999, level: dockLevel,
            bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080)
        )
        let foreignOnly = QuickAccessPinHoverCoverage.surfaces(
            from: [foreign, pin], mainDisplayHeight: mainHeight, dockPID: dockPID
        )
        #expect(!QuickAccessPinHoverCoverage.isPinExposed(
            at: pointer, pinWindowNumber: pinNumber, surfaces: foreignOnly
        ))
    }

    @Test @MainActor func pinCoverageSweepRunsOnEdgesNotOnEveryMouseMove() {
        // 盖没盖住要问 WindowServer，一次一趟全屏幕窗口列表；鼠标每秒上百个事件，
        // 所以只有「答案会变、而且贴图正要采取行动」的那一刻才值得问。
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        func shouldSweep(inside: Bool, crossed: Bool, isKey: Bool, isCovered: Bool, last: Date?) -> Bool {
            QuickAccessPinHoverCoverage.sweepIsWorthRunning(
                pointerIsInsideFrame: inside,
                didCrossIntoFrame: crossed,
                isKeyWindow: isKey,
                hoverIsSuppressed: isCovered,
                lastSweepAt: last,
                now: now
            )
        }

        // 刚进 frame：hover 正要亮起来，必须问，哪怕刚刚才问过。
        #expect(shouldSweep(inside: true, crossed: true, isKey: true, isCovered: false, last: now))
        // 已经暴露又已经是 key：下一个移动不会改变任何行为，一次都不问。
        #expect(!shouldSweep(inside: true, crossed: false, isKey: true, isCovered: false, last: now))
        // 还不是 key：下一个移动就会去抢 key window —— 那正是关掉别人弹窗的动作，必须先问；
        // 但同一个节流窗口里不重复问。
        #expect(shouldSweep(inside: true, crossed: false, isKey: false, isCovered: false, last: nil))
        #expect(!shouldSweep(
            inside: true, crossed: false, isKey: false, isCovered: false,
            last: now.addingTimeInterval(-QuickAccessPinHoverCoverage.reprobeInterval / 2)
        ))
        #expect(shouldSweep(
            inside: true, crossed: false, isKey: false, isCovered: false,
            last: now.addingTimeInterval(-QuickAccessPinHoverCoverage.reprobeInterval)
        ))
        // 被盖住时要按间隔继续问：弹窗关掉后，指针不必离开 frame 贴图也能活过来。
        #expect(shouldSweep(
            inside: true, crossed: false, isKey: true, isCovered: true,
            last: now.addingTimeInterval(-QuickAccessPinHoverCoverage.reprobeInterval)
        ))
        // 指针不在 frame 内，没有 hover 要决定。
        #expect(!shouldSweep(inside: false, crossed: false, isKey: false, isCovered: true, last: nil))
    }

    @Test func toastPathDetailKeepsTheFileNameAndAbbreviatesHome() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let inside = URL(fileURLWithPath: home + "/Pictures/MacPilot Screenshots/2026-09-20/MacPilot_a.png")
        let display = SmartCaptureToast.displayPath(for: inside)
        #expect(display.hasPrefix("~/"))
        #expect(display.hasSuffix("MacPilot_a.png"))
        #expect(SmartCaptureToast.displayPath(for: URL(fileURLWithPath: "/tmp/elsewhere.png")) == "/tmp/elsewhere.png")
    }

    /// 轻提示是模型层回调直接画的窗口：跑测试时它必须闭嘴，否则每个落盘用例都会在用户屏幕上闪一下。
    @Test func toastDetectsTheTestHost() {
        #expect(SmartCaptureToast.isTestHost)
    }
}

// MARK: - Quick Access reliability regressions (screenshot audit 71c73db)

private func qaMakePasteboard() -> NSPasteboard {
    let pasteboard = NSPasteboard(
        name: NSPasteboard.Name("MacPilot.QuickAccessTests.\(UUID().uuidString)")
    )
    pasteboard.clearContents()
    return pasteboard
}

private func qaImage(
    width: Int,
    height: Int,
    color: CGColor = CGColor(gray: 0.5, alpha: 1)
) -> CGImage {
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

private func qaDecode(_ url: URL) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

private func qaDecode(_ data: Data) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

private func qaPixel(_ image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let context = CGContext(
        data: &bytes,
        width: image.width,
        height: image.height,
        bitsPerComponent: 8,
        bytesPerRow: image.width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let offset = (y * image.width + x) * 4
    return (bytes[offset], bytes[offset + 1], bytes[offset + 2])
}

private func qaWriteImage(_ image: CGImage, to url: URL) throws {
    let destination = CGImageDestinationCreateWithURL(
        url as CFURL,
        "public.png" as CFString,
        1,
        nil
    )!
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw CocoaError(.fileWriteUnknown)
    }
}

@MainActor
private func qaWait(
    timeout: TimeInterval = 5,
    until condition: @escaping @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@MainActor
struct QuickAccessTempCleanupLeaseTests {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacPilot-QA-cleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test func cleanupRemovesOnlyFilesNothingStillDependsOn() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = qaImage(width: 12, height: 10)
        func write(_ name: String) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try qaWriteImage(image, to: url)
            return url
        }

        let orphan = try write("orphan.png")
        let leasedByEditor = try write("leased-editor.png")
        let leasedByDrag = try write("leased-drag.png")
        let activeCardFile = try write("active-card.png")
        let hiddenStaging = directory.appendingPathComponent(".in-flight.staging.png")
        try qaWriteImage(image, to: hiddenStaging)

        let leases = ClipboardArtifactLeaseManager.shared
        leases.retain(url: leasedByEditor, consumer: "qa-test-annotation-editor")
        leases.retain(url: leasedByDrag, consumer: "qa-test-pin-drag")
        defer {
            leases.release(url: leasedByEditor, consumer: "qa-test-annotation-editor")
            leases.release(url: leasedByDrag, consumer: "qa-test-pin-drag")
        }

        let manager = QuickAccessManager.shared
        let previousEnabled = manager.isEnabled
        let previousAutoDismiss = manager.autoDismissEnabled
        manager.dismissAll()
        manager.isEnabled = true
        manager.autoDismissEnabled = false
        defer {
            manager.dismissAll()
            manager.autoDismissEnabled = previousAutoDismiss
            manager.isEnabled = previousEnabled
        }
        _ = manager.addScreenshot(
            url: activeCardFile,
            thumbnail: NSImage(size: NSSize(width: 12, height: 10))
        )

        // A later launch sees every file as belonging to an earlier session.
        let cleanup = TempCaptureManager(
            tempCaptureDirectory: directory,
            sessionStartedAt: Date().addingTimeInterval(3_600)
        )
        cleanup.cleanupOrphanedFiles()

        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(FileManager.default.fileExists(atPath: leasedByEditor.path))
        #expect(FileManager.default.fileExists(atPath: leasedByDrag.path))
        #expect(FileManager.default.fileExists(atPath: activeCardFile.path))
        #expect(FileManager.default.fileExists(atPath: hiddenStaging.path))
    }

    @Test func cleanupNeverDeletesFilesFromTheCurrentSession() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("current-session.png")
        try qaWriteImage(qaImage(width: 8, height: 8), to: file)

        let currentSession = TempCaptureManager(
            tempCaptureDirectory: directory,
            sessionStartedAt: Date().addingTimeInterval(-60)
        )
        currentSession.cleanupOrphanedFiles()
        #expect(FileManager.default.fileExists(atPath: file.path))

        let nextLaunch = TempCaptureManager(
            tempCaptureDirectory: directory,
            sessionStartedAt: Date().addingTimeInterval(3_600)
        )
        nextLaunch.cleanupOrphanedFiles()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aFileHeldByAConsumerIsReclaimedOnceTheConsumerReleasesIt() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("pending-reclaim.png")
        try qaWriteImage(qaImage(width: 8, height: 8), to: file)
        let cleanup = TempCaptureManager(
            tempCaptureDirectory: directory,
            sessionStartedAt: Date().addingTimeInterval(-60)
        )

        let leases = ClipboardArtifactLeaseManager.shared
        leases.retain(url: file, consumer: "qa-test-pending-consumer")
        defer { leases.release(url: file, consumer: "qa-test-pending-consumer") }

        cleanup.scheduleReclaimIfUnused(file)
        #expect(FileManager.default.fileExists(atPath: file.path))

        leases.release(url: file, consumer: "qa-test-pending-consumer")
        cleanup.reclaimPendingIfReleased()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}

@MainActor
struct QuickAccessSaveClipboardTests {
    private func makeExportDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacPilot-QA-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test func savingACardNeverOverwritesANewerTextClipboard() async throws {
        let manager = QuickAccessManager.shared
        let previousEnabled = manager.isEnabled
        let previousAutoDismiss = manager.autoDismissEnabled
        let previousProvider = manager.saveConfigurationProvider
        let previousPasteboard = manager.clipboardPasteboard
        let pasteboard = qaMakePasteboard()
        let exportDirectory = try makeExportDirectory()
        manager.clipboardPasteboard = pasteboard
        manager.isEnabled = true
        manager.autoDismissEnabled = false
        manager.dismissAll()
        defer {
            manager.dismissAll()
            manager.clipboardPasteboard = previousPasteboard
            manager.saveConfigurationProvider = previousProvider
            manager.autoDismissEnabled = previousAutoDismiss
            manager.isEnabled = previousEnabled
            pasteboard.releaseGlobally()
            try? FileManager.default.removeItem(at: exportDirectory)
        }
        manager.saveConfigurationProvider = {
            QuickAccessSaveConfiguration(
                outputDirectory: exportDirectory,
                format: .png,
                quality: 1
            )
        }

        let tempURL = try #require(
            TempCaptureManager.shared.saveScreenshot(qaImage(width: 40, height: 30))
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let item = try #require(
            manager.addScreenshot(url: tempURL, thumbnail: NSImage(size: NSSize(width: 40, height: 30)))
        )

        #expect(SmartCaptureClipboard.copyText("newer text", to: pasteboard))
        let newerChangeCount = pasteboard.changeCount

        var copyProviderCalled = false
        let previousCopyProvider = PostCaptureActionHandler.shared.copyActionProvider
        PostCaptureActionHandler.shared.copyActionProvider = { _, _ in copyProviderCalled = true }
        defer { PostCaptureActionHandler.shared.copyActionProvider = previousCopyProvider }

        manager.saveItem(id: item.id)
        let saved = await qaWait {
            manager.items.contains(where: { $0.id == item.id }) == false
        }
        #expect(saved)
        #expect(pasteboard.string(forType: .string) == "newer text")
        #expect(pasteboard.changeCount == newerChangeCount)
        #expect(!copyProviderCalled, "saving a card must not also copy it")

        let exported = try #require(
            FileManager.default.contentsOfDirectory(at: exportDirectory, includingPropertiesForKeys: nil)
                .first(where: { $0.pathExtension.lowercased() == "png" })
        )
        let decoded = try #require(qaDecode(exported))
        #expect(decoded.width == 40 && decoded.height == 30)
        CaptureHistoryStore.shared.removeByFilePath(exported.path)
    }

    @Test func savingACardKeepsAnOldClipboardImageReadableUntilThePasteboardMovesOn() async throws {
        let manager = QuickAccessManager.shared
        let previousEnabled = manager.isEnabled
        let previousAutoDismiss = manager.autoDismissEnabled
        let previousProvider = manager.saveConfigurationProvider
        let previousPasteboard = manager.clipboardPasteboard
        let pasteboard = qaMakePasteboard()
        let exportDirectory = try makeExportDirectory()
        manager.clipboardPasteboard = pasteboard
        manager.isEnabled = true
        manager.autoDismissEnabled = false
        manager.dismissAll()
        defer {
            manager.dismissAll()
            manager.clipboardPasteboard = previousPasteboard
            manager.saveConfigurationProvider = previousProvider
            manager.autoDismissEnabled = previousAutoDismiss
            manager.isEnabled = previousEnabled
            pasteboard.releaseGlobally()
            try? FileManager.default.removeItem(at: exportDirectory)
        }
        manager.saveConfigurationProvider = {
            QuickAccessSaveConfiguration(
                outputDirectory: exportDirectory,
                format: .png,
                quality: 1
            )
        }

        let tempURL = try #require(
            TempCaptureManager.shared.saveScreenshot(qaImage(width: 44, height: 28))
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let item = try #require(
            manager.addScreenshot(url: tempURL, thumbnail: NSImage(size: NSSize(width: 44, height: 28)))
        )
        #expect(
            SmartCaptureClipboard.copy(
                imageURL: tempURL,
                artifactID: item.artifactID,
                captureID: item.captureID,
                to: pasteboard
            )
        )

        manager.saveItem(id: item.id)
        let saved = await qaWait {
            manager.items.contains(where: { $0.id == item.id }) == false
        }
        #expect(saved)
        #expect(FileManager.default.fileExists(atPath: tempURL.path), "same-generation clipboard still reads the temp path")

        let pastedData = try #require(pasteboard.data(forType: .png))
        let pasted = try #require(qaDecode(pastedData))
        #expect(pasted.width == 44 && pasted.height == 28)

        // Once the pasteboard moves on, the retired temp file can be reclaimed.
        #expect(SmartCaptureClipboard.copyText("replacement", to: pasteboard))
        ClipboardArtifactLeaseManager.shared.synchronize(changeCount: pasteboard.changeCount)
        TempCaptureManager.shared.reclaimPendingIfReleased()
        #expect(!FileManager.default.fileExists(atPath: tempURL.path))

        let exported = try #require(
            FileManager.default.contentsOfDirectory(at: exportDirectory, includingPropertiesForKeys: nil)
                .first(where: { $0.pathExtension.lowercased() == "png" })
        )
        CaptureHistoryStore.shared.removeByFilePath(exported.path)
    }

    @Test func cardSaveUsesTheInjectedUnifiedDirectoryAndFormat() async throws {
        let manager = QuickAccessManager.shared
        let previousProvider = manager.saveConfigurationProvider
        let previousAutoDismiss = manager.autoDismissEnabled
        let exportDirectory = try makeExportDirectory()
        manager.autoDismissEnabled = false
        manager.dismissAll()
        defer {
            manager.dismissAll()
            manager.saveConfigurationProvider = previousProvider
            manager.autoDismissEnabled = previousAutoDismiss
            try? FileManager.default.removeItem(at: exportDirectory)
        }
        manager.saveConfigurationProvider = {
            QuickAccessSaveConfiguration(
                outputDirectory: exportDirectory,
                format: .heic,
                quality: 0.8
            )
        }

        let tempURL = try #require(
            TempCaptureManager.shared.saveScreenshot(qaImage(width: 36, height: 24))
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let item = try #require(
            manager.addScreenshot(url: tempURL, thumbnail: NSImage(size: NSSize(width: 36, height: 24)))
        )
        manager.saveItem(id: item.id)
        let saved = await qaWait {
            manager.items.contains(where: { $0.id == item.id }) == false
        }
        #expect(saved)

        let exported = try #require(
            FileManager.default.contentsOfDirectory(at: exportDirectory, includingPropertiesForKeys: nil).first
        )
        #expect(exported.pathExtension.lowercased() == "heic")
        let decoded = try #require(qaDecode(exported))
        #expect(decoded.width == 36 && decoded.height == 24)
        CaptureHistoryStore.shared.removeByFilePath(exported.path)
    }

    @Test func keepLosslessCopyOverridesTheConfiguredFormat() throws {
        let manager = QuickAccessManager.shared
        let previousProvider = manager.saveConfigurationProvider
        let previousLossless = manager.keepsLosslessCopy
        defer {
            manager.saveConfigurationProvider = previousProvider
            manager.keepsLosslessCopy = previousLossless
        }
        let directory = try makeExportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        manager.saveConfigurationProvider = {
            QuickAccessSaveConfiguration(
                outputDirectory: directory,
                format: .heic,
                quality: 0.7
            )
        }
        manager.keepsLosslessCopy = true
        let resolved = manager.resolvedSaveConfiguration()
        #expect(resolved.format == .png)
        #expect(resolved.outputDirectory.standardizedFileURL == directory.standardizedFileURL)

        let defaults = QuickAccessSaveConfiguration.default
        #expect(defaults.outputDirectory.lastPathComponent == "MacPilot Screenshots")
        #expect(defaults.format == .heic)
        #expect(defaults.quality == 0.7)
    }
}

@MainActor
struct QuickAccessAnnotationTransactionTests {
    private func makeWritableDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacPilot-QA-annotate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func withManager<T>(
        pasteboard: NSPasteboard? = nil,
        exportDirectory: URL? = nil,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let manager = QuickAccessManager.shared
        let previousEnabled = manager.isEnabled
        let previousAutoDismiss = manager.autoDismissEnabled
        let previousProvider = manager.saveConfigurationProvider
        let previousPasteboard = manager.clipboardPasteboard
        let previousDelay = manager.testAnnotationWriteDelay
        manager.isEnabled = true
        manager.autoDismissEnabled = false
        if let pasteboard { manager.clipboardPasteboard = pasteboard }
        if let exportDirectory {
            manager.saveConfigurationProvider = {
                QuickAccessSaveConfiguration(
                    outputDirectory: exportDirectory,
                    format: .png,
                    quality: 1
                )
            }
        }
        manager.dismissAll()
        defer {
            manager.testAnnotationWriteDelay = previousDelay
            manager.dismissAll()
            manager.clipboardPasteboard = previousPasteboard
            manager.saveConfigurationProvider = previousProvider
            manager.autoDismissEnabled = previousAutoDismiss
            manager.isEnabled = previousEnabled
        }
        return try await body()
    }

    @Test func permanentCardCopyAndSaveAsPreserveOriginalAndRejectReplacedTarget() async throws {
        let root = try makeWritableDirectory()
        let board = qaMakePasteboard()
        defer {
            try? FileManager.default.removeItem(at: root)
            board.releaseGlobally()
        }
        let url = root.appendingPathComponent("original.png")
        try qaWriteImage(qaImage(width: 40, height: 30), to: url)
        let original = try Data(contentsOf: url)
        let annotated = qaImage(width: 60, height: 40)
        try await withManager(pasteboard: board, exportDirectory: root) {
            let manager = QuickAccessManager.shared
            let item = try #require(manager.addScreenshot(url: url, thumbnail: NSImage(size: NSSize(width: 40, height: 30))))
            #expect(!item.isTemporaryArtifact)
            #expect(manager.presentAnnotationEditor(for: item, language: .english))
            #expect(manager.testCopyAndCloseAnnotatedItem(id: item.id, image: annotated))
            #expect(board.data(forType: .png) != nil)
            #expect(manager.canTrashFromHistory(url))
            #expect(try Data(contentsOf: url) == original)
            #expect(manager.presentAnnotationEditor(for: item, language: .english))
            try Data("external replacement".utf8).write(to: url, options: .atomic)
            manager.lastOperationError = nil
            #expect(manager.testCompleteAnnotatedItem(id: item.id, image: annotated))
            let failed = await qaWait { manager.lastOperationError != nil }
            #expect(failed)
            #expect(manager.testAnnotationEditingItemID == item.id)
            #expect(try Data(contentsOf: url) == Data("external replacement".utf8))
            #expect(manager.testCompleteAnnotatedItem(id: item.id, image: annotated, saveCopy: true))
            let finished = await qaWait { manager.testAnnotationEditingItemID == nil }
            #expect(finished)
            let edited = try #require(manager.items.first(where: { $0.id == item.id }))
            defer { CaptureHistoryStore.shared.removeByFilePath(edited.url.path) }
            #expect(edited.url != url)
            #expect(qaDecode(edited.url)?.width == 60)
            #expect(try Data(contentsOf: url) == Data("external replacement".utf8))
            #expect(CaptureHistoryStore.shared.hasRecord(forFilePath: edited.url.path))
        }
    }

    @Test func failedAnnotationWriteKeepsTheEditorDraftAndCanBeRetried() async throws {
        let directory = try makeWritableDirectory()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let sourceURL = directory.appendingPathComponent("locked.png")
        let original = qaImage(width: 40, height: 30)
        try qaWriteImage(original, to: sourceURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)

        try await withManager { () async throws in
            let manager = QuickAccessManager.shared
            manager.lastOperationError = nil
            let item = try #require(
                manager.addScreenshot(url: sourceURL, thumbnail: NSImage(size: NSSize(width: 40, height: 30)))
            )
            #expect(manager.presentAnnotationEditor(for: item, language: .english))
            #expect(manager.testAnnotationEditingItemID == item.id)

            #expect(manager.testCompleteAnnotatedItem(id: item.id, image: qaImage(width: 60, height: 40)))
            let failed = await qaWait {
                manager.lastOperationError == AppText.value("qaArtifactFailed", language: .english)
            }
            #expect(failed)
            #expect(manager.testAnnotationEditingItemID == item.id, "a failed write must keep the draft open")
            #expect(qaDecode(sourceURL)?.width == 40, "the original file stays untouched on failure")

            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            manager.lastOperationError = nil
            #expect(manager.testCompleteAnnotatedItem(id: item.id, image: qaImage(width: 60, height: 40)))
            let retried = await qaWait {
                manager.testAnnotationEditingItemID == nil && qaDecode(sourceURL)?.width == 60
            }
            #expect(retried, "retrying from the preserved session writes the annotated file")
            #expect(qaDecode(sourceURL)?.height == 40)
        }
    }

    @Test func annotationWritebackSerializesDeleteReEditAndSave() async throws {
        let tempURL = try #require(
            TempCaptureManager.shared.saveScreenshot(qaImage(width: 40, height: 30))
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try await withManager { () async throws in
            let manager = QuickAccessManager.shared
            let artifactID = UUID()
            let captureID = UUID()
            let item = try #require(
                manager.addCaptureArtifactPlaceholder(
                    artifactID: artifactID,
                    captureID: captureID,
                    url: tempURL,
                    thumbnail: NSImage(size: NSSize(width: 40, height: 30)),
                    pixelWidth: 40,
                    pixelHeight: 30
                )
            )
            manager.artifactDidBecomeReady(id: item.id, url: tempURL, isTemporary: true)
            #expect(manager.presentAnnotationEditor(for: item, language: .english))

            manager.testAnnotationWriteDelay = 0.4
            #expect(manager.testCopyAndCloseAnnotatedItem(id: item.id, image: qaImage(width: 60, height: 40)))
            #expect(manager.testAnnotationEditingItemID == nil)
            let busyItem = try #require(manager.items.first(where: { $0.id == item.id }))
            #expect(busyItem.artifactState == .promoting)
            #expect(!manager.canTrashFromHistory(tempURL))

            // While the writeback is in flight, destructive and re-edit actions wait.
            manager.deleteItem(id: item.id)
            #expect(manager.items.contains(where: { $0.id == item.id }))
            #expect(FileManager.default.fileExists(atPath: tempURL.path))
            #expect(!manager.presentAnnotationEditor(for: busyItem, language: .english))
            manager.saveItem(id: item.id)
            #expect(manager.items.first(where: { $0.id == item.id })?.artifactState == .promoting)

            let finished = await qaWait {
                manager.items.first(where: { $0.id == item.id })?.artifactState == .ready
                    && qaDecode(tempURL)?.width == 60
            }
            #expect(finished)
            let updated = try #require(manager.items.first(where: { $0.id == item.id }))
            #expect(updated.artifactID == artifactID)
            #expect(updated.captureID == captureID)
            #expect(updated.isTemporaryArtifact, "annotation must not turn a temp card into a permanent one")
            #expect(updated.pixelWidth == 60 && updated.pixelHeight == 40)
            #expect(manager.canTrashFromHistory(tempURL))
        }
    }

    @Test func annotationUpdatesThumbnailHistoryMetricsAndSurvivesSaveAndRestart() async throws {
        for copyAndClose in [false, true] {
            let pasteboard = qaMakePasteboard()
            let exportDirectory = try makeWritableDirectory()
            let tempURL = try #require(
                TempCaptureManager.shared.saveScreenshot(qaImage(width: 40, height: 30))
            )
            defer {
                try? FileManager.default.removeItem(at: tempURL)
                try? FileManager.default.removeItem(at: exportDirectory)
                pasteboard.releaseGlobally()
            }

            try await withManager(pasteboard: pasteboard, exportDirectory: exportDirectory) {
                let manager = QuickAccessManager.shared
                let artifactID = UUID()
                let captureID = UUID()
                let item = try #require(
                    manager.addCaptureArtifactPlaceholder(
                        artifactID: artifactID,
                        captureID: captureID,
                        url: tempURL,
                        thumbnail: NSImage(size: NSSize(width: 40, height: 30)),
                        pixelWidth: 40,
                        pixelHeight: 30
                    )
                )
                manager.artifactDidBecomeReady(id: item.id, url: tempURL, isTemporary: true)
                CaptureHistoryStore.shared.recordSavedCapture(
                    url: tempURL,
                    width: 40,
                    height: 30,
                    byteCount: 1,
                    previousPath: nil,
                    isVideo: false
                )

                #expect(manager.presentAnnotationEditor(for: item, language: .english))
                let annotated = qaImage(width: 60, height: 40)
                if copyAndClose {
                    #expect(manager.testCopyAndCloseAnnotatedItem(id: item.id, image: annotated))
                } else {
                    #expect(manager.testCompleteAnnotatedItem(id: item.id, image: annotated))
                }
                let annotatedWritten = await qaWait {
                    manager.testAnnotationEditingItemID == nil
                        && manager.items.first(where: { $0.id == item.id })?.artifactState == .ready
                        && qaDecode(tempURL)?.width == 60
                }
                #expect(annotatedWritten)

                let edited = try #require(manager.items.first(where: { $0.id == item.id }))
                #expect(edited.artifactID == artifactID)
                #expect(edited.captureID == captureID)
                #expect(edited.isTemporaryArtifact)
                #expect(edited.pixelWidth == 60 && edited.pixelHeight == 40)
                let bytesOnDisk = try Data(contentsOf: tempURL).count
                let record = try #require(
                    SmartCaptureHistoryStore.load().first(where: { $0.path == tempURL.path })
                )
                #expect(record.width == 60 && record.height == 40)
                #expect(record.byteCount == Int64(bytesOnDisk))

                manager.saveItem(id: item.id)
                let saved = await qaWait {
                    manager.items.contains(where: { $0.id == item.id }) == false
                }
                #expect(saved)
                let exported = try #require(
                    FileManager.default.contentsOfDirectory(at: exportDirectory, includingPropertiesForKeys: nil)
                        .first(where: { $0.pathExtension.lowercased() == "png" })
                )
                let savedImage = try #require(qaDecode(exported))
                #expect(savedImage.width == 60 && savedImage.height == 40)
                #expect(!FileManager.default.fileExists(atPath: tempURL.path))

                // Restart readback: the one history record points at the permanent file.
                let reloaded = SmartCaptureHistoryStore.load()
                let exportedIdentity = try #require(CaptureHistoryFileIdentity(exported))
                #expect(reloaded.contains(where: {
                    $0.url.resolvingSymlinksInPath() == exported.resolvingSymlinksInPath()
                        && $0.fileIdentity == exportedIdentity
                }))
                #expect(!reloaded.contains(where: { $0.path == tempURL.path }))
                TempCaptureManager.shared.cleanupOrphanedFiles()
                #expect(FileManager.default.fileExists(atPath: exported.path))
                CaptureHistoryStore.shared.removeByFilePath(exported.path)
            }
        }
    }

    @Test func canTrashFromHistoryAllowsMissingCardsAndRejectsEditingOrWritingCards() async throws {
        let tempURL = try #require(
            TempCaptureManager.shared.saveScreenshot(qaImage(width: 20, height: 20))
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try await withManager {
            let manager = QuickAccessManager.shared
            #expect(manager.canTrashFromHistory(tempURL))
            let item = try #require(
                manager.addScreenshot(url: tempURL, thumbnail: NSImage(size: NSSize(width: 20, height: 20)))
            )
            #expect(manager.presentAnnotationEditor(for: item, language: .english))
            #expect(!manager.canTrashFromHistory(tempURL))
            manager.testCancelAnnotationEditing()
            #expect(manager.canTrashFromHistory(tempURL))
        }
    }
}

@MainActor
struct QuickAccessPinDragExportTests {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacPilot-QA-pin-drag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test func annotatedPinExportFailureNeverFallsBackToTheOriginalFile() throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let sourceURL = directory.appendingPathComponent("source.png")
        let red = qaImage(width: 40, height: 30, color: CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        try qaWriteImage(red, to: sourceURL)

        let redImage = NSImage(cgImage: red, size: NSSize(width: 40, height: 30))
        let state = QuickAccessPinWindowState(
            id: UUID(),
            url: sourceURL,
            image: redImage,
            thumbnail: redImage,
            baseSize: CGSize(width: 40, height: 30),
            maxSize: CGSize(width: 400, height: 300)
        )
        #expect(!state.requiresImageExport)

        let green = qaImage(width: 40, height: 30, color: CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        state.updateImage(NSImage(cgImage: green, size: NSSize(width: 40, height: 30)))
        #expect(state.requiresImageExport)

        let unwritable = directory.appendingPathComponent("unwritable", isDirectory: true)
        try FileManager.default.createDirectory(at: unwritable, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: unwritable.path)

        let failed = QuickAccessPinDragExporter.prepareDragFile(
            image: state.image!,
            fileURL: sourceURL,
            requiresExport: state.requiresImageExport,
            directory: unwritable
        )
        #expect(failed == nil, "a failed export must abort the drag instead of handing out the unannotated original")
    }

    @Test func annotatedPinExportWritesTheCurrentPixels() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("source.png")
        let red = qaImage(width: 40, height: 30, color: CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        try qaWriteImage(red, to: sourceURL)
        let redImage = NSImage(cgImage: red, size: NSSize(width: 40, height: 30))
        let state = QuickAccessPinWindowState(
            id: UUID(),
            url: sourceURL,
            image: redImage,
            thumbnail: redImage,
            baseSize: CGSize(width: 40, height: 30),
            maxSize: CGSize(width: 400, height: 300)
        )
        let green = qaImage(width: 40, height: 30, color: CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        state.updateImage(NSImage(cgImage: green, size: NSSize(width: 40, height: 30)))

        let exportDirectory = directory.appendingPathComponent("PinDrags", isDirectory: true)
        let exported = try #require(
            QuickAccessPinDragExporter.prepareDragFile(
                image: state.image!,
                fileURL: sourceURL,
                requiresExport: state.requiresImageExport,
                directory: exportDirectory
            )
        )
        #expect(exported.standardizedFileURL != sourceURL.standardizedFileURL)
        let exportedImage = try #require(qaDecode(exported))
        let pixel = qaPixel(exportedImage, x: 20, y: 15)
        #expect(pixel.g > 200 && pixel.r < 40, "drag-out must carry the annotated pixels")
        let sourcePixel = qaPixel(try #require(qaDecode(sourceURL)), x: 20, y: 15)
        #expect(sourcePixel.r > 200 && sourcePixel.g < 40, "the original file stays untouched")
    }

    @Test func inMemoryPinRequiresExportBecauseItsReservedURLIsNotWritten() throws {
        let reservedURL = TempCaptureManager.shared.makeScreenshotURL()
        let image = qaImage(width: 30, height: 20)
        let state = QuickAccessPinWindowState(
            id: UUID(),
            url: reservedURL,
            image: NSImage(cgImage: image, size: NSSize(width: 30, height: 20)),
            thumbnail: NSImage(cgImage: image, size: NSSize(width: 30, height: 20)),
            baseSize: CGSize(width: 30, height: 20),
            maxSize: CGSize(width: 300, height: 200)
        )
        #expect(state.requiresImageExport)
    }
}

@MainActor
struct QuickAccessCopyAndLanguageTests {
    @Test func pinRecognizedTextRespectsTheClipboardGeneration() throws {
        let pasteboard = qaMakePasteboard()
        defer { pasteboard.releaseGlobally() }
        #expect(SmartCaptureClipboard.copyText("user copied", to: pasteboard))
        let staleGeneration = pasteboard.changeCount - 1

        var copiedText: String?
        var fallbackText: String?
        let delivered = QuickAccessPinTextCopy.deliver(
            "recognized later",
            expectedChangeCount: staleGeneration,
            to: pasteboard,
            onCopied: { copiedText = $0 },
            onFallback: { fallbackText = $0 }
        )
        #expect(!delivered)
        #expect(copiedText == nil)
        #expect(fallbackText == "recognized later")
        #expect(pasteboard.string(forType: .string) == "user copied")

        let freshGeneration = pasteboard.changeCount
        #expect(QuickAccessPinTextCopy.deliver(
            "recognized now",
            expectedChangeCount: freshGeneration,
            to: pasteboard,
            onCopied: { copiedText = $0 },
            onFallback: { fallbackText = $0 }
        ))
        #expect(copiedText == "recognized now")
        #expect(pasteboard.string(forType: .string) == "recognized now")
    }

    @Test func cloudLinkCopyFailureKeepsTheCardAndOffersTheTextFallback() throws {
        let manager = QuickAccessManager.shared
        let previousEnabled = manager.isEnabled
        let previousAutoDismiss = manager.autoDismissEnabled
        let previousPasteboard = manager.clipboardPasteboard
        let previousCopyHandler = manager.testTextCopyHandler
        let previousFallback = manager.testShowCopyFallback
        let previousLanguage = manager.language
        let pasteboard = qaMakePasteboard()
        defer {
            manager.dismissAll()
            manager.testTextCopyHandler = previousCopyHandler
            manager.testShowCopyFallback = previousFallback
            manager.clipboardPasteboard = previousPasteboard
            manager.autoDismissEnabled = previousAutoDismiss
            manager.isEnabled = previousEnabled
            manager.language = previousLanguage
            pasteboard.releaseGlobally()
        }
        manager.isEnabled = true
        manager.autoDismissEnabled = false
        manager.clipboardPasteboard = pasteboard
        manager.language = .english
        manager.dismissAll()

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacPilot-QA-cloud-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let item = try #require(
            manager.addScreenshot(url: url, thumbnail: NSImage(size: NSSize(width: 10, height: 10)))
        )
        let cloudURL = URL(string: "https://example.com/i/abc.png")!
        manager.setCloudURL(id: item.id, url: cloudURL, key: "abc")

        var fallback: String?
        manager.testTextCopyHandler = { _, _, _ in false }
        manager.testShowCopyFallback = { text, _ in fallback = text }
        manager.copyToClipboard(id: item.id)

        #expect(manager.items.contains(where: { $0.id == item.id }))
        #expect(fallback == cloudURL.absoluteString)
        #expect(manager.lastOperationError == AppText.value("qaClipboardFailed", language: .english))
    }

    @Test func quickAccessMessagesFollowTheInjectedAppLanguage() throws {
        let manager = QuickAccessManager.shared
        let previousLanguage = manager.language
        let previousEnabled = manager.isEnabled
        let previousAutoDismiss = manager.autoDismissEnabled
        defer {
            manager.dismissAll()
            manager.language = previousLanguage
            manager.autoDismissEnabled = previousAutoDismiss
            manager.isEnabled = previousEnabled
        }
        manager.isEnabled = true
        manager.autoDismissEnabled = false
        manager.dismissAll()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacPilot-QA-language-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let item = try #require(
            manager.addScreenshot(url: url, thumbnail: NSImage(size: NSSize(width: 10, height: 10)))
        )

        manager.language = .english
        manager.copyToClipboard(id: item.id)
        #expect(manager.lastOperationError == AppText.value("qaClipboardFailed", language: .english))

        manager.language = .simplifiedChinese
        manager.copyToClipboard(id: item.id)
        #expect(manager.lastOperationError == AppText.value("qaClipboardFailed", language: .simplifiedChinese))
    }

    @Test func quickAccessCopyKeysExistInBothLanguages() {
        let keys = [
            "qaActionSave", "qaActionOpen", "qaActionMoveToTrash", "qaActionEditVideo",
            "qaActionPinToScreen", "qaActionUnpin", "qaActionRetry", "qaKeepLosslessCopy",
            "qaPinLock", "qaPinUnlock", "qaPinZoom", "qaPinZoomIn", "qaPinZoomOut",
            "qaPinZoomFit", "qaPinDragToApp", "qaPinExportFailed", "qaAnnotationSaving",
            "qaAnnotationSaveFailed",
        ]
        for key in keys {
            let chinese = AppText.value(key, language: .simplifiedChinese)
            let english = AppText.value(key, language: .english)
            #expect(chinese != key, "missing Chinese copy for \(key)")
            #expect(english != key, "missing English copy for \(key)")
            #expect(chinese != english, "Chinese and English copy should differ for \(key)")
        }
    }
}

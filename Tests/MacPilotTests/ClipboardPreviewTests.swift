import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import MacPilot

/// 悬停详情预览：右侧详情列只在鼠标停够时间后出现，划走即收起。
@MainActor
struct ClipboardPreviewTests {
    private func makeTextItem(_ text: String) -> ClipboardItem {
        var item = ClipboardItem(contents: [
            ClipboardContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data(text.utf8))
        ])
        item.title = text
        return item
    }

    private func makeController(
        delay: TimeInterval = ClipboardPreviewController.defaultHoverDelay
    ) -> (ClipboardPreviewController, ManualClock) {
        let controller = ClipboardPreviewController()
        let clock = ManualClock()
        controller.hoverDelay = delay
        controller.schedule = { interval, work in clock.schedule(delay: interval, work: work) }
        return (controller, clock)
    }

    /// 手动放行的计时器。测试在同一轮主 Actor 里把延时「过完」，不依赖真实时钟：
    /// 同进程其他 @MainActor 套件会把主 Actor 队列堵上一两分钟，靠 `Task.sleep`
    /// 计时的用例在那种环境下只会误报。
    @MainActor
    private final class ManualClock {
        private var pending: [ClipboardPreviewController.Work] = []
        private(set) var delays: [TimeInterval] = []

        func schedule(delay: TimeInterval, work: @escaping ClipboardPreviewController.Work) {
            delays.append(delay)
            pending.append(work)
        }

        /// 放行最早的一段延时。
        func fireNext() {
            guard !pending.isEmpty else { return }
            pending.removeFirst()()
        }

        /// 按登记顺序放行全部延时（同一条链上先后登记的计时）。
        func fireAll() {
            let batch = pending
            pending.removeAll()
            for work in batch { work() }
        }
    }

    // MARK: - Timing

    private func makeImageItem() -> ClipboardItem {
        ClipboardItem(contents: [ClipboardContent(type: NSPasteboard.PasteboardType.png.rawValue)])
    }

    @Test func imageLayoutExitWithoutSurfaceEntryDoesNotDismissTheHoveredRow() {
        let (controller, clock) = makeController()
        let image = makeImageItem()
        var signals: [Bool] = []
        controller.onVisibilityChange = { signals.append($0) }
        controller.beginHover(image)
        clock.fireNext()
        controller.endPreviewSurfaceHover(for: image.id)
        clock.fireAll()
        #expect(controller.item?.id == image.id)
        #expect(signals == [true])
    }

    @Test func imageRowReentryDuringResizePreservesTheOpenPreview() {
        let (controller, clock) = makeController()
        let image = makeImageItem()
        var signals: [Bool] = []
        controller.onVisibilityChange = { signals.append($0) }
        controller.beginHover(image)
        clock.fireNext()
        controller.endHover(image)
        controller.beginHover(image)
        #expect(controller.item?.id == image.id)
        clock.fireAll()
        #expect(signals == [true])
        #expect(clock.delays == [0.7, ClipboardPreviewController.hideGrace])
    }

    @Test func enteringDetailsBeforeRowExitKeepsTheImageVisible() {
        let (controller, clock) = makeController()
        let image = makeImageItem()
        controller.beginHover(image)
        clock.fireNext()
        controller.beginPreviewSurfaceHover(for: image.id)
        controller.endHover(image)
        clock.fireAll()
        #expect(controller.item?.id == image.id)
        controller.endPreviewSurfaceHover(for: image.id)
        clock.fireAll()
        #expect(controller.item == nil)
    }

    @Test func graceRechecksTheActualRowAndDetailAfterAnUnpairedExit() {
        let (controller, clock) = makeController()
        let image = makeImageItem()
        controller.beginHover(image)
        clock.fireNext()
        controller.endHover(image)
        controller.pointerOverRow = { $0 == image.id }
        clock.fireAll()
        #expect(controller.item?.id == image.id)

        controller.pointerOverRow = { _ in false }
        controller.endHover(image)
        controller.pointerOverDetail = { $0 == image.id }
        clock.fireAll()
        controller.endPreviewSurfaceHover(for: image.id)
        #expect(controller.item?.id == image.id)

        controller.pointerOverDetail = { _ in false }
        controller.endPreviewSurfaceHover(for: image.id)
        #expect(controller.item == nil)
    }

    @Test func lateDetailEventsCannotDismissTheNewImage() {
        let (controller, clock) = makeController()
        let first = makeImageItem()
        let second = makeImageItem()
        controller.beginHover(first)
        clock.fireNext()
        controller.beginPreviewSurfaceHover(for: first.id)
        controller.followSelection(second)
        controller.beginPreviewSurfaceHover(for: first.id)
        controller.endPreviewSurfaceHover(for: first.id)
        #expect(controller.item?.id == second.id)
    }

    @Test func previewOpensAfterHoveringForTheDelay() {
        #expect(ClipboardPreviewController.defaultHoverDelay == 0.7)

        let (controller, clock) = makeController()
        var signals: [Bool] = []
        controller.onVisibilityChange = { signals.append($0) }
        let item = makeTextItem("hello")

        controller.beginHover(item)
        #expect(clock.delays == [0.7])
        #expect(controller.item == nil)
        #expect(signals.isEmpty)

        clock.fireNext()
        #expect(controller.item?.id == item.id)
        #expect(signals == [true])
    }

    @Test func movingAcrossAShortRowDoesNotRestartTheDelayOrCloseItsPreview() {
        let (controller, clock) = makeController()
        let item = makeTextItem("A")
        controller.beginHover(item)
        controller.beginHover(item)
        #expect(clock.delays == [0.7])
        clock.fireNext()
        #expect(controller.item?.id == item.id)
        controller.beginHover(item)
        #expect(controller.item?.id == item.id)
        #expect(clock.delays.count == 1)
    }

    @Test func briefHoverNeverOpensThePreview() {
        let (controller, clock) = makeController()
        var signals: [Bool] = []
        controller.onVisibilityChange = { signals.append($0) }
        let item = makeTextItem("hello")

        controller.beginHover(item)
        controller.endHover(item)
        clock.fireAll()

        #expect(controller.item == nil)
        #expect(signals.isEmpty)
    }

    @Test func hoveringOffARecordHidesThePreview() {
        let (controller, clock) = makeController()
        var signals: [Bool] = []
        controller.onVisibilityChange = { signals.append($0) }
        let item = makeTextItem("hello")

        controller.beginHover(item)
        clock.fireNext()

        controller.endHover(item)
        #expect(clock.delays == [0.7, ClipboardPreviewController.hideGrace])
        // 宽限期还没过：详情列要留着，指针可能只是擦到相邻行或列的交界处。
        #expect(controller.item?.id == item.id)
        #expect(signals == [true])

        clock.fireNext()
        #expect(signals == [true, false])
        #expect(controller.item == nil)
    }

    @Test func detailsAreRemovedAsSoonAsTheHideGracePeriodEnds() {
        let (controller, clock) = makeController()
        let item = makeTextItem("hello")
        var visibilityChanges: [Bool] = []
        controller.onVisibilityChange = { visibilityChanges.append($0) }

        controller.beginHover(item)
        clock.fireNext()
        controller.endHover(item)
        clock.fireNext()

        #expect(visibilityChanges == [true, false])
        #expect(controller.item == nil)
    }

    @Test func previewResizingKeepsListOriginAndHeightStableOnNarrowDisplays() {
        let wideFrame = NSRect(x: -1_000, y: 140, width: ClipboardPanelLayout.listColumnWidth, height: 340)
        let wideVisibleFrame = NSRect(x: -1_920, y: 0, width: 3_840, height: 1_080)
        let expanded = ClipboardPanelLayout.resizedFrame(
            wideFrame,
            showsPreview: true,
            visibleFrame: wideVisibleFrame
        )

        #expect(expanded.origin == wideFrame.origin)
        #expect(expanded.height == wideFrame.height)
        #expect(expanded.width == ClipboardPanelLayout.width(showsPreview: true))

        let collapsed = ClipboardPanelLayout.resizedFrame(
            expanded,
            showsPreview: false,
            visibleFrame: wideVisibleFrame
        )
        #expect(collapsed.origin == wideFrame.origin)
        #expect(collapsed.size == wideFrame.size)

        let narrowFrame = NSRect(x: -200, y: 90, width: ClipboardPanelLayout.listColumnWidth, height: 320)
        let narrowVisibleFrame = NSRect(x: -400, y: 0, width: 700, height: 800)
        let narrowExpanded = ClipboardPanelLayout.resizedFrame(
            narrowFrame,
            showsPreview: true,
            visibleFrame: narrowVisibleFrame
        )

        #expect(narrowExpanded.origin == narrowFrame.origin)
        #expect(narrowExpanded.height == narrowFrame.height)
        #expect(narrowExpanded.width == narrowVisibleFrame.maxX - narrowFrame.minX - 12)
    }

    @Test func slidingToTheNextRecordRetargetsThePreview() {
        let (controller, clock) = makeController()
        var signals: [Bool] = []
        controller.onVisibilityChange = { signals.append($0) }
        let first = makeTextItem("first")
        let second = makeTextItem("second")

        controller.beginHover(first)
        clock.fireNext()
        #expect(controller.item?.id == first.id)

        // AppKit 相邻行之间可能先发 enter(B) 再发 exit(A)：后到的 exit(A)
        // 不能把 B 的计时器一起取消掉，否则贴着边界滑动就永远出不来详情。
        controller.beginHover(second)
        controller.endHover(first)
        #expect(signals == [true])
        #expect(controller.item?.id == first.id)
        #expect(clock.delays == [0.7, 0.7])

        clock.fireAll()
        #expect(controller.item?.id == second.id)
        #expect(signals == [true])
    }

    @Test func theDetailCannotClaimTheNextRowWhenItsVisibleRectSpansThePanel() {
        let (controller, clock) = makeController()
        let first = makeTextItem("A"), second = makeTextItem("B")
        let detail = NSRect(x: 0, y: 0, width: 300, height: 460)
        let panel = NSRect(x: -400, y: 0, width: 700, height: 460)
        // 右栏本地坐标中，左栏中心的 x 为 -200。它在面板内，但在右栏外。
        controller.pointerOverDetail = { _ in
            ClipboardHoverRegion.contains(NSPoint(x: -200, y: 373), bounds: detail, visibleRect: panel)
        }
        controller.beginHover(first)
        clock.fireNext()
        controller.beginHover(second)
        controller.endHover(first)
        #expect(controller.item?.id == first.id)
        clock.fireNext()
        #expect(controller.item?.id == second.id)
        #expect(ClipboardHoverRegion.contains(NSPoint(x: 120, y: 373), bounds: detail, visibleRect: panel))
    }

    @Test func aRowOnlyClaimsTheVisiblePartOfItsOwnBounds() {
        let row = NSRect(x: 0, y: 0, width: 400, height: 30)
        let viewport = NSRect(x: 0, y: -358, width: 400, height: 378)
        #expect(!ClipboardHoverRegion.contains(NSPoint(x: 200, y: -17), bounds: row, visibleRect: viewport))
        #expect(ClipboardHoverRegion.contains(NSPoint(x: 200, y: 15), bounds: row, visibleRect: viewport))
        #expect(!ClipboardHoverRegion.contains(NSPoint(x: 200, y: 25), bounds: row, visibleRect: viewport))
    }

    @Test func crossingSeveralRowsToReachTheCopyButtonKeepsTheOriginalImage() {
        let (controller, clock) = makeController()
        let image = makeImageItem()
        let middle = makeTextItem("passing")
        let last = makeTextItem("passing too")
        controller.beginHover(image)
        clock.fireNext()
        controller.endHover(image)
        controller.beginHover(middle)
        controller.endHover(middle)
        controller.beginHover(last)
        controller.beginPreviewSurfaceHover(for: image.id)
        clock.fireAll()
        #expect(controller.item?.id == image.id)
        controller.endHover(last)
        clock.fireAll()
        #expect(controller.item?.id == image.id)
        controller.endPreviewSurfaceHover(for: image.id)
        #expect(controller.item == nil)
    }

    @Test func hoveringThePreviewSurfaceKeepsTheDetailOpen() {
        let (controller, clock) = makeController()
        var signals: [Bool] = []
        controller.onVisibilityChange = { signals.append($0) }
        let item = makeTextItem("hello")

        controller.beginHover(item)
        clock.fireNext()
        controller.endHover(item)
        controller.beginPreviewSurfaceHover(for: item.id)
        clock.fireAll()

        // 详情列里可以选文字，指针划过去不该把刚展开的详情收掉。
        #expect(controller.item?.id == item.id)
        #expect(signals == [true])

        controller.endPreviewSurfaceHover(for: item.id)
        #expect(signals == [true, false])
        clock.fireNext()
        #expect(controller.item == nil)
    }

    @Test func keyboardNavigationFollowsOnlyAfterHoverEngagedThePreview() {
        let (controller, clock) = makeController()
        let hovered = makeTextItem("hovered")
        let moved = makeTextItem("moved")

        // 纯键盘浏览（从未悬停）不会凭空撑开详情列。
        controller.followSelection(moved)
        #expect(controller.item == nil)

        controller.beginHover(hovered)
        clock.fireNext()
        controller.followSelection(moved)
        #expect(controller.item?.id == moved.id)

        // 键盘接管后，上一条迟到的 exit 不能再影响详情。
        controller.endHover(hovered)
        #expect(controller.item?.id == moved.id)
    }

    @Test func resetClearsPendingAndRunningTimers() {
        let (controller, clock) = makeController()
        var signals: [Bool] = []
        controller.onVisibilityChange = { signals.append($0) }
        let item = makeTextItem("hello")

        controller.beginHover(item)
        clock.fireNext()
        controller.endHover(item)
        controller.reset()

        #expect(controller.item == nil)
        #expect(signals == [true, false])

        clock.fireAll()
        #expect(controller.item == nil)
        #expect(signals == [true, false])
    }

    // MARK: - Detail payload

    @Test func textRecordPreviewsItsWholeBodyWithCounts() {
        let body = "第一行\n第二行\n第三行"
        let detail = ClipboardPreviewDetail(item: makeTextItem(body))

        #expect(detail.kind == .text)
        #expect(detail.text == body)
        #expect(detail.characterCount == body.count)
        #expect(detail.lineCount == 3)
        #expect(!detail.isTextTruncated)
    }

    @Test func longTextPreviewIsCappedAndSaysSo() {
        let body = String(repeating: "a", count: ClipboardPreviewDetail.textLimit + 500)
        let detail = ClipboardPreviewDetail(item: makeTextItem(body))

        #expect(detail.text?.count == ClipboardPreviewDetail.textLimit)
        #expect(detail.isTextTruncated)
        #expect(detail.characterCount == body.count)
    }

    @Test func linkRecordIsRecognisedByItsTitleNotItsData() {
        var item = makeTextItem("https://github.com/misswell/Saury.git")
        item.contents = [
            ClipboardContent(
                type: NSPasteboard.PasteboardType.html.rawValue,
                value: Data("<a href='x'>x</a>".utf8)
            )
        ]

        #expect(ClipboardContentKind(item: item) == .link)
    }

    @Test func richTextRecordFallsBackToItsPlainBodyForPreview() {
        let item = ClipboardItem(contents: [
            ClipboardContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("纯文本部分".utf8)),
            ClipboardContent(type: NSPasteboard.PasteboardType.html.rawValue, value: Data("<b>x</b>".utf8))
        ])
        let detail = ClipboardPreviewDetail(item: item)

        #expect(detail.kind == .richText)
        #expect(detail.text == "纯文本部分")
    }

    @Test func sentenceLikeTextIsNotMistakenForALink() {
        #expect(ClipboardContentKind.isLink("https://github.com/misswell/Saury.git") == true)
        #expect(ClipboardContentKind.isLink("存在一个 bug，就是我们刚才其实修复了但没有修复") == false)
        #expect(ClipboardContentKind.isLink("https://example.com a b c") == false)
    }

    @Test func imageRecordPreviewsADecodedImageWithItsRealDimensions() throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil,
            width: 1_600,
            height: 900,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(NSColor.systemBlue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 1_600, height: 900))
        let rendered = try #require(context.makeImage())
        let png = try #require(NSBitmapImageRep(cgImage: rendered).representation(using: .png, properties: [:]))

        let item = ClipboardItem(contents: [
            ClipboardContent(type: NSPasteboard.PasteboardType.png.rawValue, value: png, size: png.count)
        ])
        let detail = ClipboardPreviewDetail(item: item)

        #expect(detail.kind == .image)
        #expect(detail.pixelSize == NSSize(width: 1_600, height: 900))
        #expect(detail.image != nil)
        #expect(detail.byteCount == png.count)
        // 详情图仍走有界解码，不把整张原图拉进内存。
        #expect((detail.image?.pixelSize.width ?? 0) <= 900)
    }

    @Test func recognitionUsesABoundedImageAndDistinguishesEmptyTextFromFailure() async throws {
        let context = try #require(CGContext(
            data: nil, width: 5000, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let rendered = try #require(context.makeImage())
        let png = try #require(NSBitmapImageRep(cgImage: rendered).representation(using: .png, properties: [:]))
        let item = ClipboardItem(contents: [
            ClipboardContent(type: NSPasteboard.PasteboardType.png.rawValue, value: png)
        ])
        let result = await ClipboardPreviewOCR.recognize(item) { image in
            #expect(image.width == 4096)
            return "你好\nMacPilot"
        }
        #expect(result == .text("你好\nMacPilot"))
        let blank = await ClipboardPreviewOCR.recognize(item) { _ in " \n\t" }
        #expect(blank == .empty)
        let failure = await ClipboardPreviewOCR.recognize(item) { _ in throw CocoaError(.fileReadUnknown) }
        #expect(failure == .failed)
        let nonImage = await ClipboardPreviewOCR.recognize(makeTextItem("A")) { _ in
            Issue.record("Text rows must not invoke Vision")
            return ""
        }
        #expect(nonImage == .failed)
    }

    @Test func copyingRecognizedTextRequiresTheCurrentImageAndPreservesHistory() throws {
        let directory = ClipboardContentStoreIsolation.isolate()
        defer { ClipboardContentStoreIsolation.restore(directory) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board, pasteAction: { Issue.record("Unexpected paste") })
        let model = ClipboardModel(historyStorageURL: directory.appendingPathComponent("history.json"), monitor: monitor)
        defer { model.shutdown() }
        let bytes = Data([1, 2, 3])
        let image = model.history.add(ClipboardItem(contents: [
            ClipboardContent(type: NSPasteboard.PasteboardType.png.rawValue, value: bytes, size: bytes.count)
        ]))
        let clock = ManualClock()
        model.preview.schedule = { interval, work in clock.schedule(delay: interval, work: work) }
        model.preview.beginHover(image)
        clock.fireNext()
        let before = board.changeCount
        #expect(!model.copyRecognizedText(" \n", for: image))
        #expect(board.changeCount == before)
        let text = "中文\nMacPilot"
        #expect(model.copyRecognizedText(text, for: image))
        #expect(board.string(forType: .string) == text)
        #expect(board.data(forType: .png) == nil)
        #expect(model.history.items.count == 1)
        #expect(model.history.items.first?.imageData == bytes)
        model.preview.followSelection(makeTextItem("B"))
        #expect(!model.copyRecognizedText("stale", for: image))
        model.preview.reset()
        #expect(!model.copyRecognizedText("closed", for: image))
        #expect(board.string(forType: .string) == text)
    }

    @Test func fileRecordListsPathsInsteadOfDuplicatingThemAsText() {
        // 访达一次复制多个文件时写的是**一个** fileURL 数据块，里面一行一个 URL。
        let blob = "file:///tmp/one.txt\nfile:///tmp/two.txt"
        let item = ClipboardItem(contents: [
            ClipboardContent(
                type: NSPasteboard.PasteboardType.fileURL.rawValue,
                value: Data(blob.utf8),
                size: blob.utf8.count
            )
        ])
        let detail = ClipboardPreviewDetail(item: item)

        #expect(detail.kind == .files)
        #expect(detail.fileURLs.map(\.path) == ["/tmp/one.txt", "/tmp/two.txt"])
        #expect(detail.text == nil)
    }

    // MARK: - Row labels

    @Test func everyClipboardPanelLabelExistsInBothLanguages() {
        for key in [
            "clipboardItemCount",
            "clipboardHintSelect",
            "clipboardHintPaste",
            "clipboardHintCopy",
            "clipboardHintDelete",
            "clipboardKindText",
            "clipboardKindRichText",
            "clipboardKindFiles",
            "clipboardKindLink",
            "clipboardPreviewCharacters",
            "clipboardPreviewLines",
            "clipboardPreviewCopies",
            "clipboardPreviewDimensions",
            "clipboardPreviewFileCount",
            "clipboardPreviewTruncated",
            "clipboardPreviewEmpty",
            "scToolOCR", "scCopy", "scOCRCopied", "scOCRNoText", "scOCRFailed",
        ] {
            let chinese = AppText.value(key, language: .simplifiedChinese)
            let english = AppText.value(key, language: .english)
            #expect(!chinese.isEmpty, "\(key)")
            #expect(!english.isEmpty, "\(key)")
            #expect(chinese != english, "\(key) was not translated")
        }
    }

    @Test func contentKindLabelsResolveToRealCopy() {
        for kind in [ClipboardContentKind.image, .files, .link, .richText, .text] {
            #expect(!AppText.value(kind.labelKey, language: .simplifiedChinese).isEmpty)
            #expect(!AppText.value(kind.labelKey, language: .english).isEmpty)
            #expect(!kind.symbolName.isEmpty)
        }
    }
}

extension ClipboardPreviewTests {
    private func makeOCRDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipboardPreviewOCRCache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeOCRItem(in directory: URL, bytes: Data = Data([1, 2, 3])) throws -> ClipboardItem {
        let id = UUID()
        let file = "\(id.uuidString)-0.bin"
        try bytes.write(to: directory.appendingPathComponent(file))
        return ClipboardItem(id: id, contents: [
            ClipboardContent(type: NSPasteboard.PasteboardType.png.rawValue, file: file, size: bytes.count)
        ])
    }

    @MainActor
    private final class OCRLatch {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var isSignaled = false

        func wait() async {
            guard !isSignaled else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func signal() {
            isSignaled = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    @Test func imageRowPastesOnlyRecognizedTextOnceAndReusesThePreviewCache() async throws {
        let directory = try makeOCRDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var pastes = 0
        let cache = ClipboardPreviewOCRCache(directory: directory)
        let model = ClipboardModel(
            historyStorageURL: directory.appendingPathComponent("history.json"),
            monitor: ClipboardMonitor(pasteboard: board, pasteAction: { pastes += 1 }),
            previewOCR: cache
        )
        model.applyLoadedSettings(ClipboardSettings(pasteByDefault: false), activate: false)
        defer { model.shutdown() }
        var image = try makeOCRItem(in: directory)
        image.title = "截图"
        image.application = "test.source"
        image.contents.append(ClipboardContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("caption".utf8)))
        let item = model.history.add(image)
        model.history.searchQuery = "截图"
        let text = "  识别的文字\nMacPilot  "
        var calls = 0
        model.pastePlainTextFromRow(item) { _ in calls += 1; return .text(text) }
        model.pastePlainTextFromRow(item) { _ in Issue.record("Duplicate request"); return .failed }
        #expect(model.ocrPasteItemID == item.id)
        await model.ocrPasteTask?.value
        #expect(pastes == 1)
        #expect(board.string(forType: .string) == text)
        #expect(board.string(forType: .source) == image.application)
        #expect(board.availableType(from: [.png, .rtf, .html, .fileURL]) == nil)
        #expect(model.history.searchQuery.isEmpty)
        #expect(model.history.allItems.count == 1)
        #expect(model.history.allItems.first?.contents == item.contents)
        #expect(model.history.allItems.first?.numberOfCopies == item.numberOfCopies + 1)
        #expect(model.ocrPasteItemID == nil)
        model.pastePlainTextFromRow(item) { _ in calls += 1; return .failed }
        await model.ocrPasteTask?.value
        #expect(pastes == 2)
        #expect(calls == 1)
    }

    @Test func unsuccessfulOrSupersededImagePasteNeverOverwritesTheClipboard() async throws {
        let directory = try makeOCRDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = ClipboardModel(
            historyStorageURL: directory.appendingPathComponent("history.json"),
            monitor: ClipboardMonitor(pasteboard: board, pasteAction: { Issue.record("Unexpected paste") }),
            previewOCR: ClipboardPreviewOCRCache(directory: directory)
        )
        defer { model.shutdown() }
        let item = model.history.add(try makeOCRItem(in: directory))
        board.setString("original", forType: .string)
        let count = board.changeCount
        for result in [ClipboardPreviewOCR.failed, .empty] {
            model.pastePlainTextFromRow(item) { _ in result }
            await model.ocrPasteTask?.value
            #expect(model.ocrPasteError == model.t(result == .failed ? "scOCRFailed" : "scOCRNoText"))
            #expect(board.changeCount == count)
            #expect(model.history.allItems.first?.numberOfCopies == item.numberOfCopies)
        }

        let another = model.history.add(try makeOCRItem(in: directory, bytes: Data([4])))
        let entered = OCRLatch(), release = OCRLatch()
        model.pastePlainTextFromRow(another) { _ in
            entered.signal()
            await release.wait()
            return .text("late")
        }
        let pending = model.ocrPasteTask
        await entered.wait()
        model.closePanel()
        release.signal()
        await pending?.value
        #expect(model.ocrPasteTask == nil)
        #expect(board.changeCount == count)

        model.pastePlainTextFromRow(another) { _ in Issue.record("Expected cache hit"); return .failed }
        board.clearContents()
        board.setString("newer", forType: .string)
        await model.ocrPasteTask?.value
        #expect(board.string(forType: .string) == "newer")
    }

    @Test func ocrCacheReusesResultsAndRetriesFailures() async throws {
        let directory = try makeOCRDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let textItem = try makeOCRItem(in: directory, bytes: Data([1]))
        let emptyItem = try makeOCRItem(in: directory, bytes: Data([2]))
        let retryItem = try makeOCRItem(in: directory, bytes: Data([3]))
        var calls = 0
        let cache = ClipboardPreviewOCRCache(directory: directory)

        let text = await cache.result(for: textItem) { _ in calls += 1; return .text("hello") }
        let repeated = await cache.result(for: textItem) { _ in calls += 1; return .failed }
        let empty = await cache.result(for: emptyItem) { _ in calls += 1; return .empty }
        let reopened = ClipboardPreviewOCRCache(directory: directory)
        let persistedText = await reopened.result(for: textItem) { _ in calls += 1; return .failed }
        let persistedEmpty = await reopened.result(for: emptyItem) { _ in calls += 1; return .failed }
        let failed = await reopened.result(for: retryItem) { _ in calls += 1; return .failed }
        let retried = await reopened.result(for: retryItem) { _ in calls += 1; return .text("recovered") }
        let reusedRetry = await reopened.result(for: retryItem) { _ in calls += 1; return .failed }

        #expect(text == .text("hello"))
        #expect(repeated == .text("hello"))
        #expect(empty == .empty)
        #expect(persistedText == .text("hello"))
        #expect(persistedEmpty == .empty)
        #expect(failed == .failed)
        #expect(retried == .text("recovered"))
        #expect(reusedRetry == .text("recovered"))
        #expect(calls == 4)
    }

    @Test func ocrCacheCoalescesConcurrentRequestsForTheSameRecord() async throws {
        let directory = try makeOCRDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let item = try makeOCRItem(in: directory)
        let cache = ClipboardPreviewOCRCache(directory: directory)
        let entered = OCRLatch()
        let release = OCRLatch()
        let secondStarted = OCRLatch()
        var calls = 0

        let first = Task {
            await cache.result(for: item) { _ in
                calls += 1
                entered.signal()
                await release.wait()
                return .text("shared")
            }
        }
        await entered.wait()
        let second = Task {
            secondStarted.signal()
            return await cache.result(for: item) { _ in
                calls += 1
                entered.signal()
                await release.wait()
                return .failed
            }
        }
        await secondStarted.wait()
        release.signal()

        #expect(await first.value == .text("shared"))
        #expect(await second.value == .text("shared"))
        #expect(calls == 1)
    }

    @Test func ocrCacheInvalidationPreventsAnInFlightResultFromBeingCached() async throws {
        let directory = try makeOCRDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let item = try makeOCRItem(in: directory)
        let fileURL = directory.appendingPathComponent("\(item.id.uuidString)-0.bin")
        let cache = ClipboardPreviewOCRCache(directory: directory)
        let entered = OCRLatch()
        let release = OCRLatch()
        var calls = 0

        let staleCall = Task {
            await cache.result(for: item) { _ in
                calls += 1
                entered.signal()
                await release.wait()
                return .text("stale")
            }
        }
        await entered.wait()
        cache.cancelAll()
        try FileManager.default.removeItem(at: fileURL)
        try Data([4, 5, 6]).write(to: fileURL)

        let fresh = await cache.result(for: item) { _ in calls += 1; return .text("fresh") }
        release.signal()
        let stale = await staleCall.value
        let reused = await cache.result(for: item) { _ in calls += 1; return .failed }

        #expect(stale == .failed)
        #expect(fresh == .text("fresh"))
        #expect(reused == .text("fresh"))
        #expect(calls == 2)
    }

    @Test func deletingImageDuringRecognitionDoesNotResurrectItsFiles() async throws {
        let directory = try makeOCRDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let item = try makeOCRItem(in: directory)
        let cache = ClipboardPreviewOCRCache(directory: directory)
        let file = try #require(item.contents.first?.file)
        _ = await cache.result(for: item) { _ in
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
            return .text("removed")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test func ocrFollowsDuplicateReplacementAndHistoryCleanup() throws {
        let directory = ClipboardContentStoreIsolation.isolate()
        defer { ClipboardContentStoreIsolation.restore(directory) }
        let history = ClipboardHistory(storageURL: directory.appendingPathComponent("history.json"))
        let first = history.add(try makeOCRItem(in: directory))
        let source = try #require(first.contents.first?.file)
        let text = Data("local".utf8)
        try text.write(to: directory.appendingPathComponent(source + ClipboardContentStore.ocrSuffix))
        let second = history.add(try makeOCRItem(in: directory))
        let target = try #require(second.contents.first?.file)
        let cache = target + ClipboardContentStore.ocrSuffix
        ClipboardContentStore.deleteUnreferencedFiles(referencedFileNames: [target])
        #expect(ClipboardContentStore.read(file: cache) == text)
        #expect(ClipboardContentStore.read(file: source + ClipboardContentStore.ocrSuffix) == nil)
        history.delete(second)
        #expect(ClipboardContentStore.read(file: cache) == nil)

        try text.write(to: directory.appendingPathComponent(cache))
        ClipboardContentStore.deleteUnreferencedFiles(referencedFileNames: [])
        #expect(ClipboardContentStore.read(file: cache) == nil)
        history.flush()
    }
}

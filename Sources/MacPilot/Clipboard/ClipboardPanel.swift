//
//  ClipboardPanel.swift
//  MacPilot
//
//  剪贴板历史弹出面板（NSPanel + SwiftUI）。
//

import AppKit
import Carbon.HIToolbox
import SwiftUI

// MARK: - Layout

/// 面板几何。列宽是硬值：窗口尺寸由它算出，SwiftUI 也按它排版，两边共用同一份
/// 数字，展开右侧详情列时列表才不会跟着挪位。
enum ClipboardPanelLayout {
    static let listColumnWidth: CGFloat = 400
    static let previewColumnWidth: CGFloat = 300
    static let cornerRadius: CGFloat = 20
    static let rowHeight: CGFloat = 30
    static let minimumHeight: CGFloat = 190
    static let maximumHeight: CGFloat = 460

    static func width(showsPreview: Bool) -> CGFloat {
        showsPreview ? listColumnWidth + previewColumnWidth : listColumnWidth
    }

    /// Resize only the right edge. Screen changes or a narrow display must
    /// clip the detail column instead of moving the list under the pointer.
    static func resizedFrame(_ frame: NSRect, showsPreview: Bool, visibleFrame: NSRect?) -> NSRect {
        var next = frame
        let room = visibleFrame.map { max(0, $0.maxX - frame.minX - 12) }
        next.size.width = max(
            min(listColumnWidth, frame.width),
            min(width(showsPreview: showsPreview), room ?? width(showsPreview: showsPreview))
        )
        return next
    }
}

// MARK: - Panel

/// 非激活浮动面板：打开时不抢占前台应用焦点，失焦自动关闭。
final class ClipboardPanel: NSPanel, NSWindowDelegate {
    private(set) var isPresented = false
    let onClose: () -> Void

    /// 搜索框是否聚焦（由内容视图同步，用于键盘事件分流）。
    var isSearchFocused = false

    private var keyMonitor: Any?
    private var pendingResignClose: DispatchWorkItem?
    private var pendingPositionSave: DispatchWorkItem?
    private var isDraggingFromHeader = false
    private let contentHostingView: NSHostingView<ClipboardPanelContent>
    private let windowDrag: (NSWindow, NSEvent) -> Void

    init(
        windowDrag: @escaping (NSWindow, NSEvent) -> Void = { $0.performDrag(with: $1) },
        onClose: @escaping () -> Void,
        content: @escaping () -> ClipboardPanelContent
    ) {
        self.onClose = onClose
        self.contentHostingView = NSHostingView(rootView: content())
        self.windowDrag = windowDrag

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: ClipboardPanelLayout.listColumnWidth, height: 420),
            styleMask: [.nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .stationary]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        animationBehavior = .none
        hidesOnDeactivate = false
        isMovable = true
        delegate = self

        contentView = contentHostingView
        // Match the material outline so AppKit casts one rounded window shadow.
        contentHostingView.wantsLayer = true
        contentHostingView.layer?.cornerRadius = ClipboardPanelLayout.cornerRadius
        contentHostingView.layer?.cornerCurve = .continuous
        contentHostingView.layer?.masksToBounds = true
    }

    func open() {
        pendingResignClose?.cancel()
        pendingResignClose = nil
        isPresented = true
        model?.preview.reset()
        positionOnScreen()
        orderFrontRegardless()
        makeKey()
        installKeyMonitor()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPresented else { return }
            self.makeFirstResponder(self.contentHostingView)
        }
    }

    override func close() {
        finishHeaderDrag()
        pendingResignClose?.cancel()
        pendingResignClose = nil
        removeKeyMonitor()
        isPresented = false
        model?.preview.reset()
        super.close()
        onClose()
    }

    override func resignKey() {
        super.resignKey()
        guard isPresented else { return }

        // Ending an NSMenu tracking loop can briefly make the panel resign
        // before AppKit finishes promoting it to the key window. Closing
        // synchronously here makes the menu action appear to do nothing.
        pendingResignClose?.cancel()
        let closeWorkItem = DispatchWorkItem { [weak self] in
            guard let self, self.isPresented, !self.isKeyWindow else { return }
            self.close()
        }
        pendingResignClose = closeWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: closeWorkItem)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// 详情列展开/收起时同步窗口宽度：左边缘钉住，列表原地不动，详情列向右生长。
    func resize(showsPreview: Bool) {
        guard isPresented else { return }
        let next = ClipboardPanelLayout.resizedFrame(
            frame,
            showsPreview: showsPreview,
            visibleFrame: (screen ?? NSScreen.main)?.visibleFrame
        )
        guard abs(next.width - frame.width) > 0.5 else { return }
        // AppKit's animated resize re-composites the material-backed hosting
        // view and can replay a slide-in of the whole panel. Keep this a
        // single immediate frame change; opening/closing the panel is separate.
        setFrame(next, display: true, animate: false)
    }

    private func positionOnScreen() {
        guard let screen = NSScreen.main else { return }
        let panelSize = contentView?.fittingSize ?? NSSize(width: ClipboardPanelLayout.listColumnWidth, height: 420)
        let next = ClipboardPanelLayout.positionedFrame(
            contentHeight: panelSize.height,
            savedPosition: model?.settings.panelPosition,
            visibleFrames: NSScreen.screens.map(\.visibleFrame),
            preferredFrame: screen.visibleFrame
        )
        setFrame(next, display: true, animate: false)
    }

    func dragFromHeader(with event: NSEvent) {
        isDraggingFromHeader = true
        windowDrag(self, event)
        // WindowServer tracks asynchronously; mouse-up may never reach the view.
        // Wait for the button to be released instead of saving the pre-drag frame.
        schedulePositionSave()
    }

    func windowDidMove(_ notification: Notification) {
        guard isDraggingFromHeader else { return }
        schedulePositionSave()
    }

    private func schedulePositionSave() {
        pendingPositionSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isDraggingFromHeader else { return }
            if NSEvent.pressedMouseButtons & 1 != 0 {
                self.schedulePositionSave()
            } else {
                self.finishHeaderDrag()
            }
        }
        pendingPositionSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func finishHeaderDrag() {
        pendingPositionSave?.cancel()
        pendingPositionSave = nil
        guard isDraggingFromHeader else { return }
        isDraggingFromHeader = false
        model?.rememberPanelPosition(ClipboardPanelPosition(frame: frame))
        resize(showsPreview: model?.preview.item != nil)
    }

    // MARK: - Keyboard

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKey(event)
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }

    /// 返回 nil 表示事件已被处理；否则放行。
    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard let model else { return event }

        let keyCode = event.keyCode
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)

        switch keyCode {
        case UInt16(kVK_Escape):
            model.closePanel()
            return nil
        case UInt16(kVK_Return):
            model.performActionOnSelection()
            return nil
        case UInt16(kVK_UpArrow):
            model.history.moveSelectionUp()
            model.preview.followSelection(model.history.selectedItem)
            return nil
        case UInt16(kVK_DownArrow):
            model.history.moveSelectionDown()
            model.preview.followSelection(model.history.selectedItem)
            return nil
        case UInt16(kVK_Delete), UInt16(kVK_ForwardDelete):
            // 搜索框聚焦时退格用于编辑搜索词，不删除历史条目。
            guard !isSearchFocused else { return event }
            model.history.deleteSelected()
            model.preview.followSelection(model.history.selectedItem)
            return nil
        default:
            break
        }

        // 数字键 1-9 选择第 N 条未固定条目；搜索框聚焦时放行用于输入。
        if !isSearchFocused, let digit = Self.digit(for: keyCode) {
            model.history.selectUnpinnedItem(at: digit)
            model.preview.followSelection(model.history.selectedItem)
            return nil
        }

        // 字母键选择固定条目（仅当搜索框未聚焦时，避免干扰输入）。
        if !isSearchFocused, flags.isEmpty || flags == [.shift],
           let character = Self.character(for: keyCode) {
            if model.history.selectPinnedItem(withPin: character.lowercased()) {
                model.preview.followSelection(model.history.selectedItem)
                return nil
            }
        }

        return event
    }

    private var model: ClipboardModel? {
        (contentHostingView.rootView as ClipboardPanelContent).model
    }

    private static func digit(for keyCode: UInt16) -> Int? {
        switch keyCode {
        case UInt16(kVK_ANSI_1): return 0
        case UInt16(kVK_ANSI_2): return 1
        case UInt16(kVK_ANSI_3): return 2
        case UInt16(kVK_ANSI_4): return 3
        case UInt16(kVK_ANSI_5): return 4
        case UInt16(kVK_ANSI_6): return 5
        case UInt16(kVK_ANSI_7): return 6
        case UInt16(kVK_ANSI_8): return 7
        case UInt16(kVK_ANSI_9): return 8
        default: return nil
        }
    }

    private static func character(for keyCode: UInt16) -> String? {
        let mapping: [UInt16: String] = [
            UInt16(kVK_ANSI_A): "a", UInt16(kVK_ANSI_B): "b", UInt16(kVK_ANSI_C): "c",
            UInt16(kVK_ANSI_D): "d", UInt16(kVK_ANSI_E): "e", UInt16(kVK_ANSI_F): "f",
            UInt16(kVK_ANSI_G): "g", UInt16(kVK_ANSI_H): "h", UInt16(kVK_ANSI_I): "i",
            UInt16(kVK_ANSI_J): "j", UInt16(kVK_ANSI_K): "k", UInt16(kVK_ANSI_L): "l",
            UInt16(kVK_ANSI_M): "m", UInt16(kVK_ANSI_N): "n", UInt16(kVK_ANSI_O): "o",
            UInt16(kVK_ANSI_P): "p", UInt16(kVK_ANSI_Q): "q", UInt16(kVK_ANSI_R): "r",
            UInt16(kVK_ANSI_S): "s", UInt16(kVK_ANSI_T): "t", UInt16(kVK_ANSI_U): "u",
            UInt16(kVK_ANSI_V): "v", UInt16(kVK_ANSI_W): "w", UInt16(kVK_ANSI_X): "x",
            UInt16(kVK_ANSI_Y): "y", UInt16(kVK_ANSI_Z): "z"
        ]
        return mapping[keyCode]
    }
}

// MARK: - Panel content

struct ClipboardPanelContent: View {
    @ObservedObject var model: ClipboardModel
    @FocusState private var searchFocused: Bool

    var body: some View {
        HStack(spacing: 0) {
            listColumn
                .frame(width: ClipboardPanelLayout.listColumnWidth)
            if let previewed = model.preview.item {
                ClipboardPreviewColumn(model: model, item: previewed)
            }
        }
        .background {
            RoundedRectangle(cornerRadius: ClipboardPanelLayout.cornerRadius, style: .continuous)
                .fill(.ultraThinMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: ClipboardPanelLayout.cornerRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.16), lineWidth: 1)
        }
        // 列表始终左对齐。详情立即展开/收起，不把这一变更变成整个面板的转场。
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        .ignoresSafeArea(.container)
        .onChange(of: searchFocused) { _, focused in
            if let panel = windowPanel {
                panel.isSearchFocused = focused
            }
        }
        .onAppear {
            model.history.selectFirst()
            if model.settings.showSearch {
                // 延迟一拍再聚焦：open() 会在异步块里把宿主视图设为
                // first responder，同步设置焦点会被它覆盖，搜索框就无法输入。
                DispatchQueue.main.async { searchFocused = true }
            }
        }
    }

    private var listColumn: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 8)
                .overlay {
                    ClipboardPanelDragHandle()
                        .help(model.t("clipboardDragHint"))
                }

            if model.settings.showSearch {
                searchField
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
            }

            historyList
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            footer
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .padding(.bottom, 9)
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            Image(systemName: "clipboard")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text(model.t("clipboard"))
                .font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 8)
            ClipboardKeyCap(model.settings.hotkey.displayName)
        }
    }

    private var windowPanel: ClipboardPanel? {
        NSApp.keyWindow as? ClipboardPanel
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(
                model.t("clipboardSearchPlaceholder"),
                text: Binding(
                    get: { model.history.searchQuery },
                    set: { model.history.searchQuery = $0 }
                )
            )
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($searchFocused)
            if !model.history.searchQuery.isEmpty {
                Button {
                    model.history.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 30)
        .background(
            Color.primary.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(.primary.opacity(0.07))
        )
    }

    private var historyList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if model.history.items.isEmpty {
                    emptyState
                } else {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(model.history.items.enumerated()), id: \.element.id) { index, item in
                            ClipboardItemRow(
                                item: item,
                                shortcut: shortcutLabels[item.id],
                                isSelected: index == model.history.selectedIndex,
                                imageLabel: model.t("clipboardImageLabel"),
                                plainTextLabel: item.isImage
                                    ? model.t("scToolOCR") + " → " + model.t("clipboardPastePlainText")
                                    : model.t("clipboardPastePlainText"),
                                isRecognizing: model.ocrPasteItemID == item.id,
                                onSelect: {
                                    model.performAction(on: item, modifierFlags: NSEvent.modifierFlags)
                                },
                                onPastePlainText: {
                                    model.pastePlainTextFromRow(item)
                                }
                            )
                            .id(item.id)
                            // 悬停判定挂在带横向留白的整体上：卡片视觉左右各缩进 8pt，
                            // 但触发区铺满整列宽度，指针划向详情列时不会穿过一段「死区」
                            // 而提前开始收起。
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity)
                            .background {
                                if model.preview.item?.id == item.id {
                                    ClipboardHoverRegion(region: .row, id: item.id, controller: model.preview)
                                }
                            }
                            .contentShape(Rectangle())
                            .onContinuousHover { phase in
                                switch phase {
                                case .active:
                                    model.history.selectItem(at: index)
                                    model.preview.beginHover(item)
                                case .ended:
                                    model.preview.endHover(item)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
            .onChange(of: model.history.scrollFollowItemID) { _, itemID in
                guard let itemID else { return }
                withAnimation(.easeOut(duration: 0.12)) {
                    proxy.scrollTo(itemID, anchor: .center)
                }
            }
            .scrollContentBackground(.hidden)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 7) {
            Image(systemName: "clipboard")
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(.tertiary)
            Text(model.t("clipboardHistoryEmpty"))
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 26)
    }

    private var footer: some View {
        HStack(spacing: 9) {
            Text(model.ocrPasteError ?? model.t("clipboardItemCount", model.history.items.count))
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            Spacer(minLength: 4)
            ClipboardKeyHint(keys: "↑↓", label: model.t("clipboardHintSelect"))
            ClipboardKeyHint(
                keys: "⏎",
                label: model.t(model.settings.pasteByDefault ? "clipboardHintPaste" : "clipboardHintCopy")
            )
            ClipboardKeyHint(
                keys: "⌘⏎",
                label: model.t(model.settings.pasteByDefault ? "clipboardHintCopy" : "clipboardHintPaste")
            )
            ClipboardKeyHint(keys: "⌫", label: model.t("clipboardHintDelete"))
        }
    }

    /// 快捷键标签：固定条目用字母，未固定条目按顺序用 1-9。
    /// 整表一次算完，避免每行都重扫一遍历史。
    private var shortcutLabels: [ClipboardItem.ID: String] {
        var labels: [ClipboardItem.ID: String] = [:]
        labels.reserveCapacity(model.history.items.count)
        var unpinnedSlot = 0
        for item in model.history.items {
            if let pin = item.pin {
                labels[item.id] = pin.uppercased()
            } else {
                if unpinnedSlot < 9 {
                    labels[item.id] = "\(unpinnedSlot + 1)"
                }
                unpinnedSlot += 1
            }
        }
        return labels
    }
}

/// Explicit AppKit drag surface: SwiftUI content does not reliably forward
/// movable-background events through NSHostingView. Only the header receives it.
private struct ClipboardPanelDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> ClipboardPanelDragHandleView {
        ClipboardPanelDragHandleView()
    }

    func updateNSView(_ nsView: ClipboardPanelDragHandleView, context: Context) {}
}

private final class ClipboardPanelDragHandleView: NSView {
    override var acceptsFirstResponder: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        (window as? ClipboardPanel)?.dragFromHeader(with: event)
    }
}

// MARK: - Item row

/// 列表行的展示内容加载。渲染只用条目自带的标题与类型，不读内容文件；
/// 缩略图或空标题条目的正文只在行任务里按需读取一次。
enum ClipboardRowLoader {
    struct Content: Sendable {
        var thumbnail: CGImage?
        var text: String?
        var filePath: String?
    }

    /// 标题已经保存的条目不需要再解码完整正文；图片行只需要缩略图。
    static func needsDetailText(for item: ClipboardItem) -> Bool {
        !item.isImage && (item.title.isEmpty || item.contents.contains { $0.type == NSPasteboard.PasteboardType.fileURL.rawValue })
    }

    static func load(
        _ item: ClipboardItem,
        thumbnail: (ClipboardItem) -> CGImage? = { $0.boundedImage(maxPixelSize: 80) },
        text: (ClipboardItem) -> String? = { $0.text },
        fileURLs: (ClipboardItem) -> [URL] = { $0.fileURLs }
    ) -> Content {
        var content = Content()
        if item.isImage {
            content.thumbnail = thumbnail(item)
        } else if needsDetailText(for: item) {
            if let value = text(item) {
                content.text = value
            } else if let url = fileURLs(item).first {
                content.filePath = url.path
            }
        }
        return content
    }

    static func displayText(title: String, text: String?, filePath: String?, imageLabel: String) -> String {
        if let text, !text.isEmpty { return text }
        if let filePath, !filePath.isEmpty { return filePath }
        if !title.isEmpty { return title }
        return imageLabel
    }
}

private struct ClipboardItemRow: View {
    let item: ClipboardItem
    let shortcut: String?
    let isSelected: Bool
    let imageLabel: String
    let plainTextLabel: String
    let isRecognizing: Bool
    let onSelect: () -> Void
    let onPastePlainText: () -> Void

    // 渲染缓存：磁盘内容只在行任务里异步读取一次，视图体只用已缓存的值。
    @State private var cachedThumbnail: NSImage?
    @State private var cachedText: String?
    @State private var cachedFilePath: String?

    var body: some View {
        HStack(spacing: 0) {
            selectionButton
            Button(action: onPastePlainText) {
                Group {
                    if isRecognizing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: item.isImage ? "text.viewfinder" : "textformat")
                    }
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .frame(width: 24, height: 20)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                .frame(width: 32, height: ClipboardPanelLayout.rowHeight)
                .contentShape(Rectangle())
            }
            .disabled(isRecognizing || !item.canPastePlainText)
            .accessibilityLabel(Text(plainTextLabel))
            .help(plainTextLabel)
        }
        .buttonStyle(.plain)
        .background(rowBackground)
        .task(id: item.id) {
            guard item.isImage || ClipboardRowLoader.needsDetailText(for: item) else { return }
            let target = item
            let content = await Task.detached(priority: .utility) {
                ClipboardRowLoader.load(target)
            }.value
            guard !Task.isCancelled else { return }
            cachedThumbnail = content.thumbnail.map {
                NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
            }
            cachedText = content.text
            cachedFilePath = content.filePath
        }
    }

    private var selectionButton: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                leadingVisual
                Text(displayText)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
                if item.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .systemOrange))
                }
                if let appName {
                    Text(appName)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if let shortcut {
                    ClipboardKeyCap(shortcut, prominent: isSelected)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: ClipboardPanelLayout.rowHeight)
            .contentShape(Rectangle())
        }
    }

    /// 行首的 20pt 视觉锚点：图片放缩略图，其余放内容类型图标。
    /// 两者都占满同一个槽位，列表左侧不会再出现空档。
    @ViewBuilder
    private var leadingVisual: some View {
        if let image = cachedThumbnail {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 20, height: 20)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(.primary.opacity(0.10), lineWidth: 0.5)
                )
        } else {
            Image(systemName: item.displayKind.symbolName)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(isSelected ? Color(nsColor: .controlAccentColor) : Color.secondary.opacity(0.75))
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(isSelected ? 0.10 : 0.06))
                )
        }
    }

    private var rowBackground: some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(isSelected
                  ? Color(nsColor: .controlAccentColor).opacity(0.22)
                  : Color.primary.opacity(0.045))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color(nsColor: .controlAccentColor).opacity(0.55), lineWidth: 1)
                }
            }
    }

    private var displayText: String {
        ClipboardRowLoader.displayText(
            title: item.title,
            text: cachedText,
            filePath: cachedFilePath,
            imageLabel: imageLabel
        )
    }

    private var appName: String? {
        ClipboardAppNames.displayName(for: item.application, shortenedTo: 16)
    }
}

// MARK: - Key hints

/// 键帽：面板里所有快捷键提示共用的最小视觉单元。
struct ClipboardKeyCap: View {
    private let text: String
    private let prominent: Bool

    init(_ text: String, prominent: Bool = false) {
        self.text = text
        self.prominent = prominent
    }

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(prominent ? Color(nsColor: .controlAccentColor) : Color.secondary)
            .padding(.horizontal, 4)
            .frame(minWidth: 18)
            .frame(height: 17)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(prominent
                          ? Color(nsColor: .controlAccentColor).opacity(0.20)
                          : Color.primary.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
            )
    }
}

/// 键帽 + 说明文字（「⏎ 粘贴」）。
struct ClipboardKeyHint: View {
    let keys: String
    let label: String

    var body: some View {
        HStack(spacing: 4) {
            ClipboardKeyCap(keys)
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .accessibilityElement(children: .combine)
    }
}

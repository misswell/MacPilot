//
//  QuickSearchView.swift
//  MacPilot
//
//  快速搜索面板的内容视图：顶部输入框 + 应用与文件混排的结果列表。
//
//  三件事在这里说清楚：
//  1. 每行标出分类，应用和文件不会看着像同一种东西；
//  2. 空查询展示最近使用的应用，而不是一个空白框；
//  3. 「查不了」和「没有结果」是两句话——Spotlight 不可用时必须说原因。
//
//  行高固定、懒加载：只有滚到可见范围的行才会去取图标。
//

import AppKit
import SwiftUI

// MARK: - 面板内容

struct QuickSearchPanelContent: View {
    @ObservedObject var model: QuickSearchModel
    @ObservedObject private var icons: QuickSearchIconLoader

    init(model: QuickSearchModel) {
        self.model = model
        self._icons = ObservedObject(wrappedValue: model.icons)
    }

    var body: some View {
        VStack(spacing: 0) {
            inputRow
                .padding(.horizontal, 12)
                .padding(.top, QuickSearchPanelLayout.searchRowTopPadding)
                .padding(.bottom, QuickSearchPanelLayout.searchRowBottomPadding)

            sectionDivider

            resultsArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            sectionDivider

            footer
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 9)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            panelSurface
        }
        // 背景已经是圆角，这里再把整个内容层裁到同一轮廓：
        // 任何一层（包括材质的背板）都不该在窗口边缘留下直角。
        .clipShape(RoundedRectangle(
            cornerRadius: QuickSearchPanelLayout.cornerRadius,
            style: .continuous
        ))
        .overlay {
            QuickSearchPanelResizeHandle()
        }
        .ignoresSafeArea(.container)
        // 面板是即时出现的浮层：任何布局变化都不该变成整个面板的入场动画。
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }

    /// 面板本体用一层不透明的自适应底色，不铺半透明材质。
    /// 材质会把窗口背后的内容透上来：深色模式下压在白色网页上时，面板会被
    /// 冲成中灰、白字几乎读不出来，浅色模式下也会跟着背景一起变亮。
    /// 底色跟随系统外观（浅色近白、深色近黑），正文对比度不再取决于背后是什么。
    private var panelSurface: some View {
        RoundedRectangle(
            cornerRadius: QuickSearchPanelLayout.cornerRadius,
            style: .continuous
        )
        .fill(Color(nsColor: .windowBackgroundColor))
    }

    /// 区块之间只用一根发丝线分隔，不再给每段铺一层背景。
    private var sectionDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(height: 1)
            .padding(.horizontal, 12)
    }

    // MARK: 输入行

    private var inputRow: some View {
        HStack(spacing: 8) {
            dragGrip
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            QuickSearchQueryField(model: model)
                .frame(maxWidth: .infinity)

            if isSearching {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.6)
            } else if !model.query.isEmpty {
                Button {
                    model.updateQuery("")
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(model.t("quickSearchClearQuery"))
            }

            if model.canSearchInFinder {
                Button(model.t("quickSearchSearchInFinder")) {
                    model.searchInFinder()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help(model.t("quickSearchSearchInFinderHelp"))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: QuickSearchPanelLayout.searchRowHeight)
    }

    /// 拖动面与放大镜同处搜索行最左端，不再独占一条顶栏。
    /// SwiftUI 的内容不会可靠地把「可移动背景」上的鼠标事件透传给 `NSHostingView`，
    /// 所以拖动仍交给一个明确的 AppKit 视图（与剪贴板面板同一做法）。
    private var dragGrip: some View {
        QuickSearchPanelDragHandle()
            .frame(width: 14, height: QuickSearchPanelLayout.searchRowHeight)
            .overlay {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.quaternary)
                    .allowsHitTesting(false)
            }
            .help(model.t("quickSearchDragHint"))
    }

    private var isSearching: Bool {
        model.searchPhase != .idle
    }

    // MARK: 结果区

    @ViewBuilder
    private var resultsArea: some View {
        if model.results.isEmpty {
            stateMessage
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        let favoriteLabel = model.t("quickSearchFavoriteMark")
                        ForEach(Array(model.results.enumerated()), id: \.element.id) { index, result in
                            QuickSearchResultRow(
                                result: result,
                                icon: icons.icon(
                                    for: result.url,
                                    pointSize: 24,
                                    key: result.iconKey
                                ),
                                isSelected: index == model.selectedRowIndex,
                                isFavorite: model.favoriteIdentities.contains(result.favoriteIdentity),
                                favoriteLabel: favoriteLabel,
                                categoryLabel: model.t(result.categoryKey),
                                // 用途或描述命中没有名称上的理由可说，就把命中的词放到
                                // 本来表示类别的那枚标签上：这一条为什么出现，一眼看得见。
                                purposeLabel: result.matchedTagTerms.first
                            ) {
                                model.selectRowByHover(at: index)
                            } onActivate: {
                                model.performPrimaryAction(on: result)
                            }
                            .id(result.id)
                            .padding(.horizontal, 8)
                            // 右键菜单作用在这一行上，动作也直接带着这一条结果：
                            // 指针划过会把选中行挪到右键处，但菜单不能因此打到别的条目。
                            .contextMenu {
                                Button(model.t("quickSearchHintOpen")) {
                                    model.performPrimaryAction(on: result)
                                }
                                Button(model.t("quickSearchHintReveal")) {
                                    model.revealSelectionInFinder(on: result)
                                }
                                Divider()
                                Button(
                                    model.t(model.isFavorite(result)
                                            ? "quickSearchMenuRemoveFavorite"
                                            : "quickSearchMenuAddFavorite")
                                ) {
                                    model.toggleFavorite(result)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 3)
                }
                .scrollContentBackground(.hidden)
                // 只有键盘导航发这个令牌；悬停选中不滚动，指针下的行保持不动。
                .onChange(of: model.selectionScrollToken) { _, _ in
                    guard model.results.indices.contains(model.selectedRowIndex) else { return }
                    proxy.scrollTo(model.results[model.selectedRowIndex].id, anchor: .center)
                }
            }
        }
    }

    /// 空结果时到底说什么：索引不可用 ≠ 没有这个文件。
    @ViewBuilder
    private var stateMessage: some View {
        VStack(spacing: 8) {
            if let issue = model.fileSearchIssue {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.orange)
                Text(model.t(issue.messageKey))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else if isSearching {
                ProgressView()
                    .controlSize(.small)
                Text(model.t("quickSearchSearching"))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            } else if model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Image(systemName: "sparkle.magnifyingglass")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(model.t("quickSearchRecentEmpty"))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            } else {
                Image(systemName: "questionmark.folder")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(model.t("quickSearchNoResults", model.query))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Text(model.t("quickSearchMissingFilesHint"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
    }

    // MARK: 底部提示
    //
    // 键帽视图沿用剪贴板面板已有的 `ClipboardKeyCap` / `ClipboardKeyHint`：
    // 它们是纯粹的展示组件，与本模块共用可以避免同一套浮层出现两份排版。
    private var footer: some View {
        HStack(spacing: 9) {
            ClipboardKeyHint(keys: "↑↓", label: model.t("quickSearchHintSelect"))
            ClipboardKeyHint(keys: "⏎", label: model.t("quickSearchHintOpen"))
            ClipboardKeyHint(keys: "⌘⏎", label: model.t("quickSearchHintReveal"))
            ClipboardKeyHint(keys: "⎋", label: model.t("quickSearchHintClose"))
            Spacer(minLength: 4)
            if model.inventory.state == .building {
                Text(model.t("quickSearchIndexBuilding"))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            // 「回到默认位置」从顶栏挪到页脚：顶栏收掉之后，这里仍留着一个
            // 随手可用的入口，设置页里那颗带文字的按钮照旧。
            if model.panelPosition != nil {
                Button {
                    model.resetPanelPosition()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(model.t("quickSearchResetPosition"))
                .accessibilityLabel(model.t("quickSearchResetPosition"))
            }
        }
    }
}

// MARK: - 边框缩放

/// 铺满面板的透明 AppKit 视图：只有落在 6pt 边框带里的点才命中它，
/// 其余事件照常穿过，交给输入框和结果列表。
private struct QuickSearchPanelResizeHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> QuickSearchPanelResizeView { QuickSearchPanelResizeView() }
    func updateNSView(_ nsView: QuickSearchPanelResizeView, context: Context) {}
}

final class QuickSearchPanelResizeView: NSView {
    private var activeEdges: QuickSearchPanelResizeEdges = []
    private var startFrame: NSRect = .zero
    private var startMouseLocation: NSPoint = .zero
    private var resizeBounds: NSRect = .zero

    override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0 else { return nil }
        let localPoint = convert(point, from: superview)
        guard localPoint.x >= bounds.minX, localPoint.x <= bounds.maxX,
              localPoint.y >= bounds.minY, localPoint.y <= bounds.maxY else { return nil }
        return Self.edges(at: localPoint, in: bounds).isEmpty ? nil : self
    }

    override func resetCursorRects() {
        let margin = QuickSearchPanelLayout.resizeMargin
        guard bounds.width > margin * 4, bounds.height > margin * 4 else { return }
        // 四条边先铺满中段，四个角再各自盖一层：圆角上的光标要是斜向的。
        addCursorRect(
            NSRect(x: bounds.minX, y: bounds.minY + margin * 2, width: margin, height: bounds.height - margin * 4),
            cursor: Self.cursor(for: .left)
        )
        addCursorRect(
            NSRect(x: bounds.maxX - margin, y: bounds.minY + margin * 2, width: margin, height: bounds.height - margin * 4),
            cursor: Self.cursor(for: .right)
        )
        addCursorRect(
            NSRect(x: bounds.minX + margin * 2, y: bounds.minY, width: bounds.width - margin * 4, height: margin),
            cursor: Self.cursor(for: .bottom)
        )
        addCursorRect(
            NSRect(x: bounds.minX + margin * 2, y: bounds.maxY - margin, width: bounds.width - margin * 4, height: margin),
            cursor: Self.cursor(for: .top)
        )
        addCursorRect(
            NSRect(x: bounds.minX, y: bounds.minY, width: margin * 2, height: margin * 2),
            cursor: Self.cursor(for: [.bottom, .left])
        )
        addCursorRect(
            NSRect(x: bounds.maxX - margin * 2, y: bounds.maxY - margin * 2, width: margin * 2, height: margin * 2),
            cursor: Self.cursor(for: [.top, .right])
        )
        addCursorRect(
            NSRect(x: bounds.maxX - margin * 2, y: bounds.minY, width: margin * 2, height: margin * 2),
            cursor: Self.cursor(for: [.bottom, .right])
        )
        addCursorRect(
            NSRect(x: bounds.minX, y: bounds.maxY - margin * 2, width: margin * 2, height: margin * 2),
            cursor: Self.cursor(for: [.top, .left])
        )
    }

    /// 斜向光标是 macOS 15 才公开的 API；14 上退回轴向光标。
    private static func cursor(for edges: QuickSearchPanelResizeEdges) -> NSCursor {
        if #available(macOS 15.0, *), let position = frameResizePosition(for: edges) {
            return NSCursor.frameResize(position: position, directions: .all)
        }
        if edges.contains(.left) || edges.contains(.right) { return .resizeLeftRight }
        return .resizeUpDown
    }

    @available(macOS 15.0, *)
    private static func frameResizePosition(
        for edges: QuickSearchPanelResizeEdges
    ) -> NSCursor.FrameResizePosition? {
        if edges == [.top, .left] { return .topLeft }
        if edges == [.top, .right] { return .topRight }
        if edges == [.bottom, .left] { return .bottomLeft }
        if edges == [.bottom, .right] { return .bottomRight }
        if edges == .left { return .left }
        if edges == .right { return .right }
        if edges == .top { return .top }
        if edges == .bottom { return .bottom }
        return nil
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        window?.invalidateCursorRects(for: self)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let edges = Self.edges(at: convert(event.locationInWindow, from: nil), in: bounds)
        guard !edges.isEmpty else { return }
        activeEdges = edges
        startFrame = window.frame
        startMouseLocation = window.convertPoint(toScreen: event.locationInWindow)
        resizeBounds = (window.screen ?? NSScreen.main)?.visibleFrame ?? startFrame
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, !activeEdges.isEmpty else { return }
        let location = window.convertPoint(toScreen: event.locationInWindow)
        let delta = NSSize(
            width: location.x - startMouseLocation.x,
            height: location.y - startMouseLocation.y
        )
        let next = QuickSearchPanelLayout.frameResized(
            from: startFrame, edges: activeEdges, by: delta, within: resizeBounds
        )
        guard next != window.frame else { return }
        window.setFrame(next, display: true)
    }

    override func mouseUp(with event: NSEvent) {
        guard !activeEdges.isEmpty else { return }
        activeEdges = []
        (window as? QuickSearchPanel)?.finishBorderResize()
    }

    private static func edges(at point: NSPoint, in bounds: NSRect) -> QuickSearchPanelResizeEdges {
        let margin = QuickSearchPanelLayout.resizeMargin
        var edges: QuickSearchPanelResizeEdges = []
        if point.x <= bounds.minX + margin {
            edges.insert(.left)
        } else if point.x >= bounds.maxX - margin {
            edges.insert(.right)
        }
        if point.y <= bounds.minY + margin {
            edges.insert(.bottom)
        } else if point.y >= bounds.maxY - margin {
            edges.insert(.top)
        }
        return edges
    }
}

// MARK: - 拖动面

private struct QuickSearchPanelDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> QuickSearchDragHandleView { QuickSearchDragHandleView() }
    func updateNSView(_ nsView: QuickSearchDragHandleView, context: Context) {}
}

final class QuickSearchDragHandleView: NSView {
    override var acceptsFirstResponder: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        (window as? QuickSearchPanel)?.dragFromHeader(with: event)
    }
}

// MARK: - 结果行

private struct QuickSearchResultRow: View {
    let result: QuickSearchResult
    let icon: NSImage?
    let isSelected: Bool
    let isFavorite: Bool
    let favoriteLabel: String
    let categoryLabel: String
    /// 用途标签命中时显示在类别位置上的词（「下载」「图片」）；名称命中为 nil。
    let purposeLabel: String?
    let onSelect: () -> Void
    let onActivate: () -> Void

    var body: some View {
        Button(action: onActivate) {
            HStack(spacing: 9) {
                iconSlot
                VStack(alignment: .leading, spacing: 1) {
                    Text(result.title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(result.subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                // 收藏只用一枚星标说明，不占分类标签的位置：加表头会把
                // 固定行高与键盘下标的对应关系打散。
                if isFavorite {
                    Image(systemName: "star.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .systemYellow))
                        .accessibilityLabel(favoriteLabel)
                }
                Text(purposeLabel ?? categoryLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 6)
                    .frame(height: 16)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isSelected
                                  ? Color.accentColor.opacity(0.16)
                                  : Color.primary.opacity(0.06))
                    )
            }
            .padding(.horizontal, 9)
            .frame(height: QuickSearchPanelLayout.rowHeight)
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .background(rowBackground)
        }
        .buttonStyle(.plain)
        // 连续悬停而不是 onHover：onHover 只在「进入/离开」时触发，呼出面板时
        // 指针若已经压在这一行上，那条补发的事件会把选中行从第一行挪走；改成
        // 连续事件后，闸门可以要求指针真的移动过，同一行内移动也能接着选中。
        .onContinuousHover { phase in
            if case .active = phase { onSelect() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    /// 图标还没到达时先占位，异步取图完成后由 revision 合并刷新。
    @ViewBuilder
    private var iconSlot: some View {
        if let icon {
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 24, height: 24)
        } else {
            Image(systemName: result.categorySymbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
        }
    }

    private var rowBackground: some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(isSelected ? Color.accentColor.opacity(0.26) : Color.clear)
    }
}

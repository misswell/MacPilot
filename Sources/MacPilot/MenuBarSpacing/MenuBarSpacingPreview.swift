import SwiftUI
@preconcurrency import ScreenCaptureKit

// Keep the scrollbar local to this form, even with overlay scrollbars enabled.
struct MenuBarSpacingScroll<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView(.vertical) {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ScrollBar())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private struct ScrollBar: NSViewRepresentable {
        final class Marker: NSView {
            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                guard window != nil, let scroll = enclosingScrollView else { return }
                scroll.scrollerStyle = .legacy
                scroll.hasVerticalScroller = true
                scroll.autohidesScrollers = false
            }
        }
        func makeNSView(context: Context) -> Marker { Marker() }
        func updateNSView(_ nsView: Marker, context: Context) {}
    }
}

enum MenuBarPreviewLayout {
    @MainActor static func spacing(from start: Int, translation: CGFloat) -> Int {
        let limits = MenuBarSpacingStore.range
        return min(limits.upperBound, max(limits.lowerBound, start + Int(translation.rounded())))
    }

    static func width(_ measured: CGFloat, baseline: Int?, proposed: Int?) -> CGFloat {
        guard let baseline, let proposed else { return measured }
        return max(1, measured + CGFloat(proposed - baseline))
    }

    // On macOS 27 the nominal 22 pt status bar can host 30 pt slots.
    static func barHeight(_ items: [MenuBarSpacingItem], top: CGFloat, nominal: CGFloat) -> CGFloat {
        let bottom = items.filter { !$0.collapsed && $0.hosted }
            .map { $0.frame.maxY - top }.filter { $0 <= 40 }.max() ?? 0
        return max(nominal, bottom)
    }

    static func strip(_ items: [MenuBarSpacingItem], display: CGRect, height: CGFloat) -> CGRect? {
        let bar = CGRect(x: display.minX, y: display.minY, width: display.width, height: height)
        let bounds = items.filter { !$0.collapsed }.reduce(CGRect.null) { $0.union($1.frame) }
        guard !bounds.isNull else { return nil }
        let region = CGRect(x: bounds.minX, y: bar.minY, width: bounds.width, height: height)
            .integral.intersection(bar)
        return region.isEmpty ? nil : region
    }

    // AX and ScreenCaptureKit both use top-left coordinates. Only request
    // the status strip. No full display image or on-disk screenshot.
    @MainActor
    static func capture(_ items: [MenuBarSpacingItem]) async -> [String: NSImage] {
        let id = CGMainDisplayID()
        let bounds = CGDisplayBounds(id)
        let nominal = max(NSStatusBar.system.thickness, NSScreen.screens.first?.safeAreaInsets.top ?? 0)
        let height = barHeight(items, top: bounds.minY, nominal: nominal)
        guard CGPreflightScreenCaptureAccess(),
              let rect = strip(items, display: bounds, height: height),
              let content = try? await SCShareableContent.current, !Task.isCancelled,
              let display = content.displays.first(where: { $0.displayID == id }) else { return [:] }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        if #available(macOS 14.2, *) { filter.includeMenuBar = true }
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.sourceRect = rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        config.width = Int(rect.width * 2)
        config.height = Int(rect.height * 2)
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
              !Task.isCancelled, id == CGMainDisplayID(), CGDisplayBounds(id) == bounds else { return [:] }
        let scale = CGFloat(image.width) / rect.width
        var icons: [String: NSImage] = [:]
        for item in items where !item.collapsed {
            let slice = CGRect(x: (item.frame.minX - rect.minX) * scale, y: 0,
                               width: item.frame.width * scale, height: CGFloat(image.height))
            if let crop = image.cropping(to: slice) {
                icons[item.id] = NSImage(cgImage: crop, size: CGSize(width: item.frame.width, height: rect.height))
            }
        }
        return icons
    }
}

struct MenuBarSpacingPreview: View {
    let items: [MenuBarSpacingItem]
    let icons: [pid_t: NSImage]
    let snapshots: [String: NSImage]
    let values: [String: Int]
    let baseline: [pid_t: Int]
    let selected: Set<String>
    let commit: (MenuBarSpacingItem, Int) -> Void
    @EnvironmentObject private var model: MacPilotModel
    @GestureState private var drag: (id: String, value: Int)?
    @State private var hover: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        let gap = index == 0 ? 0 : max(0, item.frame.minX - items[index - 1].frame.maxX)
                        slot(item).padding(.leading, gap)
                    }
                }
                .padding(.vertical, 4)
            }
            HStack {
                if let item = items.first(where: { $0.id == (drag?.id ?? hover) }) {
                    Text(item.name).lineLimit(1)
                    if let value = proposed(item) {
                        Text(model.t("spacingPreviewValue", Double(width(item)), value))
                            .monospacedDigit().fixedSize()
                    } else {
                        Text(model.t("spacingReadOnly"))
                    }
                } else {
                    Text(model.t(selected.count > 1 ? "spacingBatchDrag" : "spacingDrag"))
                }
            }
            .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func proposed(_ item: MenuBarSpacingItem) -> Int? {
        if let drag, let source = items.first(where: { $0.id == drag.id }) {
            if source.bundleID == item.bundleID { return drag.value }
            if selected.contains(source.bundleID), selected.contains(item.bundleID),
               let start = values[source.bundleID], let other = values[item.bundleID] {
                return MenuBarPreviewLayout.spacing(from: other, translation: CGFloat(drag.value - start))
            }
        }
        return values[item.bundleID]
    }

    private func width(_ item: MenuBarSpacingItem) -> CGFloat {
        MenuBarPreviewLayout.width(item.frame.width, baseline: baseline[item.pid], proposed: proposed(item))
    }

    @ViewBuilder
    private func slot(_ item: MenuBarSpacingItem) -> some View {
        let focused = (drag?.id ?? hover) == item.id
        let tile = ZStack {
            if let image = snapshots[item.id] {
                if width(item) > image.size.width {
                    Image(nsImage: image).resizable().blur(radius: 5)
                }
                Image(nsImage: image).fixedSize()
            } else if let icon = icons[item.pid] {
                Image(nsImage: icon).resizable().scaledToFit().frame(width: 16, height: 16)
            } else {
                Image(systemName: "menubar.rectangle")
            }
        }
        .frame(width: width(item), height: snapshots[item.id]?.size.height ?? 28)
        .clipped()
        .overlay {
            if focused { Rectangle().strokeBorder(Color.accentColor, lineWidth: 2) }
            else if selected.contains(item.bundleID) { Rectangle().fill(Color.accentColor.opacity(0.24)) }
        }
        .contentShape(Rectangle())
        .onHover { inside in hover = inside ? item.id : nil }
        .help(item.name)

        if let start = values[item.bundleID] {
            tile.gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($drag) { event, state, _ in
                    state = (item.id, MenuBarPreviewLayout.spacing(from: start, translation: event.translation.width))
                }
                .onEnded { event in
                    let value = MenuBarPreviewLayout.spacing(from: start, translation: event.translation.width)
                    if value != start { commit(item, value) }
                })
        } else {
            tile
        }
    }
}

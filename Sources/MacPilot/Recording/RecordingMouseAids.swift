//
//  RecordingMouseAids.swift
//  MacPilot
//
//  Cursor-anchored recording aids: the highlight ring that visualizes
//  mouse activity and the 3x screen magnifier. Both are frameless windows
//  driven by one global mouse monitor while a recording runs, and both are
//  excluded from the recorder's self-exclusion list so they appear in the
//  captured video.
//

import AppKit
import OSLog
@preconcurrency import ScreenCaptureKit
import SwiftUI

/// The highlight ring that follows the cursor while recording. Rings are
/// color-coded per button (left blue, right purple, other orange) and fade
/// between pressed (0.8) and idle (0.3) opacity. When cursor capture is
/// disabled the ring additionally draws a filled dot, because the real
/// pointer is not part of the video.
struct MouseHighlightRingView: View {
    var event: NSEvent
    var showsCursor: Bool

    private var isPressed: Bool {
        switch event.type {
        case .rightMouseDown, .rightMouseDragged,
             .leftMouseDown, .leftMouseDragged,
             .otherMouseDown, .otherMouseDragged:
            return true
        default:
            return false
        }
    }

    private var opacity: Double { isPressed ? 0.8 : 0.3 }

    private var color: Color {
        switch event.type {
        case .rightMouseDown, .rightMouseDragged: return .purple
        case .leftMouseDown, .leftMouseDragged: return .blue
        case .otherMouseDown, .otherMouseDragged: return .orange
        default: return .gray
        }
    }

    private var strokeColor: Color {
        switch event.type {
        case .leftMouseUp, .rightMouseUp, .otherMouseUp, .mouseMoved: return .black
        default: return .clear
        }
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(.clear)
                .overlay(
                    ZStack {
                        Circle()
                            .stroke(style: StrokeStyle(lineWidth: 4))
                            .foregroundColor(strokeColor.opacity(0.3))
                            .padding(4)
                        Circle()
                            .stroke(style: StrokeStyle(lineWidth: 4))
                            .foregroundColor(color.opacity(opacity))
                            .padding(8)
                        Circle()
                            .stroke(style: StrokeStyle(lineWidth: 1))
                            .foregroundColor(.gray)
                            .opacity(isPressed ? 0.3 : 0.0)
                            .padding(10)
                    }
                )
            if !showsCursor {
                Circle()
                    .fill(color.opacity(opacity))
                    .frame(width: 8, height: 8)
            }
        }
    }
}

/// Drives the mouse highlight ring window with a global event monitor and
/// forwards the same events to the magnifier.
@MainActor
final class ScreenRecordingMouseHighlighter {
    static let shared = ScreenRecordingMouseHighlighter()

    private var ringWindow: NSWindow?
    private var monitor: Any?
    private var showsCursor = true
    private var highlight = true

    /// Registers the global mouse monitor that moves the highlight (and
    /// the magnifier, when enabled) during a recording.
    func startMonitoring(showsCursor: Bool = true, highlight: Bool = true) {
        self.highlight = highlight
        self.showsCursor = showsCursor
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.scrollWheel, .mouseMoved, .rightMouseUp, .rightMouseDown, .rightMouseDragged,
                       .leftMouseUp, .leftMouseDown, .leftMouseDragged, .otherMouseUp, .otherMouseDown, .otherMouseDragged]
        ) { [weak self] event in
            Task { @MainActor in
                self?.route(event: event)
            }
        }
    }

    func stopMonitoring() {
        ringWindow?.orderOut(nil)
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        ScreenRecordingMagnifier.shared.stop()
    }

    private func route(event: NSEvent) {
        guard monitor != nil else { return }
        if highlight { moveRing(for: event) }
        ScreenRecordingMagnifier.shared.follow(event: event)
    }

    private func moveRing(for event: NSEvent) {
        if ringWindow == nil {
            ringWindow = makeRingWindow()
        }
        guard let ringWindow else { return }
        if event.type == .scrollWheel {
            ringWindow.orderOut(nil)
            return
        }
        let location = NSEvent.mouseLocation
        var frame = ringWindow.frame
        frame.origin = NSPoint(x: location.x - frame.width / 2, y: location.y - frame.height / 2)
        ringWindow.contentView = NSHostingView(
            rootView: MouseHighlightRingView(event: event, showsCursor: showsCursor)
        )
        ringWindow.setFrameOrigin(frame.origin)
        ringWindow.orderFront(nil)
    }

    private func makeRingWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -70, y: -70, width: 70, height: 70),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.title = "Mouse Pointer"
        window.level = .screenSaver
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        return window
    }
}

/// The 3x magnifier window that trails the cursor during a recording,
/// toggled by hotkey. The snapshot comes from ScreenCaptureKit with this
/// app's windows excluded.
struct MagnifierContentView: View {
    var snapshot: NSImage

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.clear)
                .overlay(
                    Rectangle()
                        .stroke(style: StrokeStyle(lineWidth: 2))
                        .padding(1)
                        .foregroundColor(.blue.opacity(0.5))
                )
                .background(
                    Image(nsImage: snapshot)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: snapshot.size.width * 3, height: snapshot.size.height * 3)
                )
        }
    }
}

@MainActor
final class ScreenRecordingMagnifier {
    static let shared = ScreenRecordingMagnifier()

    private var magnifierWindow: NSWindow?
    private weak var engine: ScreenRecordingEngine?
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var pending: CGPoint?

    func toggle(engine: ScreenRecordingEngine) -> Bool {
        if self.engine != nil { stop(); return false }
        self.engine = engine
        refresh()
        return true
    }

    func stop() {
        generation = UUID()
        task?.cancel()
        task = nil
        pending = nil
        engine = nil
        magnifierWindow?.orderOut(nil)
        magnifierWindow = nil
    }

    func follow(event: NSEvent) {
        guard engine != nil, event.type != .scrollWheel else { return }
        refresh()
    }

    private func refresh() {
        guard let engine else { return }
        pending = NSEvent.mouseLocation
        guard task == nil else { return }
        let token = generation
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.generation == token { self.task = nil } }
            while let point = self.pending, !Task.isCancelled {
                self.pending = nil
                let image = await engine.magnifiedImage(at: point)
                guard self.generation == token, self.engine === engine, !Task.isCancelled else { return }
                guard let image else { self.magnifierWindow?.orderOut(nil); continue }
                let window = self.magnifierWindow ?? self.makeWindow()
                self.magnifierWindow = window
                window.contentView = NSHostingView(rootView: MagnifierContentView(snapshot: NSImage(cgImage: image, size: .zero)))
                guard let bounds = engine.magnifierBounds,
                      let origin = Self.placement(at: point, size: window.frame.size, in: bounds) else {
                    window.orderOut(nil)
                    continue
                }
                window.setFrameOrigin(origin)
                window.orderFront(nil)
            }
        }
    }

    /// Keep the magnifier out of its own 134 × 116 source. On a tiny
    /// selection it is safer to hide it than magnify the previous overlay.
    static func placement(at point: CGPoint, size: CGSize, in bounds: CGRect) -> CGPoint? {
        guard bounds.contains(point), bounds.width >= size.width, bounds.height >= size.height else { return nil }
        let x = min(max(point.x - size.width / 2, bounds.minX), bounds.maxX - size.width)
        let y = min(max(point.y - size.height / 2, bounds.minY), bounds.maxY - size.height)
        return [CGPoint(x: point.x + 76, y: y), CGPoint(x: point.x - size.width - 76, y: y),
                CGPoint(x: x, y: point.y + 68), CGPoint(x: x, y: point.y - size.height - 68)]
            .first { bounds.contains(CGRect(origin: $0, size: size)) }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -402, y: -402, width: 402, height: 348),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.title = "Screen Magnifier"
        window.level = .floating
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        return window
    }
}

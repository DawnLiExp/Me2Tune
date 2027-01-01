import AppKit
import SwiftUI
import Testing
@testable import Me2Tune

@MainActor
struct HoverTrackingTests {
    @Test("滚动时只在行的可见部分切换高亮")
    func clippedRow() {
        let window = PointerWindow()
        defer { window.close() }
        let clip = NSView(frame: NSRect(x: 50, y: 100, width: 420, height: 80))
        clip.clipsToBounds = true
        window.contentView?.addSubview(clip)
        let row = HoverTrackingView(frame: NSRect(x: 0, y: -5, width: 420, height: 54))
        var changes: [Bool] = []
        row.onHoverChange = { changes.append($0) }
        clip.addSubview(row)

        for y in [97.0, 101, 130, 98] {
            window.pointer = NSPoint(x: 100, y: y)
            row.updateTrackingAreas()
        }
        #expect(changes == [true, false])
    }

    @Test("曲目信息、工具栏和搜索结果不会让主窗口逐次跟踪鼠标移动")
    func localControlTracking() {
        let window = PointerWindow()
        defer { window.close() }
        let host = NSHostingView(rootView: VStack {
            ControlSectionView(
                currentTrack: nil, duration: 0, isPlaying: false, canGoPrevious: false,
                canGoNext: false, repeatMode: .off, onPlayPause: {}, onPrevious: {},
                onNext: {}, onSeek: { _ in }, onToggleRepeat: {}, onToggleMute: {}, volume: .constant(1)
            )
            ToolbarButtonView(icon: "plus.circle", tooltip: "Add", action: {})
            SearchResultRowView(title: "Track", subtitle: "Artist", icon: "music.note", onTap: {})
        })
        window.showContent(host)

        #expect(!host.trackingAreas.contains { $0.options.contains(.mouseMoved) })
        #expect(hoverViews(in: host).count == 3)
    }

    @Test("播放列表高亮在鼠标进出时保留淡入淡出")
    func playlistRowFade() throws {
        let window = PointerWindow()
        defer { window.close() }
        let defaults = try #require(UserDefaults(suiteName: "Me2Tune.HoverTests.\(UUID())"))
        let track = AudioTrack(id: UUID(), url: URL(fileURLWithPath: "/tmp/test.wav"), title: "Track",
                               artist: nil, albumTitle: nil, duration: 10, format: .unknown)
        let host = NSHostingView(rootView: SongRowView(track: track, index: 0, isPlaying: false)
            .defaultAppStorage(defaults))
        window.showContent(host)
        let row = try #require(hoverViews(in: host).first)
        let layer = try #require(row.layer)
        // Exercise the fade independently of the offscreen window's visible rect.
        for inside in [true, false] {
            let event = try #require(NSEvent.enterExitEvent(
                with: inside ? .mouseEntered : .mouseExited, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
            ))
            if inside {
                row.mouseEntered(with: event)
            } else {
                row.mouseExited(with: event)
            }
            #expect(layer.opacity == (inside ? 1 : 0))
            #expect(layer.animation(forKey: "opacity")?.duration == 0.15)
        }
    }

    private func hoverViews(in view: NSView) -> [HoverTrackingView] {
        if let hover = view as? HoverTrackingView { return [hover] }
        return view.subviews.flatMap { hoverViews(in: $0) }
    }
}

private final class PointerWindow: NSWindow {
    var pointer = NSPoint(x: -1, y: -1)
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }

    init() {
        super.init(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 300),
                   styleMask: .borderless, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
    }

    func showContent(_ view: NSView) {
        contentView = view
        orderBack(nil)
        view.layoutSubtreeIfNeeded()
        displayIfNeeded()
    }
}

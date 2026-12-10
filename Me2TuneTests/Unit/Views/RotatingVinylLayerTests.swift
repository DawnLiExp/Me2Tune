import AppKit
import SwiftUI
import Testing
@testable import Me2Tune

@MainActor
struct RotatingVinylLayerTests {
    @Test("暂停旋转后替换封面不留下冻结的过渡动画")
    func replaceArtworkWhilePaused() throws {
        let first = try #require(NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil))
        let next = try #require(NSImage(systemSymbolName: "square.fill", accessibilityDescription: nil))
        let host = NSHostingView(rootView: RotatingVinylLayer(artwork: first, shouldRotate: true, vinylSize: 280))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 280, height: 280),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderBack(nil)

        func display() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
        }
        display()
        let vinyl = try #require(findVinyl(in: host))
        let layer = try #require(vinyl.artworkLayer)
        host.rootView = RotatingVinylLayer(artwork: first, shouldRotate: false, vinylSize: 280)
        display()
        try #require(vinyl.containerLayer?.speed == 0)

        host.rootView = RotatingVinylLayer(artwork: next, shouldRotate: false, vinylSize: 280)
        display()
        #expect(layer.contents as? NSImage === next)
        #expect(layer.animation(forKey: "contents") == nil)
        #expect(vinyl.containerLayer?.speed == 0)
    }

    private func findVinyl(in view: NSView) -> VinylHostView? {
        if let vinyl = view as? VinylHostView { return vinyl }
        for child in view.subviews {
            if let vinyl = findVinyl(in: child) { return vinyl }
        }
        return nil
    }
}

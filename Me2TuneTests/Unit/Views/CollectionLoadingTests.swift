import AppKit
import SwiftUI
import Testing
@testable import Me2Tune

@MainActor
struct CollectionLoadingTests {
    @Test("恢复播放时，收藏页等完整列表读完再显示专辑")
    func restoredAlbumDuringLoad() async throws {
        let data = try createTestDataService()
        let albums = ["First", "Restored"].map { Album(id: UUID(), name: $0, folderURL: nil, tracks: []) }
        let gate = SuspensionGate()
        let manager = CollectionManager(libraryStore: LibraryStore(dataService: data)) {
            await gate.suspend()
            return albums
        }
        manager.populateWithSingleAlbum(albums[1])
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: manager, dataService: data)
        let player = PlayerViewModel(coordinator: coordinator)
        let host = NSHostingView(rootView: ContentSectionView(
            selectedTab: .constant(.collections), isPlaylistCollapsed: .constant(false), selectedAlbumId: .constant(nil),
            playerViewModel: player, collectionManager: manager, onExportPlaylist: {}, onClearPlaylist: {},
            onClearCollections: {}, onOpenFilePicker: {}, onPlaylistDrop: { _ in }
        ).environment(manager).environment(player))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 500, height: 470),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderBack(nil)

        let titles = albums.map(\.name)
        func displayedTitles() -> [String] {
            func labels(in view: NSView) -> [String] {
                if let label = view as? NSTextField { return [label.stringValue] }
                return view.subviews.flatMap { labels(in: $0) }
            }
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            return labels(in: host).filter { titles.contains($0) }
        }

        try await requireEventually { gate.isWaiting }
        #expect(displayedTitles().isEmpty)
        gate.finish()

        let deadline = ContinuousClock.now + .seconds(2)
        while displayedTitles().count < titles.count && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(displayedTitles() == titles)
    }
}

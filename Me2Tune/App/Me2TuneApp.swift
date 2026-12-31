//
//  Me2TuneApp.swift
//  Me2Tune
//
//  应用入口 - Full 模式主窗口 + 文件打开协调
//

import OSLog
import SwiftData
import SwiftUI

private let logger = Logger.app

@main
enum Me2TuneEntry {
    @MainActor static func main() {
        #if DEBUG
        // Hosted unit tests build their own player and store.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            Me2TuneTestHost.main()
            return
        }
        #endif
        Me2TuneApp.main()
    }
}

#if DEBUG
private struct Me2TuneTestHost: App {
    var body: some Scene {
        Settings { EmptyView() }
    }
}
#endif

struct Me2TuneApp: App {
    private let dataService: DataService
    private let statisticsManager: StatisticsManager
    private let tagMetadataSynchronizer: TagMetadataSynchronizer
    @State private var isMigrationFailed: Bool
    @State private var collectionManager: CollectionManager
    @State private var playerViewModel: PlayerViewModel
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    init() {
        logger.debug("🚀 Me2TuneApp.init() START")

        let data = DataService.shared
        dataService = data
        statisticsManager = StatisticsManager(dataService: data)
        _isMigrationFailed = State(wrappedValue: data.isMigrationFailed)

        // ✅ 单一初始化路径：CollectionManager -> PlaybackCoordinator -> PlayerViewModel
        let libraryStore = LibraryStore(dataService: data)
        let manager = CollectionManager(libraryStore: libraryStore)
        _collectionManager = State(wrappedValue: manager)

        let artworkProvider = ArtworkCacheService.shared
        let coordinator = PlaybackCoordinator(collectionManager: manager, libraryStore: libraryStore,
                                              statisticsManager: statisticsManager, artworkProvider: artworkProvider)
        tagMetadataSynchronizer = TagMetadataSynchronizer(store: libraryStore, collectionManager: manager,
                                                          playback: coordinator, artworkProvider: artworkProvider, lyricsCache: .shared)
        let viewModel = PlayerViewModel(coordinator: coordinator)
        _playerViewModel = State(wrappedValue: viewModel)

        logger.debug("✅ Me2TuneApp initialized - @Observable architecture")
    }

    var body: some Scene {
        Window("Me2Tune", id: "main") {
            ContentView(isMigrationFailed: isMigrationFailed, tagMetadataSynchronizer: tagMetadataSynchronizer,
                        onTagEditorChanged: { appDelegate.tagEditor = $0 })
                .frame(minWidth: 495)
                .environment(playerViewModel)
                .environment(\.playbackProgressState, playerViewModel.playbackProgressState)
                .environment(collectionManager)
                .background(MainWindowReader(onResolve: setupAppDelegate))
                // ✅ 双保险：捕获 SwiftUI 层级的 URL 打开事件
                // (AirDrop、Handoff、拖拽到 Dock 图标等场景可能走这里)
                .onOpenURL { url in
                    logger.debug("🔗 SwiftUI onOpenURL triggered: \(url.lastPathComponent)")
                    // 转发给 AppDelegate 统一处理
                    appDelegate.application(NSApp, open: [url])
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.automatic)
        .defaultSize(width: 495, height: 800)
        .defaultPosition(.center)
        .modelContainer(dataService.modelContainer)
        .commands {
            CommandGroup(replacing: .newItem) {}

            CommandGroup(replacing: .appTermination) {
                Button("quit_app") { appDelegate.requestQuit() }
                    .keyboardShortcut("q", modifiers: .command)
            }

            CommandGroup(after: .windowArrangement) {
                Button(String(localized: "lyrics_menu_item")) {
                    LyricsWindowController.shared.show()
                }
                .keyboardShortcut("l", modifiers: .command)
            }
        }

        Settings {
            SettingsView(statisticsViewModel: StatisticsViewModel(
                readOverview: {
                    let loaded = LoadedLibrary(collection: collectionManager, playlist: playerViewModel.playlistManager)
                    return try await dataService.fetchLibraryOverview(using: loaded)
                },
                statisticsManager: statisticsManager
            ), restartApp: { appDelegate.requestRestart() },
               resetDatabase: { appDelegate.requestRestart(reset: dataService) })
        }
    }

    // MARK: - Setup

    /// ✅ 优化：更清晰的初始化顺序和日志
    private func setupAppDelegate(window: NSWindow) {
        guard appDelegate.fullModeWindow !== window else { return }

        // 设置窗口标识符，用于后续查找
        window.identifier = NSUserInterfaceItemIdentifier("main")

        // ✅ 按依赖顺序设置 AppDelegate 属性
        appDelegate.registerFullModeWindow(window)
        appDelegate.playerViewModel = playerViewModel
        Task { [collectionManager] in
            await collectionManager.ensureLoaded()
        }

        // ✅ 创建并启动 WindowStateMonitor
        let monitor = WindowStateMonitor()
        appDelegate.windowStateMonitor = monitor
        monitor.startMonitoring(window: window)

        playerViewModel.injectWindowStateMonitor(monitor)

        // ✅ 设置歌词窗口控制器
        LyricsWindowController.shared.setup(playerViewModel: playerViewModel, dockingCoordinator: appDelegate.dockingCoordinator)

        logger.info("🚀 App initialization complete - @Observable architecture active")
    }
}

private struct MainWindowReader: NSViewRepresentable {
    let onResolve: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onResolve = onResolve
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.onResolve = onResolve
    }

    final class ReaderView: NSView {
        var onResolve: (@MainActor (NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            Task { @MainActor [weak self, weak window] in
                await Task.yield()
                guard let self, let window, self.window === window else { return }
                self.onResolve?(window)
            }
        }
    }
}

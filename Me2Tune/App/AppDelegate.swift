//
//  AppDelegate.swift
//  Me2Tune
//
//  应用代理 - 管理窗口模式切换 + 文件打开处理
//

import AppKit
import Carbon

import OSLog
import SwiftUI

private let logger = Logger.app

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let dockingCoordinator = WindowDockingCoordinator()
    private var windowDelegate: WindowInterceptor?
    private var miniWindowController: MiniWindowController?
    
    private var windowCommandMonitor: Any?
    
    weak var tagEditor: TagEditorModel?

    weak var fullModeWindow: NSWindow?
    weak var playerViewModel: PlayerViewModel?
    
    // ✅ WindowStateMonitor 由 AppDelegate 持有，确保生命周期稳定
    var windowStateMonitor: WindowStateMonitor?
    
    private var currentDisplayMode: DisplayMode = .full

    func registerFullModeWindow(_ window: NSWindow) {
        fullModeWindow = window
        configureFullModeWindow()
        if currentDisplayMode == .full {
            dockingCoordinator.bindPlayer(window, mode: .full)
        }
    }
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleQuitEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEQuitApplication))
        // ✅ 确保启动时总是Full模式
        UserDefaults.standard.set(DisplayMode.full.rawValue, forKey: "displayMode")
        
        setupWindowCommandHandler()
        configureFullModeWindow()
        setupDisplayModeObserver()
        
        logger.info("🚀 Application launched successfully")
    }
    
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    /// Run before AppKit dismisses modal SwiftUI sheets and clears their editing state.
    func requestQuit(prepare: @escaping () -> Bool = { true }, reply: @escaping (Bool) -> Void = { _ in }) {
        let finish: (Bool) -> Void = { [weak tagEditor] approved in
            let allowed = approved && prepare()
            reply(allowed)
            guard allowed else { return }
            tagEditor?.editingWindow?.preventsApplicationTerminationWhenModal = false
            NSApp.terminate(nil)
        }
        if let tagEditor { tagEditor.requestTermination(reply: finish) }
        else { finish(true) }
    }

    func requestRestart(reset database: DataService? = nil) {
        requestQuit(prepare: {
            do {
                try database?.resetDatabase()
            } catch {
                let alert = NSAlert(error: error)
                alert.messageText = String(localized: "settings_reset_db_failed")
                alert.informativeText = error.localizedDescription
                alert.runModal()
                return false
            }

            // LaunchServices disallows a second instance. Wait for this process to exit.
            let task = Process()
            task.executableURL = URL(filePath: "/bin/sh")
            task.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.1; done; exec /usr/bin/open "$2""#,
                              "restart", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
            do {
                try task.run()
                return true
            } catch {
                NSAlert(error: error).runModal()
                return false
            }
        })
    }

    @objc private func handleQuitEvent(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        let manager = NSAppleEventManager.shared()
        guard let suspension = manager.suspendCurrentAppleEvent() else { requestQuit(); return }
        requestQuit(reply: { allowed in
            if !allowed {
                manager.replyAppleEvent(forSuspensionID: suspension).setParam(
                    NSAppleEventDescriptor(int32: Int32(userCanceledErr)), forKeyword: AEKeyword(keyErrorNumber))
            }
            manager.resume(withSuspensionID: suspension)
        })
    }

    func applicationWillTerminate(_ notification: Notification) {
        RemoteCommandController.shared.disable()
        
        if let viewModel = playerViewModel {
            viewModel.saveState()
            logger.info("💾 Playback state saved on termination")
        }
        
        cleanup()
    }
    
    // MARK: - File Opening
    
    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        logger.debug("📂 Open single file: \(filename)")
        let url = URL(fileURLWithPath: filename)
        handleOpenFiles([url])
        return true
    }
    
    func application(_ application: NSApplication, open urls: [URL]) {
        logger.info("📂 Open \(urls.count) file(s) from system")
        handleOpenFiles(urls)
    }
    
    /// ✅ 优化：Mini模式下保持Mini界面，不强制切换
    private func handleOpenFiles(_ urls: [URL]) {
        guard let playerViewModel else {
            logger.error("❌ PlayerViewModel not available for file opening")
            return
        }
        
        // 过滤音频文件
        let audioFiles = urls.filter { url in
            AudioFileSupport.isSupportedAudioFile(url)
        }
        
        guard !audioFiles.isEmpty else {
            logger.warning("⚠️ No supported audio files in selection")
            return
        }
        
        logger.info("✅ Processing \(audioFiles.count) audio file(s)")
        
        // ✅ 根据当前模式决定窗口行为
        if currentDisplayMode == .mini {
            // Mini模式：保持界面，确保窗口可见
            logger.debug("📱 Keeping Mini mode for file opening")
            miniWindowController?.show()
        } else {
            // Full模式：激活主窗口
            activateMainWindow()
        }
        
        // ✅ 添加文件并播放（去重 + 精确索引）
        Task { @MainActor in
            let result = await playerViewModel.addTracksToPlaylist(urls: audioFiles)
            if result.failure != nil {
                LibraryErrorAlert.report(result)
                return
            }
            
            let firstFile = audioFiles[0]
            let playIndex: Int? = if let existingIndex = result.existingTrackIndices[firstFile] {
                existingIndex
            } else {
                result.firstNewTrackIndex
            }
            
            if let index = playIndex,
               playerViewModel.playlistManager.tracks.indices.contains(index)
            {
                playerViewModel.playPlaylistTrack(at: index)
                logger.info("▶️ Playing track at index \(index)")
            }
        }
    }
    
    // MARK: - Window Activation
    
    /// ✅ 健壮的窗口激活逻辑
    private func activateMainWindow() {
        // 优先级：fullModeWindow > 标识符匹配 > 第一个非Panel窗口
        let targetWindow: NSWindow? = {
            if let window = fullModeWindow {
                return window
            }
            
            if let window = NSApp.windows.first(where: { window in
                !(window is NSPanel) && window.identifier?.rawValue == "main"
            }) {
                return window
            }
            
            return NSApp.windows.first { !($0 is NSPanel) }
        }()
        
        guard let window = targetWindow else {
            logger.error("❌ No suitable window found for activation")
            return
        }
        
        // ✅ 确保窗口可见且激活
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        
        logger.debug("🎯 Activated window: \(window.title.isEmpty ? "Untitled" : window.title)")
    }
    
    // MARK: - Cleanup
    
    private func cleanup() {
        dockingCoordinator.shutdown()
        displayModeTask?.cancel()
        displayModeTask = nil
        
        if let monitor = windowCommandMonitor {
            NSEvent.removeMonitor(monitor)
            windowCommandMonitor = nil
        }
        
        logger.debug("🧹 AppDelegate resources cleaned up")
    }
    
    // MARK: - Dock Icon Click Handler

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if miniWindowController != nil {
            miniWindowController?.show()
            logger.debug("🔄 Restored Mini window from Dock")
        } else {
            if fullModeWindow?.isMiniaturized == true { fullModeWindow?.deminiaturize(nil) }
            fullModeWindow?.makeKeyAndOrderFront(nil)
            dockingCoordinator.presentationChanged()
            logger.debug("🔄 Restored Full window from Dock")
        }
        
        return false
    }
    
    // MARK: - Display Mode Management
    
    private var displayModeTask: Task<Void, Never>?
    
    private func setupDisplayModeObserver() {
        displayModeTask?.cancel()
        displayModeTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(named: UserDefaults.didChangeNotification) {
                self?.handleDisplayModeChange()
            }
        }
    }
    
    /// ✅ 改进模式切换逻辑，避免重复切换
    private func handleDisplayModeChange() {
        let modeString = UserDefaults.standard.string(forKey: "displayMode") ?? DisplayMode.full.rawValue
        guard let mode = DisplayMode(rawValue: modeString) else { return }
        
        guard mode != currentDisplayMode else { return }
        
        let oldMode = currentDisplayMode
        currentDisplayMode = mode
        
        logger.info("🔄 Display mode change: \(oldMode.rawValue) → \(mode.rawValue)")
        
        if mode == .mini {
            switchToMiniMode()
        } else {
            switchToFullMode()
        }
    }
    
    private func switchToMiniMode() {
        guard let playerViewModel else {
            logger.error("❌ PlayerViewModel not available for Mini mode")
            return
        }
        
        dockingCoordinator.prepareForPlayerChange()
        fullModeWindow?.orderOut(nil)
        
        windowStateMonitor?.forceSetState(.miniVisible)
        
        if miniWindowController == nil {
            miniWindowController = MiniWindowController(
                playerViewModel: playerViewModel,
                windowStateMonitor: windowStateMonitor,
                dockingCoordinator: dockingCoordinator
            )
        }
        miniWindowController?.show()
        
        logger.info("🎵 Switched to Mini mode")
    }

    private func switchToFullMode() {
        dockingCoordinator.prepareForPlayerChange()
        miniWindowController?.close()
        miniWindowController = nil
        
        if let window = fullModeWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            dockingCoordinator.bindPlayer(window, mode: .full)
            window.makeKeyAndOrderFront(nil)
            dockingCoordinator.presentationChanged()
            windowStateMonitor?.forceSetState(.activeFocused)
            logger.info("🖥️ Switched to Full mode")
        } else {
            logger.error("❌ Full mode window not available")
        }
    }
    
    /// ✅ 改进窗口初始化顺序
    private func configureFullModeWindow() {
        guard let window = fullModeWindow else {
            logger.error("❌ Full mode window not set")
            return
        }
        
        windowDelegate = WindowInterceptor { [weak self] in
            guard let editor = self?.tagEditor else { return false }
            editor.requestClose()
            return true
        }
        window.delegate = windowDelegate
        window.isMovableByWindowBackground = true
        window.tabbingMode = .disallowed
        
        // ✅ WindowStateMonitor 的 startMonitoring 在 Me2TuneApp 中调用
        
        logger.debug("✅ Full mode window configured")
    }
    
    // MARK: - Window Commands
    
    private func setupWindowCommandHandler() {
        windowCommandMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
                  let window = NSApp.keyWindow else { return event }

            if event.keyCode == 13 || event.charactersIgnoringModifiers == "w" {
                return self.handleCommandW(for: window) ? nil : event
            }
            if event.keyCode == 1 || event.charactersIgnoringModifiers == "s",
               let editor = self.tagEditor, window === editor.editingWindow, !editor.showUnsavedPrompt {
                editor.save()
                return nil
            }
            return event
        }

        logger.debug("Window command handler installed")
    }

    func handleCommandW(for window: NSWindow) -> Bool {
        if let editor = tagEditor, window === editor.editingWindow {
            if !editor.showUnsavedPrompt { editor.requestClose() }
            return true
        }
        if window === dockingCoordinator.lyricsWindow {
            dockingCoordinator.lyricsWillMiniaturize()
            window.miniaturize(nil)
            return true
        }
        guard window === dockingCoordinator.playerWindow else { return false }
        switch dockingCoordinator.mode {
        case .full: window.miniaturize(nil)
        case .mini: window.orderOut(nil)
        }
        return true
    }
}

// MARK: - Window Interceptor

final class WindowInterceptor: NSObject, NSWindowDelegate {
    private let closeEditor: () -> Bool
    init(closeEditor: @escaping () -> Bool = { false }) { self.closeEditor = closeEditor }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if closeEditor() { return false }
        sender.miniaturize(nil)
        return false
    }
}

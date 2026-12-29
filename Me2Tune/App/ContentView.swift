//
//  ContentView.swift
//  Me2Tune
//
//  主界面视图 - 组件组合器
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    let isMigrationFailed: Bool
    let tagMetadataSynchronizer: TagMetadataSynchronizer
    var onTagEditorChanged: (TagEditorModel?) -> Void = { _ in }
    @State private var tagEditor: TagEditorModel?
    @State private var tagRecoveryError: String?

    @Environment(PlayerViewModel.self) private var playerViewModel
    @Environment(CollectionManager.self) private var collectionManager
    @Environment(\.playbackProgressState) private var playbackProgressState
    
    // Mini 模式切换时，跳过 Full 窗口内容渲染，断开 SwiftUI 观察链
    @AppStorage("displayMode") private var displayMode = DisplayMode.full.rawValue
    
    @State private var albumGlowColor = Color.defaultAlbumGlow
    @State private var previousTrackID: UUID?
    @State private var isDragging = false
    @State private var selectedTab: PlaylistTab = .playlist
    @State private var isPlaylistCollapsed = false
    @State private var isRotationEnabled = true
    @State private var selectedAlbumId: UUID?
    @State private var showSearchOverlay = false
    
    @State private var showExportDialog = false
    @State private var exportAlbumName = ""
    @State private var showClearPlaylistConfirm = false
    @State private var showClearCollectionsConfirm = false
    
    // Full 窗口是否处于激活状态（非 Mini 模式）
    private var isFullModeActive: Bool {
        displayMode == DisplayMode.full.rawValue
    }
    
    var body: some View {
        if isMigrationFailed {
            MigrationFailedView()
        } else {
            mainView
                .environment(\.openTagEditor, openTagEditor)
                .sheet(item: $tagEditor, onDismiss: { onTagEditorChanged(nil) }) { editor in
                    TagEditorView(model: editor)
                }
                .task { await showPendingTagRecovery() }
                .alert("tag_recovery_needed", isPresented: Binding(
                    get: { tagRecoveryError != nil }, set: { if !$0 { tagRecoveryError = nil } }
                )) { Button("ok") { tagRecoveryError = nil } } message: { Text(tagRecoveryError ?? "") }
                .frame(minHeight: 800, maxHeight: .infinity)
                .preferredColorScheme(.dark)
                .onDrop(of: [.fileURL], isTargeted: $isDragging) { providers in
                    handleDrop(providers: providers)
                }
                .modifier(AlertsModifier(
                    showExportDialog: $showExportDialog,
                    exportAlbumName: $exportAlbumName,
                    showClearPlaylistConfirm: $showClearPlaylistConfirm,
                    showClearCollectionsConfirm: $showClearCollectionsConfirm,
                    onExport: exportPlaylistToAlbum,
                    onClearPlaylist: { LibraryErrorAlert.perform("library_clear_playlist_failed") { try playerViewModel.clearPlaylist() } },
                    onClearCollections: { LibraryErrorAlert.perform("library_clear_albums_failed") { try playerViewModel.clearAllAlbums() } }
                ))
                .onChange(of: playerViewModel.currentTrack?.id) { _, newID in
                    updateAlbumGlow(newID: newID)
                }
        }
    }
    
    private func presentTagEditor(track: AudioTrack, recovery: TagSaveReceipt? = nil) {
        guard tagEditor == nil else { return }
        let editor = TagEditorModel(track: track, player: playerViewModel, synchronizer: tagMetadataSynchronizer, recovery: recovery)
        editor.onDismiss = { tagEditor = nil; onTagEditorChanged(nil) }
        tagEditor = editor
        onTagEditorChanged(editor)
    }

    private func showPendingTagRecovery() async {
        do {
            if let receipt = try await TrackTagService.shared.pendingRecovery() {
                let track = AudioTrack(id: receipt.trackID, url: receipt.url,
                    title: receipt.url.deletingPathExtension().lastPathComponent,
                    artist: nil, albumTitle: nil, duration: 0, format: .unknown, bookmark: nil)
                presentTagEditor(track: track, recovery: receipt)
            }
        } catch { tagRecoveryError = error.localizedDescription }
    }

    private func openTagEditor(_ track: AudioTrack) {
        Task {
            await showPendingTagRecovery()
            if tagRecoveryError == nil { presentTagEditor(track: track) }
        }
    }

    // MARK: - Main View
    
    private var mainView: some View {
        ZStack {
            // Mini 模式时跳过所有内容渲染：
            //    - 断开 playbackProgressState 观察链，消除 Full 窗口隐藏后的空跑 re-render
            //    - 销毁 RotatingVinylLayer CALayer，停止 GPU 旋转动画
            //    - 停止 MeshGradient 呼吸循环（task 随视图销毁取消）
            if isFullModeActive {
                BackgroundLayerView(albumGlowColor: albumGlowColor)
                    .ignoresSafeArea(.all)
                mainContentStack
                    .environment(\.controlHoverEnabled, !showSearchOverlay)
                    
                if showSearchOverlay {
                    searchOverlay
                        .transition(.opacity)
                        .zIndex(100)
                }
            }
        }
    }
    
    // 提前提取状态到局部变量，减少对 playerViewModel 的直接访问
    private var mainContentStack: some View {
        @Bindable var viewModel = playerViewModel
        
        // 提前提取所有需要的状态，避免在子视图构建时重复触发 Observation
        let currentTrack = viewModel.currentTrack
        let currentArtwork = viewModel.currentArtwork
        let currentFormat = viewModel.currentFormat
        let isPlaying = viewModel.isPlaying
        let duration = viewModel.duration
        let canGoPrevious = viewModel.canGoPrevious
        let canGoNext = viewModel.canGoNext
        let repeatMode = viewModel.repeatMode
        let isRestoring = viewModel.isRestoring
        
        return VStack(spacing: 0) {
            TopBarSectionView(
                isRotationEnabled: $isRotationEnabled,
                audioFormat: currentFormat,
                onSearchTapped: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showSearchOverlay = true
                    }
                }
            )
            .frame(height: 70)
            .padding(.horizontal, 12)
            
            Spacer()
                .frame(height: 18)
            
            VinylSectionView(
                artwork: currentArtwork,
                isPlaying: isPlaying,
                isRotationEnabled: isRotationEnabled,
                duration: duration,
                isWindowVisible: isFullModeActive,
                isRestoring: isRestoring
            )
            .frame(height: 160)
            .padding(.horizontal, 12)
            
            ControlSectionView(
                currentTrack: currentTrack,
                duration: duration,
                isPlaying: isPlaying,
                canGoPrevious: canGoPrevious,
                canGoNext: canGoNext,
                repeatMode: repeatMode,
                canStartPlayback: viewModel.canStartPlayback,
                isShuffling: viewModel.isShuffling,
                onToggleShuffle: viewModel.toggleShuffle,
                isRestoring: isRestoring,
                onPlayPause: viewModel.togglePlayPause,
                onPrevious: viewModel.previous,
                onNext: viewModel.next,
                onSeek: viewModel.seek,
                onToggleRepeat: viewModel.toggleRepeatMode,
                onToggleMute: viewModel.toggleMute,
                volume: $viewModel.volume
            )
            .fixedSize(horizontal: false, vertical: true)

            ContentSectionView(
                selectedTab: $selectedTab,
                isPlaylistCollapsed: $isPlaylistCollapsed,
                selectedAlbumId: $selectedAlbumId,
                playerViewModel: playerViewModel,
                collectionManager: collectionManager,
                onExportPlaylist: handleExportPlaylist,
                onClearPlaylist: { showClearPlaylistConfirm = true },
                onClearCollections: { showClearCollectionsConfirm = true },
                onOpenFilePicker: openFilePicker,
                onPlaylistDrop: handlePlaylistDrop
            )
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 20)
        }
    }
    
    // MARK: - Search

    private var searchOverlay: some View {
        SearchOverlayView(
            isPresented: $showSearchOverlay,
            searchData: collectionManager.isLoaded || collectionManager.loadError != nil ? SearchOverlayView.SearchData(
                playlist: playerViewModel.playlistManager.tracks,
                albums: collectionManager.albums
            ) : nil,
            onResultSelected: handleSearchResult
        )
        .task { await collectionManager.ensureLoaded() }
    }

    private func handleSearchResult(_ result: SearchOverlayView.SearchResult) {
        switch result.action {
        case .playPlaylistTrack(let index):
            playerViewModel.playPlaylistTrack(at: index)
            
        case .playAlbumTrack(let album, let trackIndex):
            playerViewModel.playAlbum(album, startAt: trackIndex)
            
        case .openAlbum(let album):
            withAnimation(.easeInOut(duration: 0.25)) {
                selectedTab = .collections
                selectedAlbumId = album.id
            }
        }
    }
    
    // MARK: - Actions
    
    private func handleExportPlaylist() {
        exportAlbumName = generateDefaultAlbumName()
        showExportDialog = true
    }
    
    private func generateDefaultAlbumName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return "\(String(localized: "playlist")) \(formatter.string(from: Date()))"
    }
    
    private func exportPlaylistToAlbum(name: String) {
        guard !playerViewModel.playlistManager.isEmpty else { return }
        
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        
        Task {
            do {
                if try await collectionManager.addAlbumFromPlaylist(name: trimmedName, tracks: playerViewModel.playlistManager.tracks) != nil {
                    selectedTab = .collections
                }
            } catch {
                LibraryErrorAlert.show("library_create_album_failed", detail: error.localizedDescription)
            }
        }
    }
    
    private func updateAlbumGlow(newID: UUID?) {
        guard let newID, newID != previousTrackID else { return }
        previousTrackID = newID
        
        withAnimation(.easeInOut(duration: 1.2)) {
            albumGlowColor = Color.albumGlowColors.randomElement() ?? .defaultAlbumGlow
        }
    }
    
    private func openFilePicker() {
        let targetTab = selectedTab
        
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = AudioFileSupport.openPanelTypes
        panel.message = String(localized: "select_files_or_folders")
        
        panel.begin { response in
            guard response == .OK else { return }
            let urls = panel.urls
            
            Task { @MainActor in
                if targetTab == .playlist {
                    handlePlaylistDrop(urls)
                } else {
                    handleCollectionsDrop(urls)
                }
            }
        }
    }
    
    // MARK: - Drag & Drop
    
    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        Task { @MainActor in
            var urls: [URL] = []
            
            for provider in providers {
                guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else {
                    continue
                }
                
                do {
                    let item = try await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier)
                    
                    if let url = item as? URL {
                        urls.append(url)
                    } else if let data = item as? Data,
                              let string = String(data: data, encoding: .utf8)
                    {
                        if let url = URL(string: string) {
                            urls.append(url)
                        } else {
                            let url = URL(fileURLWithPath: string)
                            urls.append(url)
                        }
                    } else if let string = item as? String {
                        if let url = URL(string: string) {
                            urls.append(url)
                        } else {
                            let url = URL(fileURLWithPath: string)
                            urls.append(url)
                        }
                    }
                } catch {
                    continue
                }
            }
            
            if selectedTab == .playlist {
                handlePlaylistDrop(urls)
            } else {
                handleCollectionsDrop(urls)
            }
        }
        
        return true
    }
    
    private func handlePlaylistDrop(_ urls: [URL]) {
        Task { @MainActor in
            LibraryErrorAlert.report(await playerViewModel.addTracksToPlaylist(urls: urls))
        }
    }
    
    private func handleCollectionsDrop(_ urls: [URL]) {
        Task {
            var failures: [AlbumImportFailure] = []
            for url in urls {
                failures += await collectionManager.addAlbum(from: url)
            }
            if !failures.isEmpty {
                let details = failures.map { "\($0.folder.path)\n\($0.error.localizedDescription)" }
                LibraryErrorAlert.show("library_import_albums_failed", detail: details.joined(separator: "\n\n"))
            }
        }
    }
}

@MainActor
enum LibraryErrorAlert {
    static func perform(_ title: LocalizedStringResource, _ change: () throws -> Void) {
        do { try change() }
        catch { show(title, detail: error.localizedDescription) }
    }

    static func report(_ result: AddTracksResult) {
        if let failure = result.failure {
            show("library_add_tracks_failed", detail: failure.localizedDescription)
        }
    }

    static func show(_ title: LocalizedStringResource, detail: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: title)
        alert.informativeText = detail
        alert.addButton(withTitle: String(localized: "ok"))
        if let player = NSApp.orderedWindows.first(where: {
            $0.isVisible && ($0.identifier?.rawValue == "main" || $0.identifier?.rawValue == "mini")
        }) {
            alert.beginSheetModal(for: player)
        } else {
            alert.runModal()
        }
    }
}

// MARK: - Migration Failed View

private struct MigrationFailedView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 48))
                .foregroundColor(.orange)

            Text("migration_failed_title")
                .font(.title2.bold())

            Text("migration_failed_body")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
                .font(.callout)

            Button("migration_open_settings") {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(40)
        .frame(minWidth: 400, minHeight: 800)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Alerts Modifier

struct AlertsModifier: ViewModifier {
    @Binding var showExportDialog: Bool
    @Binding var exportAlbumName: String
    @Binding var showClearPlaylistConfirm: Bool
    @Binding var showClearCollectionsConfirm: Bool
    
    let onExport: (String) -> Void
    let onClearPlaylist: () -> Void
    let onClearCollections: () -> Void
    
    func body(content: Content) -> some View {
        content
            .alert("export_playlist_title", isPresented: $showExportDialog) {
                TextField("album_name", text: $exportAlbumName)
                Button("cancel", role: .cancel) {
                    showExportDialog = false
                }
                Button("export") {
                    if !exportAlbumName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        onExport(exportAlbumName)
                    }
                    showExportDialog = false
                }
                .disabled(exportAlbumName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: {
                Text("export_playlist_message")
            }
            .alert("clear_playlist", isPresented: $showClearPlaylistConfirm) {
                Button("cancel", role: .cancel) {
                    showClearPlaylistConfirm = false
                }
                Button("clear", role: .destructive) {
                    onClearPlaylist()
                    showClearPlaylistConfirm = false
                }
            } message: {
                Text("clear_playlist_confirm")
            }
            .alert("clear_collections", isPresented: $showClearCollectionsConfirm) {
                Button("cancel", role: .cancel) {
                    showClearCollectionsConfirm = false
                }
                Button("clear", role: .destructive) {
                    onClearCollections()
                    showClearCollectionsConfirm = false
                }
            } message: {
                Text("clear_collections_confirm")
            }
    }
}

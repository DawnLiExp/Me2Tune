//
//  MiniPlayerView.swift
//  Me2Tune
//
//  Mini 播放器视图 - 封面填充优化版 + 精细化布局
//

import SwiftUI

struct MiniPlayerView: View {
    static let panelSize = CGSize(width: 440, height: 78)

    @Environment(PlayerViewModel.self) private var playerViewModel
    @Environment(\.playbackProgressState) private var playbackProgressState
    @AppStorage("displayMode") private var displayMode = DisplayMode.full.rawValue
    
    private let miniTheme = MiniPlayerTheme()
    
    var body: some View {
        ZStack {
            miniTheme.colors.containerBackground
                .ignoresSafeArea()
            
            contentView
        }
        .frame(width: Self.panelSize.width, height: Self.panelSize.height)
        .overlay(alignment: .topLeading) {
            // 拖动区域覆盖封面和曲目信息，避开下排的按钮与音量条。
            HStack(alignment: .top, spacing: 0) {
                dragArea.frame(width: Self.panelSize.height, height: Self.panelSize.height)
                dragArea.frame(height: Self.panelSize.height / 2)
            }
        }
        .contextMenu {
            @Bindable var settings = SettingsManager.shared
            Toggle(isOn: $settings.miniAlwaysOnTop) {
                Label(String(localized: "always_on_top"), systemImage: "pin.fill")
            }
        }
    }
    
    // MARK: - Content View

    private var dragArea: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .allowsWindowActivationEvents(true)
    }
    
    private var contentView: some View {
        HStack(spacing: 0) {
            artworkView
                .frame(width: Self.panelSize.height, height: Self.panelSize.height)
            
            VStack(alignment: .leading, spacing: 10) {
                trackInfoRow
                controlsRow // ✅ 直接调用，内部创建 Bindable
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }
    
    // MARK: - Artwork (完全填充)
    
    private var artworkView: some View {
        Group {
            if let artwork = playerViewModel.currentArtwork {
                Image(nsImage: artwork)
                    .resizable()
                    .scaledToFill()
            } else if playerViewModel.isRestoring {
                // 恢复期间不显示默认音乐图标，保持空白
                Rectangle()
                    .fill(Color.white.opacity(0.1))
            } else {
                Rectangle()
                    .fill(Color.white.opacity(0.1))
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: 24))
                            .foregroundColor(.gray.opacity(0.5))
                    )
            }
        }
        .clipped()
        .clipShape(
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 3,
                topTrailingRadius: 3
            )
        )
    }
    
    // MARK: - Track Info Row
    
    private var trackInfoRow: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Text(miniTrackTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(miniTheme.colors.primaryText)
                    .lineLimit(1)
                
                if let track = playerViewModel.currentTrack {
                    Text("•")
                        .font(.system(size: 12))
                        .foregroundColor(miniTheme.colors.secondaryText.opacity(0.5))
                    
                    Text(track.artist ?? String(localized: "unknown_artist"))
                        .font(.system(size: 12))
                        .foregroundColor(miniTheme.colors.secondaryText)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            
            Spacer(minLength: 8)
            
            if playerViewModel.currentTrack != nil {
                Text(remainingTimeString)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(miniTheme.colors.timeDisplayColor)
            }
        }
    }
    
    /// 恢复期间且无曲目时，隐藏 "no_track"
    private var miniTrackTitle: String {
        if let track = playerViewModel.currentTrack {
            return track.title
        }
        return playerViewModel.isRestoring ? "" : String(localized: "no_track")
    }

    private var remainingTimeString: String {
        let remaining = max(0, playerViewModel.duration - playbackProgressState.currentTime)
        guard remaining.isFinite, !remaining.isNaN else { return "-0:00" }
        let minutes = Int(remaining) / 60
        let seconds = Int(remaining) % 60
        return String(format: "-%d:%02d", minutes, seconds)
    }
    
    // MARK: - Controls Row
    
    private var controlsRow: some View {
        @Bindable var viewModel = playerViewModel // ✅ 在这里创建 Bindable
        
        return HStack(spacing: 0) {
            HStack(spacing: 14) {
                HStack(spacing: 8) {
                    shuffleButton
                    repeatButton
                }
                
                HStack(spacing: 8) {
                    controlButton(
                        icon: "backward.end",
                        size: 24,
                        enabled: playerViewModel.canGoPrevious,
                        action: playerViewModel.previous
                    )
                    
                    playPauseButton
                    
                    controlButton(
                        icon: "forward.end",
                        size: 24,
                        enabled: playerViewModel.canGoNext,
                        action: playerViewModel.next
                    )
                }
            }
            
            Spacer(minLength: 24)
            
            HStack(spacing: 16) {
                volumeControl(volume: $viewModel.volume) // ✅ 传递 Binding
                switchToFullButton
            }
        }
    }
    
    private var shuffleButton: some View {
        Button(action: playerViewModel.toggleShuffle) {
            Image(systemName: "shuffle")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(playerViewModel.isShuffling ? miniTheme.colors.accent : miniTheme.colors.controlButtonColor.opacity(0.5))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .help(playerViewModel.isShuffling ? String(localized: "shuffle_on") : String(localized: "shuffle_off"))
        .accessibilityLabel(String(localized: "shuffle"))
        .accessibilityValue(playerViewModel.isShuffling ? String(localized: "shuffle_on") : String(localized: "shuffle_off"))
    }

    // MARK: - Repeat Button
    
    private var repeatButton: some View {
        Button(action: { playerViewModel.toggleRepeatMode() }) {
            Image(systemName: repeatIcon)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(repeatColor)
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
    }
    
    private var repeatIcon: String {
        switch playerViewModel.repeatMode {
        case .off, .all:
            return "repeat"
        case .one:
            return "repeat.1"
        }
    }
    
    private var repeatColor: Color {
        playerViewModel.repeatMode == .off
            ? miniTheme.colors.controlButtonColor.opacity(0.5)
            : miniTheme.colors.accent
    }
    
    // MARK: - Play/Pause Button
    
    /// 恢复期间 transport controls 是否应禁用
    private var miniTransportDisabled: Bool {
        playerViewModel.isRestoring && playerViewModel.currentTrack == nil
    }

    private var playPauseButton: some View {
        Button(action: playerViewModel.togglePlayPause) {
            ZStack {
                Image(systemName: playerViewModel.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(miniTheme.colors.primaryText)
            }
            .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .disabled(miniTransportDisabled || !playerViewModel.canStartPlayback)
        .opacity(miniTransportDisabled ? 1.0 : (playerViewModel.canStartPlayback ? 1.0 : 0.5))
    }
    
    // MARK: - Volume Control
    
    private func volumeControl(volume: Binding<Double>) -> some View {
        HStack(spacing: 6) {
            Button(action: playerViewModel.toggleMute) {
                Image(systemName: volumeIcon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(miniTheme.colors.controlButtonColor)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            
            MiniVolumeSlider(value: volume) // ✅ 直接使用 Binding
                .frame(width: 75, height: 20)
        }
        .frame(height: 24, alignment: .center)
    }
    
    private var volumeIcon: String {
        switch playerViewModel.volume {
        case 0:
            return "speaker.slash.fill"
        case 0.01..<0.33:
            return "speaker.wave.1.fill"
        case 0.33..<0.66:
            return "speaker.wave.2.fill"
        default:
            return "speaker.wave.3.fill"
        }
    }
    
    // MARK: - Switch Button
    
    private var switchToFullButton: some View {
        Button(action: switchToFullMode) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(miniTheme.colors.controlButtonColor.opacity(0.7))
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
    }
    
    private func controlButton(icon: String, size: CGFloat, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size - 8, weight: .medium))
                .foregroundColor(enabled ? miniTheme.colors.controlButtonColor : miniTheme.colors.controlButtonColor.opacity(0.3))
                .frame(width: size, height: size)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
    
    // MARK: - Helpers
    
    private func switchToFullMode() {
        displayMode = DisplayMode.full.rawValue
    }
}

#Preview {
    let data = DataService.shared
    let libraryStore = LibraryStore(dataService: data)
    let collectionManager = CollectionManager(libraryStore: libraryStore)
    let playlist = PlaylistManager(libraryStore: libraryStore)
    let coordinator = PlaybackCoordinator(collectionManager: collectionManager, playlistManager: playlist,
                                          statisticsManager: StatisticsManager(dataService: data))
    let playerViewModel = PlayerViewModel(coordinator: coordinator)
    let windowStateMonitor = WindowStateMonitor()

    MiniPlayerView()
        .environment(playerViewModel)
        .environment(windowStateMonitor)
        .environment(\.playbackProgressState, playerViewModel.playbackProgressState)
}

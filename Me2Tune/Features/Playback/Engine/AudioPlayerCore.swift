//
//  AudioPlayerCore.swift
//  Me2Tune
//
//  音频播放核心 - 纯播放逻辑 + 加载状态返回
//

import Foundation
import OSLog
import SFBAudioEngine

private let logger = Logger.player

// MARK: - Delegate Protocol

@MainActor
protocol AudioPlayerCoreDelegate: AnyObject {
    func playerCoreDidUpdatePlaybackState(_ isPlaying: Bool)
    func playerCoreDidUpdateTime(currentTime: TimeInterval, duration: TimeInterval)
    func playerCoreDidEncounterError(_ error: Error)
    func playerCoreDidChangeSeekTarget(to time: TimeInterval?)
    func playerCoreDidConfirmSeek(to time: TimeInterval)
    func playerCoreDecodingFailed(for track: AudioTrack, isCurrent: Bool)
    func playerCoreDidReachEnd()
    func playerCoreDecodingComplete(for track: AudioTrack)
    func playerCoreNowPlayingChanged(to track: AudioTrack?)
}

// MARK: - Audio Player Core

@MainActor
final class AudioPlayerCore: NSObject {
    weak var delegate: (any AudioPlayerCoreDelegate)?
    
    private var player: AudioPlayer?
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var currentTrack: AudioTrack?
    private var decoderQueue = PlaybackDecoderQueue()
    private let events = AudioPlayerEvents()
    private var eventTask: Task<Void, Never>?
    private struct ActiveSeek {
        let decoderID: ObjectIdentifier
        let target: TimeInterval
        var nextTarget: TimeInterval?
    }

    private var activeSeek: ActiveSeek? {
        didSet { delegate?.playerCoreDidChangeSeekTarget(to: activeSeek?.nextTarget ?? activeSeek?.target) }
    }
    
    var canSeek: Bool {
        guard let player, player.supportsSeeking,
              let decoder = player.currentDecoder,
              ObjectIdentifier(decoder) == decoderQueue.currentID,
              let snapshot = player.positionAndTime else { return false }
        return snapshot.position.frameLength > 0 && snapshot.time.totalTime.isFinite && snapshot.time.totalTime > 0
    }

    typealias RepeatMode = Me2Tune.RepeatMode
    
    var repeatMode: RepeatMode = .off
    private var requestedVolume = 0.7
    private var volumeTask: Task<Void, Never>?
    var outputVolume: Float? { player?.volume }
    
    override init() {
        super.init()
        let stream = events.stream
        eventTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard !Task.isCancelled else { break }
                self?.handle(event)
            }
        }
        logger.debug("AudioPlayerCore initialized")
    }
    
    // MARK: - Playback Control
    
    deinit {
        eventTask?.cancel()
        volumeTask?.cancel()
    }

    func loadTrack(_ track: AudioTrack, startingAt time: TimeInterval = 0) async -> Bool {
        let loadStartedAt = CFAbsoluteTimeGetCurrent()
        logger.info("Loading: \(track.title)")
        ensurePlayerInitialized()
        guard let player else { return false }
        player.pause()
        decoderQueue.reset()
        activeSeek = nil
        isPlaying = false
        currentTrack = track
        currentTime = 0
        duration = track.duration

        do {
            try enqueueCurrentDecoder(for: track, startingAt: time, player: player)
            delegate?.playerCoreDidUpdatePlaybackState(false)
            delegate?.playerCoreDidUpdateTime(currentTime: currentTime, duration: duration)
            logger.logPerformance("Track load", duration: CFAbsoluteTimeGetCurrent() - loadStartedAt)
            return true
        } catch {
            decoderQueue.reset()
            player.stop()
            delegate?.playerCoreDidEncounterError(AppError.audioLoadFailed(track.url))
            return false
        }
    }

    private func enqueueCurrentDecoder(for track: AudioTrack, startingAt time: TimeInterval, player: AudioPlayer) throws {
        let decoder = try Self.makeDecoder(for: track)
        if time > 0 {
            // Seek before enqueueing: a paused engine may not yet expose a current decoder.
            if !decoder.isOpen { try decoder.open() }
            guard time.isFinite, decoder.supportsSeeking, decoder.length > 0 else {
                throw AppError.audioLoadFailed(track.url)
            }
            let frame = min(time * decoder.processingFormat.sampleRate, Double(decoder.length - 1))
            try decoder.seek(to: Int64(frame))
            currentTime = Double(decoder.position) / decoder.processingFormat.sampleRate
        }
        decoderQueue.register(DecoderReference(decoder), track: track, current: true)
        // Playback starts only when the application confirms playback intent.
        try player.enqueue(decoder, immediate: true)
    }

    var queuedTrackID: UUID? { decoderQueue.queuedTrack?.id }

    func enqueueTrack(_ track: AudioTrack) -> AudioEnqueueResult {
        guard let player else { return .failed }
        logger.info("Enqueuing: \(track.title)")
        // Exactly one future playback instance is owned by this core.
        if let queued = decoderQueue.queuedTrack { return .occupied(queued.id) }
        do {
            let decoder = try Self.makeDecoder(for: track)
            let reference = DecoderReference(decoder)
            decoderQueue.register(reference, track: track, current: false)
            do {
                try player.enqueue(decoder)
            } catch {
                _ = decoderQueue.remove(reference.id)
                throw error
            }
            return .enqueued(track.id)
        } catch {
            delegate?.playerCoreDidEncounterError(AppError.audioLoadFailed(track.url))
            return .failed
        }
    }

    static func makeDecoder(for track: AudioTrack,
                            bufferingEnabled: Bool = UserDefaults.standard.bool(forKey: "audioBufferingEnabled")) throws -> AudioDecoder {
        func decoder(from source: InputSource) throws -> AudioDecoder {
            // MPEG probing can match bytes inside Opus packets when the extension is .ogg or .oga.
            if track.format.codec == "Ogg Opus" {
                return try AudioDecoder(inputSource: source, decoderName: .oggOpus)
            }
            return try AudioDecoder(inputSource: source)
        }
        let url = track.resolveURL()
        if bufferingEnabled {
            let isNetwork = AudioBufferDetector.isNetworkStorage(url: url)
            if AudioBufferDetector.calculateBufferSize(for: url, bitrate: track.format.bitrate, isNetworkStorage: isNetwork) != nil {
                do {
                    let source = try InputSource(for: url, flags: .loadFilesInMemory)
                    return try decoder(from: source)
                } catch {
                    logger.warning("Buffering failed, using direct playback: \(error)")
                }
            }
        }
        return try decoder(from: InputSource(for: url, flags: []))
    }

    func play() {
        ensurePlayerInitialized()
        guard let player else { return }
        
        do {
            try player.play()
            isPlaying = true
            delegate?.playerCoreDidUpdatePlaybackState(true)
            logger.debug("▶️ Playback started")
        } catch {
            let appError = AppError.audioPlayFailed(error.localizedDescription)
            logger.logError(appError, context: "play")
            delegate?.playerCoreDidEncounterError(appError)
        }
    }
    
    func pause() {
        guard let player else { return }
        
        player.pause()
        isPlaying = false
        delegate?.playerCoreDidUpdatePlaybackState(false)
        logger.debug("⏸ Playback paused")
    }
    
    func seek(to time: TimeInterval) {
        guard time.isFinite, time >= 0, let player, player.supportsSeeking,
              let current = player.currentDecoder,
              ObjectIdentifier(current) == decoderQueue.currentID else { return }
        if activeSeek != nil {
            activeSeek?.nextTarget = time
        } else {
            submitSeek(to: time)
        }
    }

    @discardableResult
    private func submitSeek(to target: TimeInterval) -> Bool {
        guard let player, player.supportsSeeking, let current = player.currentDecoder,
              ObjectIdentifier(current) == decoderQueue.currentID,
              let snapshot = player.positionAndTime else { return false }
        let position = snapshot.position
        let time = snapshot.time
        guard position.frameLength > 0, time.totalTime > 0 else { return false }
        let sampleRate = Double(position.frameLength) / time.totalTime
        let targetFrame = min(target * sampleRate, Double(position.frameLength - 1))
        // Seeking to the existing frame succeeds without generating a callback.
        if targetFrame >= 0, targetFrame < Double(Int64.max), Int64(targetFrame) == position.framePosition {
            confirmSeek(time.currentTime)
            return true
        }
        guard player.seek(time: target) else { return false }
        activeSeek = ActiveSeek(decoderID: ObjectIdentifier(current), target: target)
        return true
    }

    private func confirmSeek(_ time: TimeInterval) {
        guard time.isFinite, time >= 0 else { return }
        currentTime = time
        delegate?.playerCoreDidUpdateTime(currentTime: time, duration: duration)
        delegate?.playerCoreDidConfirmSeek(to: time)
    }

    func setVolume(_ volume: Double, immediately: Bool = true) {
        requestedVolume = volume
        volumeTask?.cancel()
        guard player != nil else { return }
        if immediately {
            applyRequestedVolume()
            return
        }
        volumeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.applyRequestedVolume()
        }
    }

    private func applyRequestedVolume() {
        guard let player else { return }
        do {
            try player.setVolume(Float(requestedVolume))
            let pct = String(format: "%.0f", requestedVolume * 100)
            logger.debug("🔊 Volume set to \(pct)%")
        } catch {
            logger.error("Failed to set volume: \(error)")
        }
    }
    
    // MARK: - Real-time Progress
    
    func getCurrentPlaybackTime() -> TimeInterval {
        guard activeSeek == nil else { return currentTime }
        if let decoder = player?.currentDecoder, ObjectIdentifier(decoder) == decoderQueue.currentID,
           let time = player?.currentTime, time.isFinite, time >= 0 { currentTime = time }
        return currentTime
    }
    
    func prepareForTrackSwitch() {
        player?.stop()
        isPlaying = false
        delegate?.playerCoreDidUpdatePlaybackState(false)
        decoderQueue.reset()
        activeSeek = nil
        currentTime = 0
        delegate?.playerCoreDidUpdateTime(currentTime: 0, duration: duration)
        logger.debug("🧹 Prepared for track switch (progress reset)")
    }
    
    // MARK: - Private Methods
    
    private func ensurePlayerInitialized() {
        guard player == nil else { return }
        
        player = AudioPlayer()
        player?.delegate = events
        applyRequestedVolume()
        logger.debug("Audio player initialized")
    }
}

// MARK: - Ordered Player Events

extension AudioPlayerCore {
    private func handle(_ event: AudioPlayerEvent) {
        switch event {
        case .stateChanged:
            // State notifications may be delayed; publish the current engine state.
            isPlaying = player?.isPlaying ?? false
            delegate?.playerCoreDidUpdatePlaybackState(isPlaying)
        case .nowPlaying(let reference, let time):
            guard let reference else {
                // A nil event does not consume a queued track or erase the last displayed track.
                return
            }
            let changed = decoderQueue.currentID != reference.id
            guard let track = decoderQueue.activate(reference.id) else { return }
            if changed {
                activeSeek = nil
            }
            currentTrack = track
            duration = track.duration
            currentTime = time
            delegate?.playerCoreNowPlayingChanged(to: track)
            delegate?.playerCoreDidUpdateTime(currentTime: time, duration: duration)
            notifyDecodingCompleteIfNeeded()
        case .decoded(let reference):
            decoderQueue.decoded(reference.id)
            notifyDecodingCompleteIfNeeded()
        case .rendered(let reference):
            decoderQueue.rendered(reference.id)
        case .canceled(let reference):
            _ = decoderQueue.remove(reference.id)
        case .aborted(let reference, let error):
            guard let failure = decoderQueue.remove(reference.id) else { return }
            if failure.isCurrent {
                activeSeek = nil
                decoderQueue.reset()
                player?.stop()
                isPlaying = false
                delegate?.playerCoreDidUpdatePlaybackState(false)
            }
            delegate?.playerCoreDidEncounterError(error)
            delegate?.playerCoreDecodingFailed(for: failure.track, isCurrent: failure.isCurrent)
        case .sought(let reference, let time):
            guard let seek = activeSeek, seek.decoderID == reference.id, decoderQueue.currentID == reference.id else { return }
            activeSeek = nil
            if let next = seek.nextTarget, submitSeek(to: next) { return }
            confirmSeek(time)
        case .end:
            // Ignore unscoped end events from a previous load or while a successor is pending.
            guard player?.currentDecoder == nil, player?.queueIsEmpty == true,
                  decoderQueue.takeEnd() else { return }
            activeSeek = nil
            pause()
            delegate?.playerCoreDidReachEnd()
        case .error(let error):
            delegate?.playerCoreDidEncounterError(error)
        }
    }

    private func notifyDecodingCompleteIfNeeded() {
        guard let track = decoderQueue.takeCompletedCurrentTrack() else { return }
        delegate?.playerCoreDecodingComplete(for: track)
    }
}

extension AudioPlayerCore: AudioPlayerCoreProtocol {}

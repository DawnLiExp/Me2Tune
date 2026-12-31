import Foundation
import OSLog
import SFBAudioEngine

nonisolated struct AudioDecoderLoader: Sendable {
    var openSource: @Sendable (URL, InputSource.Flags) throws -> InputSource = {
        try InputSource(for: $0, flags: $1)
    }

    static func canBuffer(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().path
        guard let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? UInt64 else { return false }
        return size <= 100 * 1024 * 1024
    }

    @MainActor
    func decoder(for track: AudioTrack,
                 bufferingEnabled: Bool = UserDefaults.standard.bool(forKey: "audioBufferingEnabled")) async throws -> AudioDecoder {
        // SFB reads the entire file synchronously. Hand the new decoder to the player only once.
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try makeDecoder(for: track, bufferingEnabled: bufferingEnabled))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func makeDecoder(for track: AudioTrack, bufferingEnabled: Bool) throws -> AudioDecoder {
        let url = track.resolveURL()
        func open(_ flags: InputSource.Flags) throws -> AudioDecoder {
            let source = try openSource(url, flags)
            // MPEG probing can match bytes inside Opus packets when the extension is .ogg or .oga.
            if track.format.codec == "Ogg Opus" {
                return try AudioDecoder(inputSource: source, decoderName: .oggOpus)
            }
            return try AudioDecoder(inputSource: source)
        }
        if bufferingEnabled, Self.canBuffer(url) {
            do {
                return try open(.loadFilesInMemory)
            } catch {
                Logger.audio.warning("Buffering failed, using direct playback: \(error)")
            }
        }
        return try open([])
    }
}

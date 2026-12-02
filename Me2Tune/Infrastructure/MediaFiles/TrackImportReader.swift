import Foundation
import OSLog
import SFBAudioEngine

nonisolated enum TrackImportReader {
    static func read(_ url: URL) -> AudioTrack {
        let bookmark = try? url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let filenameTitle = url.deletingPathExtension().lastPathComponent
        guard let file = try? AudioFile(readingPropertiesAndMetadataFrom: url) else {
            Logger.audio.warning("Failed to read metadata for: \(url.lastPathComponent)")
            return AudioTrack(id: UUID(), url: url, title: filenameTitle, artist: nil,
                              albumTitle: nil, duration: 0, format: .unknown, bookmark: bookmark)
        }

        let metadata = file.metadata
        let properties = file.properties
        let title = trimmed(metadata.title) ?? filenameTitle
        let artist = trimmed(metadata.artist)
        let duration = properties.duration ?? 0
        let format = AudioFormat(
            codec: properties.formatName,
            bitrate: estimateBitrate(url: url, duration: duration),
            sampleRate: properties.sampleRate,
            bitDepth: nil,
            channels: properties.channelCount.map(Int.init)
        )
        Logger.audio.debug("Loaded track: \(title) - \(artist ?? "Unknown")")
        return AudioTrack(id: UUID(), url: url, title: title, artist: artist,
                          albumTitle: metadata.albumTitle, duration: duration, format: format, bookmark: bookmark)
    }

    @concurrent
    static func readBatch(_ urls: [URL]) async -> [AudioTrack] {
        var tracks: [AudioTrack] = []
        tracks.reserveCapacity(urls.count)
        for url in urls {
            tracks.append(autoreleasepool { read(url) })
        }
        return tracks
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    private static func estimateBitrate(url: URL, duration: TimeInterval) -> Int? {
        guard duration > 0,
              let fileSize = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64 else {
            return nil
        }
        let bitrate = Int(Double(fileSize) * 8 / duration / 1000)
        return bitrate > 0 ? bitrate : nil
    }
}

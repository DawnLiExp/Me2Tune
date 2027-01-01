import Foundation
import OSLog
import SFBAudioEngine

// SFBAudioEngine selects the library's scalar values for each format, including multivalue tags.
nonisolated struct LibraryTrackMetadata: Sendable {
    let url: URL
    private let title: String?
    let artist: String?
    let albumTitle: String?

    init(file: AudioFile) throws {
        let metadata = file.metadata
        url = file.url
        let title = Self.trimmed(metadata.title)
        let artist = Self.trimmed(metadata.artist)
        let album = metadata.albumTitle
        // A partial ID3v2 tag can hide fields still present in older MP3 tags.
        if url.pathExtension.lowercased() == "mp3", title == nil || artist == nil || Self.trimmed(album) == nil {
            let fallback = try MTTagLibBridge.mp3FallbackFields(url)
            self.title = title ?? Self.trimmed(fallback["TITLE"])
            self.artist = artist ?? Self.trimmed(fallback["ARTIST"])
            albumTitle = Self.trimmed(album) ?? Self.trimmed(fallback["ALBUM"])
        } else {
            self.title = title
            self.artist = artist
            albumTitle = album
        }
    }

    func displayTitle(for reference: URL) -> String {
        title ?? reference.deletingPathExtension().lastPathComponent
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

nonisolated enum TrackImportReader {
    static func read(_ url: URL) -> AudioTrack {
        guard let file = try? AudioFile(readingPropertiesAndMetadataFrom: url),
              let metadata = try? LibraryTrackMetadata(file: file) else {
            Logger.audio.warning("Failed to read metadata for: \(url.lastPathComponent)")
            let filenameTitle = url.deletingPathExtension().lastPathComponent
            return AudioTrack(id: UUID(), url: url, title: filenameTitle, artist: nil,
                              albumTitle: nil, duration: 0, format: .unknown)
        }

        let properties = file.properties
        let title = metadata.displayTitle(for: url)
        let artist = metadata.artist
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
                          albumTitle: metadata.albumTitle, duration: duration, format: format)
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

    private static func estimateBitrate(url: URL, duration: TimeInterval) -> Int? {
        guard duration > 0,
              let fileSize = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64 else {
            return nil
        }
        let bitrate = Int(Double(fileSize) * 8 / duration / 1000)
        return bitrate > 0 ? bitrate : nil
    }
}

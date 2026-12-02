//
//  AudioTrack.swift
//  Me2Tune
//
//  音频曲目模型 + 格式信息 - DTO，用于视图层数据传递
//

import Foundation

// MARK: - Audio Format

struct AudioFormat: Sendable {
    let codec: String?
    let bitrate: Int?
    let sampleRate: Double?
    let bitDepth: Int?
    let channels: Int?
    
    var formattedString: String {
        var components: [String] = []
        
        if let codec {
            components.append(codec.uppercased())
        }
        
        if let bitrate, bitrate > 0 {
            components.append("\(bitrate) kbps")
        }
        
        if let bitDepth, bitDepth > 0 {
            components.append("\(bitDepth) bit")
        }
        
        if let sampleRate, sampleRate > 0 {
            let khz = sampleRate / 1000.0
            components.append(String(format: "%.1f kHz", khz))
        }
        
        if let channels, channels > 0 {
            let channelName = channels == 1 ? "Mono" : (channels == 2 ? "Stereo" : "\(channels)ch")
            components.append(channelName)
        }
        
        return components.isEmpty ? String(localized: "unknown_format") : components.joined(separator: " | ")
    }
    
    nonisolated static let unknown = AudioFormat(
        codec: nil,
        bitrate: nil,
        sampleRate: nil,
        bitDepth: nil,
        channels: nil
    )
}

// MARK: - Audio Track

struct AudioTrack: Identifiable, Equatable, Sendable {
    let id: UUID
    let url: URL
    let title: String
    let artist: String?
    let albumTitle: String?
    let duration: TimeInterval
    let format: AudioFormat
    let bookmark: Data?
    let metadataRevision: UUID
    
    nonisolated init(
        id: UUID,
        url: URL,
        title: String,
        artist: String?,
        albumTitle: String?,
        duration: TimeInterval,
        format: AudioFormat,
        bookmark: Data?,
        metadataRevision: UUID = UUID()
    ) {
        self.id = id
        self.url = url
        self.title = title
        self.artist = artist
        self.albumTitle = albumTitle
        self.duration = duration
        self.format = format
        self.bookmark = bookmark
        self.metadataRevision = metadataRevision
    }

    static func == (lhs: AudioTrack, rhs: AudioTrack) -> Bool {
        lhs.id == rhs.id
    }
}

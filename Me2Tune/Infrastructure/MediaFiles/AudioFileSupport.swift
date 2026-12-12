//
//  AudioFileSupport.swift
//  Me2Tune
//
//  Supported audio file format gate shared by import, drag-and-drop, and file-open flows.
//

import Foundation

nonisolated enum AudioFileSupport {
    // The bridge checks the actual file before allowing edits.
    private static let tagLibExtensions: Set<String> = ["mp3", "flac", "m4a"]
    static let supportedExtensions = tagLibExtensions.union([
        "aac", "wav", "aiff", "aif", "ape", "wv", "tta", "mpc", "ogg",
    ])

    static func usesTagLib(_ url: URL) -> Bool {
        tagLibExtensions.contains(url.pathExtension.lowercased())
    }

    static func isSupportedAudioFile(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }
}

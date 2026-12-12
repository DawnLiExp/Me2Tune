//
//  AudioFileSupport.swift
//  Me2Tune
//
//  Supported audio file format gate shared by import, drag-and-drop, and file-open flows.
//

import Foundation
import UniformTypeIdentifiers

nonisolated enum AudioFileSupport {
    // The bridge checks the actual file before allowing edits.
    private static let tagLibExtensions: Set<String> = ["mp3", "flac", "m4a", "ogg", "oga", "opus", "ape"]
    static let supportedExtensions = tagLibExtensions.union([
        "aac", "wav", "aiff", "aif", "wv", "tta", "mpc",
    ])

    // Other apps can register an alternative file type that doesn't conform to public.audio.
    static let openPanelTypes: [UTType] = [.audio, .folder] + supportedExtensions.sorted()
        .compactMap { UTType(filenameExtension: $0) }
        .filter { !$0.conforms(to: .audio) }

    static func usesTagLib(_ url: URL) -> Bool {
        tagLibExtensions.contains(url.pathExtension.lowercased())
    }

    static func isSupportedAudioFile(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }
}

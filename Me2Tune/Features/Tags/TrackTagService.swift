import Foundation
import SFBAudioEngine

nonisolated enum TagField: String, CaseIterable, Codable, Sendable {
    case title = "TITLE", artist = "ARTIST", album = "ALBUM", albumArtist = "ALBUMARTIST"
    case composer = "COMPOSER", genre = "GENRE", date = "DATE"
    case trackNumber = "TRACKNUMBER", trackTotal = "TRACKTOTAL", discNumber = "DISCNUMBER", discTotal = "DISCTOTAL"
    case comment = "COMMENT", lyrics = "LYRICS"

    var localizationKey: String { "tag_" + rawValue.lowercased() }
    var label: String { String(localized: String.LocalizationValue(localizationKey)) }
    var isNumber: Bool { [.trackNumber, .trackTotal, .discNumber, .discTotal].contains(self) }
}

nonisolated struct TagFingerprint: Codable, Equatable, Sendable {
    let size: UInt64
    let modified: Date
    let inode: UInt64

    init(url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? UInt64,
              let modified = attributes[.modificationDate] as? Date,
              let inode = attributes[.systemFileNumber] as? UInt64 else { throw TagEditError.unreadable }
        self.size = size; self.modified = modified; self.inode = inode
    }
}

nonisolated struct TagPicture: Equatable, Sendable {
    let data: Data
    let type: Int
}

nonisolated struct TagSnapshot: Sendable {
    let referenceURL: URL
    let url: URL
    let fingerprint: TagFingerprint
    let readOnlyReason: String?
    var writableFormat: Bool { readOnlyReason == nil }
    let fields: [String: [String]]
    let readOnlyFields: Set<String>
    let hasSynchronizedLyrics: Bool
    let pictures: [TagPicture]
    let primaryPicture: Int?

    func values(_ field: TagField) -> [String] { fields[field.rawValue] ?? [] }
    func isReadOnly(_ field: TagField) -> Bool { !writableFormat || values(field).count > 1 || readOnlyFields.contains(field.rawValue) }
    func text(_ field: TagField) -> String { values(field).joined(separator: "\n") }
    var artwork: Data? { primaryPicture.flatMap { pictures.indices.contains($0) ? pictures[$0].data : nil } }
}

nonisolated struct TagPatch: Sendable {
    var fields: [String: String] = [:]
    var artworkChanged = false
    var artwork: Data?
    var isEmpty: Bool { fields.isEmpty && !artworkChanged }

    func validate(baseline: TagSnapshot) throws {
        if artworkChanged, let artwork, !TagArtworkImporter.canEmbed(artwork) {
            throw TagEditError.invalidArtwork
        }
        for field in TagField.allCases where field.isNumber {
            guard let value = fields[field.rawValue], !value.isEmpty else { continue }
            guard value.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(value),
                  (1...65535).contains(number) else { throw TagEditError.validation }
        }
        for (number, total) in [(TagField.trackNumber, TagField.trackTotal), (.discNumber, .discTotal)] {
            guard fields[number.rawValue] != nil || fields[total.rawValue] != nil else { continue }
            let n = Int(fields[number.rawValue] ?? baseline.text(number))
            let t = Int(fields[total.rawValue] ?? baseline.text(total))
            if let n, let t, n > t { throw TagEditError.validation }
        }
    }
}

nonisolated struct TagSaveReceipt: Codable, Sendable, Identifiable {
    let id: UUID
    let trackID: UUID
    let url: URL
    let temporaryURL: URL
    let backupURL: URL
}

nonisolated enum TagEditError: LocalizedError {
    case unreadable, conflict, readOnly, unsupported, pendingRecovery, validation, emptyPatch, playbackBusy
    case invalidArtwork, unsupportedArtwork, pathMismatch
    var errorDescription: String? {
        let key: String = switch self {
        case .unreadable: "tag_error_read"
        case .conflict: "tag_error_conflict"
        case .pathMismatch: "tag_error_path_mismatch"
        case .readOnly: "tag_error_permission"
        case .unsupported: "tag_error_format"
        case .pendingRecovery: "tag_error_recovery"
        case .validation: "tag_error_validation"
        case .invalidArtwork: "tag_cover_invalid"
        case .unsupportedArtwork: "tag_cover_unsupported"
        case .emptyPatch: "tag_error_no_changes"
        case .playbackBusy: "tag_error_playback_busy"
        }
        return String(localized: String.LocalizationValue(key))
    }
}

nonisolated enum TagSaveStage: Sendable { case copy, write, verify, replace }

actor TrackTagService {
    static let shared = TrackTagService()
    private let recoveryURL: URL
    private let beforeStage: @Sendable (TagSaveStage) throws -> Void
    // A synchronous actor operation owns every TagLib object; none cross suspension points.
    init(recoveryURL: URL? = nil, beforeStage: @escaping @Sendable (TagSaveStage) throws -> Void = { _ in }) {
        self.beforeStage = beforeStage
        self.recoveryURL = recoveryURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Me2Tune/TagEditing/pending.json")
    }

    func read(url referenceURL: URL) throws -> TagSnapshot {
        let url = referenceURL.resolvingSymlinksInPath()
        let before = try TagFingerprint(url: url)
        let fields: [String: [String]]
        let readOnlyReason: String?
        var readOnlyFields: Set<String> = []
        var pictures: [TagPicture] = []
        var primary: Int?
        let raw = AudioFileSupport.usesTagLib(url) ? try MTTagLibBridge.read(url) : nil
        if let raw, raw["useAudioEngine"] == nil {
            readOnlyFields = Set(raw["readonly"] as? [String] ?? [])
            readOnlyReason = raw["readOnlyReason"] as? String
            fields = raw["fields"] as? [String: [String]] ?? [:]
            pictures = (raw["pictures"] as? [[String: Any]] ?? []).compactMap {
                guard let data = $0["data"] as? Data, let type = $0["type"] as? Int else { return nil }
                return TagPicture(data: data, type: type)
            }
            if let index = raw["primary"] as? Int, pictures.indices.contains(index) { primary = index }
        } else {
            readOnlyReason = "tag_read_only_format"
            let metadata = try SFBAudioEngine.AudioFile(readingPropertiesAndMetadataFrom: url).metadata
            let values: [TagField: String?] = [
                .title: metadata.title, .artist: metadata.artist, .album: metadata.albumTitle,
                .albumArtist: metadata.albumArtist, .composer: metadata.composer, .genre: metadata.genre,
                .date: metadata.releaseDate, .comment: metadata.comment, .lyrics: metadata.lyrics,
                .trackNumber: metadata.trackNumber.map(String.init), .trackTotal: metadata.trackTotal.map(String.init),
                .discNumber: metadata.discNumber.map(String.init), .discTotal: metadata.discTotal.map(String.init),
            ]
            fields = Dictionary(uniqueKeysWithValues: values.compactMap { field, value in
                value.map { (field.rawValue, [$0]) }
            })
            let attached = Array(metadata.attachedPictures)
            pictures = attached.map { TagPicture(data: $0.imageData, type: Int($0.type.rawValue)) }
            primary = attached.firstIndex { $0.type == .frontCover } ?? attached.indices.first
        }
        guard before == (try TagFingerprint(url: url)) else { throw TagEditError.conflict }
        return TagSnapshot(referenceURL: referenceURL, url: url, fingerprint: before, readOnlyReason: readOnlyReason, fields: fields,
                           readOnlyFields: readOnlyFields, hasSynchronizedLyrics: raw?["synchronizedLyrics"] as? Bool == true,
                           pictures: pictures, primaryPicture: primary)
    }

    // A failed synchronization read must keep the receipt, never import filename-only fallback values.
    func readLibraryMetadata(url: URL) throws -> LibraryTrackMetadata {
        let url = url.resolvingSymlinksInPath()
        let before = try TagFingerprint(url: url)
        let file = try SFBAudioEngine.AudioFile(readingPropertiesAndMetadataFrom: url)
        let metadata = try LibraryTrackMetadata(file: file)
        guard before == (try TagFingerprint(url: url)) else { throw TagEditError.conflict }
        return metadata
    }

    private func verifySource(_ baseline: TagSnapshot) throws {
        // The original target can be intact even after the library link has changed.
        guard baseline.referenceURL.resolvingSymlinksInPath() == baseline.url,
              try TagFingerprint(url: baseline.url) == baseline.fingerprint else { throw TagEditError.conflict }
    }

    func preflight(baseline: TagSnapshot) throws {
        guard baseline.writableFormat else { throw TagEditError.unsupported }
        guard !FileManager.default.fileExists(atPath: recoveryURL.path) else { throw TagEditError.pendingRecovery }
        try verifySource(baseline)
        let values = try baseline.url.resourceValues(forKeys: [.isWritableKey, .isUserImmutableKey, .isSystemImmutableKey])
        guard values.isWritable == true, values.isUserImmutable != true, values.isSystemImmutable != true,
              FileManager.default.isWritableFile(atPath: baseline.url.deletingLastPathComponent().path) else { throw TagEditError.readOnly }
    }

    func save(trackID: UUID, baseline: TagSnapshot, patch: TagPatch) throws -> TagSaveReceipt {
        guard !patch.isEmpty else { throw TagEditError.emptyPatch }
        try preflight(baseline: baseline)
        for (key, _) in patch.fields {
            guard let field = TagField(rawValue: key), !baseline.isReadOnly(field) else { throw TagEditError.validation }
        }
        try patch.validate(baseline: baseline)
        try Task.checkCancellation()
        let manager = FileManager.default
        let id = UUID()
        let directory = baseline.url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".me2tune-\(id).\(baseline.url.pathExtension)")
        let backup = directory.appendingPathComponent(".me2tune-\(id).backup")
        let receipt = TagSaveReceipt(id: id, trackID: trackID, url: baseline.url, temporaryURL: temporary, backupURL: backup)
        var recorded = false
        var preserveRecovery = false
        defer {
            if !preserveRecovery {
                do {
                    if manager.fileExists(atPath: temporary.path) { try manager.removeItem(at: temporary) }
                    if recorded { try manager.removeItem(at: recoveryURL) }
                } catch {
                    // Keep the record if cleanup fails, so a later save cannot hide these materials.
                }
            }
        }
        try beforeStage(.copy)
        try manager.createDirectory(at: recoveryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Exclusive creation prevents another service/process from replacing an unresolved receipt.
        // Record before copying: interruption during a large copy/write also leaves a discoverable path.
        try JSONEncoder().encode(receipt).write(to: recoveryURL, options: .withoutOverwriting)
        recorded = true
        try manager.copyItem(at: baseline.url, to: temporary)
        try beforeStage(.write)
        try MTTagLibBridge.write(temporary, fields: patch.fields, artworkChanged: patch.artworkChanged, artwork: patch.artwork)
        try beforeStage(.verify)
        _ = try read(url: temporary)
        try Task.checkCancellation()
        try verifySource(baseline)
        // From this point replacement may have occurred even if the OS reports an error.
        preserveRecovery = true
        try beforeStage(.replace)
        _ = try manager.replaceItemAt(baseline.url, withItemAt: temporary, backupItemName: backup.lastPathComponent,
                                     options: [.withoutDeletingBackupItem])
        return receipt
    }

    func pendingRecovery() throws -> TagSaveReceipt? {
        guard FileManager.default.fileExists(atPath: recoveryURL.path) else { return nil }
        return try JSONDecoder().decode(TagSaveReceipt.self, from: Data(contentsOf: recoveryURL))
    }

    func finishSave(receipt: TagSaveReceipt, keepingFiles: Bool = false) throws {
        guard let pending = try pendingRecovery(), pending.id == receipt.id else { throw TagEditError.pendingRecovery }
        if keepingFiles {
            let archive = recoveryURL.deletingLastPathComponent().appending(path: "\(receipt.id).json")
            try FileManager.default.moveItem(at: recoveryURL, to: archive)
            return
        }
        for url in [receipt.backupURL, receipt.temporaryURL] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        try FileManager.default.removeItem(at: recoveryURL)
    }
}

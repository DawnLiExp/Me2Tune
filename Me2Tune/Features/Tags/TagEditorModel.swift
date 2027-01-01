import AppKit
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class TagEditorModel: Identifiable {
    enum ReadState {
        case idle, reading, loaded, failed
    }

    let id = UUID()
    let track: AudioTrack
    let player: PlayerViewModel
    private(set) var snapshot: TagSnapshot?
    var draft: [TagField: String] = [:]
    private(set) var artwork: Data?
    private(set) var artworkError: String?
    private(set) var isImportingArtwork = false
    private(set) var readState: ReadState = .idle
    private(set) var isSaving = false
    private(set) var receipt: TagSaveReceipt?
    private(set) var hasPathMismatch = false
    private(set) var fileWasSaved = false
    var message: String?
    var showUnsavedPrompt = false
    @ObservationIgnored var onDismiss: () -> Void = {}
    @ObservationIgnored weak var editingWindow: NSWindow?
    @ObservationIgnored private var terminationReply: ((Bool) -> Void)?
    @ObservationIgnored private let synchronizer: TagMetadataSynchronizer
    @ObservationIgnored private let service: TrackTagService

    init(track: AudioTrack, player: PlayerViewModel, synchronizer: TagMetadataSynchronizer, recovery: TagSaveReceipt? = nil,
         service: TrackTagService = .shared) {
        self.track = track
        self.player = player
        self.synchronizer = synchronizer
        self.receipt = recovery
        self.service = service
    }

    var isReading: Bool { readState == .reading }
    var isBusy: Bool { isReading || isSaving || isImportingArtwork }
    var canEditArtwork: Bool { snapshot?.writableFormat == true && receipt == nil && !isBusy }
    var saveStopsPlayback: Bool { player.tagSaveStopsPlayback(for: snapshot?.url ?? track.url) }
    var patch: TagPatch {
        guard let snapshot else { return TagPatch() }
        var fields: [String: String] = [:]
        for field in TagField.allCases where !snapshot.isReadOnly(field) {
            let value = draft[field] ?? ""
            if value != snapshot.text(field) {
                fields[field.rawValue] = field.isNumber ? Int(value).map(String.init) ?? value : value
            }
        }
        return TagPatch(fields: fields, artworkChanged: artwork != snapshot.artwork, artwork: artwork)
    }
    var isDirty: Bool { !patch.isEmpty && !fileWasSaved }
    var canSave: Bool {
        snapshot?.writableFormat == true && !player.isRestoring && !isBusy && receipt == nil && !patch.isEmpty && validationErrors.isEmpty
    }
    var validationErrors: [TagField: String] {
        guard let snapshot else { return [:] }
        var result: [TagField: String] = [:]
        for field in TagField.allCases where field.isNumber && patch.fields[field.rawValue] != nil {
            let value = draft[field] ?? ""
            if !value.isEmpty && (!value.allSatisfy { $0.isASCII && $0.isNumber } || !(1...65535).contains(Int(value) ?? 0)) {
                result[field] = String(localized: "tag_number_error")
            }
        }
        for (number, total) in [(TagField.trackNumber, TagField.trackTotal), (.discNumber, .discTotal)] {
            guard patch.fields[number.rawValue] != nil || patch.fields[total.rawValue] != nil else { continue }
            if let n = Int(draft[number] ?? snapshot.text(number)), let t = Int(draft[total] ?? snapshot.text(total)), n > t {
                result[number] = String(localized: "tag_total_error")
            }
        }
        return result
    }
    var localLyricsURL: URL? {
        // LyricsService searches beside the library reference, including symbolic links.
        let url = track.url.deletingPathExtension().appendingPathExtension("lrc")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func load() async {
        guard !isBusy, receipt == nil else { return }
        readState = .reading
        do {
            let read = try await service.read(url: track.url)
            snapshot = read
            draft = Dictionary(uniqueKeysWithValues: TagField.allCases.map { ($0, read.text($0)) })
            artwork = read.artwork
            artworkError = nil
            message = nil
            readState = .loaded
        } catch {
            snapshot = nil
            message = error.localizedDescription
            readState = .failed
        }
    }

    func save() {
        guard !isBusy else { return }
        finishEditing()
        guard canSave, let baseline = snapshot else { return }
        let changes = patch
        isSaving = true; message = nil
        Task {
            var playbackLocked = false
            defer {
                if playbackLocked { player.endTagSave() }
                isSaving = false
                if let reply = terminationReply {
                    terminationReply = nil
                    reply(false) // An unsuccessful save cancels a pending quit.
                }
            }
            do {
                try changes.validate(baseline: baseline)
                try await service.preflight(baseline: baseline)
                guard player.beginTagSave(for: baseline.url) else { throw TagEditError.playbackBusy }
                playbackLocked = true
                let saved = try await service.save(trackID: track.id, baseline: baseline, patch: changes)
                receipt = saved
                fileWasSaved = true
                try await synchronize(saved)
                complete()
            } catch {
                if receipt == nil { receipt = try? await service.pendingRecovery() }
                let prefix = fileWasSaved ? String(localized: "tag_saved_sync_failed")
                    : (receipt != nil ? String(localized: "tag_recovery_needed") : String(localized: "tag_not_saved"))
                message = prefix + "\n" + error.localizedDescription
            }
        }
    }

    /// Recovery never rewrites the audio file.
    func resolveRecovery(skipSync: Bool = false) {
        guard let receipt, !isBusy, !player.isRestoring, !skipSync || hasPathMismatch else { return }
        isSaving = true; message = nil
        Task {
            defer {
                isSaving = false
                if let reply = terminationReply { terminationReply = nil; reply(false) }
            }
            do {
                if skipSync {
                    try await service.finishSave(receipt: receipt, keepingFiles: true)
                    self.receipt = nil
                } else {
                    try await synchronize(receipt)
                }
                complete()
            } catch {
                message = String(localized: "tag_recovery_needed") + "\n" + error.localizedDescription
            }
        }
    }

    private func synchronize(_ receipt: TagSaveReceipt) async throws {
        let current = try await service.readLibraryMetadata(url: receipt.url)
        do {
            try await synchronizer.synchronize(id: receipt.trackID, snapshot: current)
        } catch TagEditError.pathMismatch {
            hasPathMismatch = true
            throw TagEditError.pathMismatch
        }
        try await service.finishSave(receipt: receipt)
        self.receipt = nil
    }

    private func complete() {
        let reply = terminationReply
        terminationReply = nil
        onDismiss()
        reply?(true)
    }

    func requestClose() {
        guard !isSaving else { return }
        finishEditing()
        if isDirty { showUnsavedPrompt = true }
        else { onDismiss() }
    }

    func requestTermination(reply: @escaping (Bool) -> Void) {
        let previousReply = terminationReply
        terminationReply = reply
        previousReply?(false)
        if isSaving { return }
        finishEditing()
        if isDirty { showUnsavedPrompt = true }
        else { terminationReply = nil; reply(true) }
    }

    func discardAndClose() {
        showUnsavedPrompt = false
        let reply = terminationReply
        terminationReply = nil
        onDismiss()
        reply?(true)
    }

    func cancelClose() {
        showUnsavedPrompt = false
        let reply = terminationReply
        terminationReply = nil
        reply?(false)
    }

    func saveAndClose() {
        showUnsavedPrompt = false
        guard canSave else { cancelClose(); return }
        save()
    }

    private func finishEditing() {
        // SwiftUI does not publish an IME's marked text until the field ends editing.
        // Resolve it before checking the draft, including close/quit requests from AppKit.
        guard let window = editingWindow, window.attachedSheet == nil,
              let textView = window.firstResponder as? NSTextView, textView.hasMarkedText() else { return }
        let responder = textView.isFieldEditor ? (textView.delegate as? NSResponder ?? textView) : textView
        if window.makeFirstResponder(nil) {
            window.makeFirstResponder(responder)
        }
    }

    func chooseArtwork() {
        guard canEditArtwork else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = TagArtworkImporter.supportedTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.importArtwork(from: [url])
        }
    }

    @discardableResult
    func importArtwork(from urls: [URL]) -> Bool {
        guard canEditArtwork else { return false }
        guard urls.count == 1, let url = urls.first, url.isFileURL else {
            artworkError = String(localized: "tag_cover_drop_one")
            return false
        }
        artworkError = nil
        isImportingArtwork = true
        Task { [weak self] in
            defer { self?.isImportingArtwork = false }
            do {
                let data = try await TagArtworkImporter.load(from: url)
                self?.artwork = data
            } catch {
                self?.artworkError = error.localizedDescription
            }
        }
        return true
    }

    func removeArtwork() {
        guard canEditArtwork else { return }
        artwork = nil
        artworkError = nil
    }

    func importLyrics() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "lrc") ?? .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    guard ["txt", "lrc"].contains(url.pathExtension.lowercased()) else { throw TagEditError.validation }
                    self?.draft[.lyrics] = try String(contentsOf: url, encoding: .utf8)
                } catch { self?.message = String(localized: "tag_import_failed") }
            }
        }
    }
}

import AppKit
import Foundation
import SwiftData
import Testing
@testable import Me2Tune

@MainActor
@Suite("Tag editor synchronization and close protection")
struct TagEditorModelTests {
    @Test("Tag field labels resolve actual keys and both shipped languages contain editor translations")
    func localizedLabels() throws {
        for field in TagField.allCases {
            #expect(field.label == Bundle.main.localizedString(forKey: field.localizationKey, value: nil, table: nil))
            #expect(!field.label.hasPrefix("tag_"))
        }
        for language in ["en", "zh-Hans"] {
            let path = try #require(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            for key in TagField.allCases.map(\.localizationKey) + ["tag_editor_title", "tag_save", "tag_stop_hint",
                "tag_saved_sync_failed", "tag_recovery_needed", "tag_retry_sync", "tag_read_current", "tag_error_write",
                "tag_error_path_mismatch", "tag_keep_recovery_files", "quit_app"] {
                #expect(bundle.localizedString(forKey: key, value: nil, table: nil) != key)
            }
            #expect(bundle.localizedString(forKey: "tag_title", value: nil, table: nil) == (language == "en" ? "Title" : "标题"))
        }
    }

    private func setup(fixture: String = "aac.m4a", useAlias: Bool = false, loadImmediately: Bool = true,
                       core: (any AudioPlayerCoreProtocol)? = nil,
                       artworkProvider: any PlaybackArtworkProviding = TestPlaybackArtwork(), lyricsCache: LyricsCacheService? = nil,
                       stage: (@Sendable (TagSaveStage) throws -> Void)? = nil) async throws
        -> (TagEditorModel, FailingTagDataService, SDTrack, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("EditorTest-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(fixture)
        try FileManager.default.copyItem(at: TrackTagServiceTests.fixtures.appendingPathComponent(fixture), to: url)
        let data = FailingTagDataService(base: try createTestDataService())
        let reference = useAlias ? dir.appendingPathComponent("alias").appendingPathExtension(url.pathExtension) : url
        if useAlias { try FileManager.default.createSymbolicLink(at: reference, withDestinationURL: url) }
        let dto = TrackImportReader.read(reference)
        let record = SDTrack(from: dto)
        record.isInPlaylist = true; record.playlistOrder = 7
        data.insert(record); try data.save()
        let manager = CollectionManager(dataService: data)
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: manager, dataService: data, playerCore: core)
        let player = PlayerViewModel(coordinator: coordinator)
        try await requireEventually { player.restorationPhase == .completed }
        let service = TrackTagService(recoveryURL: dir.appendingPathComponent("recovery.json"), beforeStage: stage ?? { _ in })
        let lyrics = lyricsCache ?? LyricsCacheService(cacheDirectory: dir.appending(path: "lyrics"))
        let synchronizer = TagMetadataSynchronizer(store: LibraryStore(dataService: data), collectionManager: manager,
                                                 playback: coordinator, artworkProvider: artworkProvider, lyricsCache: lyrics)
        let model = TagEditorModel(track: record.toAudioTrack(), player: player, synchronizer: synchronizer, service: service)
        if loadImmediately { await model.load() }
        return (model, data, record, dir)
    }

    @Test("文件改名后标签编辑保持原路径，读不到文件时禁止保存")
    func renamedTrack() async throws {
        let (model, _, record, dir) = try await setup(loadImmediately: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = model.track.url
        try FileManager.default.moveItem(at: url, to: dir.appending(path: "renamed.m4a"))
        await model.load()
        #expect(model.readState == .failed)
        #expect(!model.canSave)
        #expect(record.urlString == url.absoluteString)
    }

    @Test("Opening the editor starts idle; only an actual read error fails, and retry recovers")
    func initialReadAndRetry() async throws {
        let (model, _, _, dir) = try await setup(loadImmediately: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(model.readState == .idle)
        #expect(model.snapshot == nil)
        #expect(model.message == nil)
        #expect(!model.canSave)

        let url = model.track.url
        let original = try Data(contentsOf: url)
        try Data("Unreadable tag fixture".utf8).write(to: url)
        await model.load()
        #expect(model.readState == .failed)
        #expect(model.snapshot == nil)
        #expect(model.message != nil)
        #expect(!model.isBusy)

        try original.write(to: url)
        await model.load()
        #expect(model.readState == .loaded)
        #expect(model.snapshot != nil)
        #expect(model.message == nil)
        #expect(!model.isBusy)
        #expect(!model.isDirty)
    }

    @Test("Cover imports update only the draft and rejected drops keep earlier edits")
    func importArtwork() async throws {
        let (model, _, _, dir) = try await setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = try Data(contentsOf: model.track.url)
        let jpeg = TrackTagServiceTests.fixtures.appendingPathComponent("cover.jpg")
        let replacement = try Data(contentsOf: jpeg)
        model.draft[.title] = "Draft title"
        model.removeArtwork()
        #expect(model.importArtwork(from: [jpeg]))
        #expect(!model.canSave)
        #expect(await waitUntil { !model.isImportingArtwork })
        #expect(model.artwork == replacement)
        #expect(model.canSave)

        #expect(!model.importArtwork(from: [jpeg, jpeg]))
        #expect(model.artworkError != nil)
        let broken = dir.appendingPathComponent("broken.png")
        try Data("not an image".utf8).write(to: broken)
        #expect(model.importArtwork(from: [broken]))
        #expect(await waitUntil { !model.isImportingArtwork })
        #expect(model.artworkError != nil)
        #expect(model.artwork == replacement)
        #expect(model.draft[.title] == "Draft title")
        model.requestClose()
        #expect(model.showUnsavedPrompt)
        model.discardAndClose()
        #expect(try Data(contentsOf: model.track.url) == original)
    }

    @Test("A comment-only edit keeps the imported artist for multivalue tags", arguments: TrackTagServiceTests.names)
    func commentPreservesArtist(_ fixture: String) async throws {
        let (model, data, record, dir) = try await setup(fixture: fixture)
        defer { try? FileManager.default.removeItem(at: dir) }
        let artist = try #require(model.track.artist)
        let snapshot = try #require(model.snapshot)
        #expect(snapshot.values(.artist).count == 2)
        #expect(snapshot.isReadOnly(.artist))
        model.draft[.comment] = "Edited comment"
        model.save()
        try #require(await waitUntil { !model.isSaving })
        try #require(model.fileWasSaved && model.receipt == nil)
        let saved = data.makeLibraryWriter()
        #expect(try saved.trackForUpdate(id: record.stableId)?.artist == artist)
        #expect(model.player.playlistManager.tracks.first?.artist == artist)
        #expect(TrackImportReader.read(model.track.url).artist == artist)
    }

    @Test("A failed library save still invalidates the edited file and its library link")
    func cacheInvalidationAfterWriteFailure() async throws {
        let cache = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let artwork = ArtworkCacheService(cacheDirectory: cache.appending(path: "art"))
        let lyrics = LyricsCacheService(cacheDirectory: cache.appending(path: "lyrics"))
        let (model, data, _, dir) = try await setup(fixture: "vorbis.flac", useAlias: true, artworkProvider: artwork, lyricsCache: lyrics)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = try #require(model.snapshot?.url)
        let link = model.track.url
        let targetRevision = await lyrics.revision(for: target)
        let linkRevision = await lyrics.revision(for: link)
        _ = await artwork.artwork(for: target)
        _ = await artwork.artwork(for: link)
        try #require(await artwork.getCacheStats().count == 2)

        data.failSaves = true
        model.removeArtwork()
        model.save()
        try await requireEventually { !model.isSaving }
        try #require(model.fileWasSaved && model.receipt != nil)
        #expect(await artwork.getCacheStats().count == 0)
        #expect(await lyrics.revision(for: target) != targetRevision)
        #expect(await lyrics.revision(for: link) != linkRevision)
    }

    @Test("File commit survives database failure; retry only synchronizes and keeps stable identity")
    func databaseFailureRetry() async throws {
        let core = TagEditorPlaybackCore()
        let (model, data, record, dir) = try await setup(core: core)
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = record.stableId
        let oldRevision = model.player.playlistManager.tracks.first?.metadataRevision
        let unrelated = SDAlbum.makeSample(name: "Original album")
        data.insert(unrelated)
        let entry = SDAlbumTrackEntry(trackOrder: 3, album: unrelated, track: record)
        data.insert(entry); try data.save()
        model.player.playbackStateManager.switchToAlbum(unrelated.toAlbum(), selecting: 0)
        unrelated.name = "Unrelated pending change"
        let originalTitle = record.title
        model.draft[.title] = "已保存的新标题"
        data.failSaves = true
        model.save()
        #expect(await waitUntil { !model.isSaving })
        #expect(model.fileWasSaved)
        #expect(model.receipt != nil)
        #expect(record.title == originalTitle)
        #expect(unrelated.name == "Unrelated pending change")
        #expect(!model.player.isSavingTags)
        let savedFile = try Data(contentsOf: model.track.url)
        data.failSaves = false
        // A failed reread must leave the receipt and the existing library fields intact.
        try Data("Unreadable tag fixture".utf8).write(to: model.track.url)
        model.resolveRecovery()
        try #require(await waitUntil { !model.isSaving })
        #expect(model.receipt != nil)
        #expect(!model.hasPathMismatch)
        #expect(try data.makeLibraryWriter().trackForUpdate(id: id)?.title == originalTitle)
        try savedFile.write(to: model.track.url)
        model.player.play()
        #expect(await waitUntil { model.player.isPlaying })
        let stops = core.stopCount
        var dismissed = false
        model.onDismiss = { dismissed = true }
        model.resolveRecovery()
        #expect(await waitUntil { !model.isSaving })
        #expect(dismissed)
        #expect(model.receipt == nil)
        #expect(model.player.isPlaying)
        #expect(core.stopCount == stops)
        #expect(try Data(contentsOf: model.track.url) == savedFile)
        #expect(record.stableId == id)
        #expect(record.playlistOrder == 7)
        #expect(record.albumEntries.first?.trackOrder == 3)
        #expect(model.player.currentTrack?.title == "已保存的新标题")
        #expect(model.player.currentTrack?.metadataRevision == model.player.playlistManager.tracks.first?.metadataRevision)
        let saved = data.makeLibraryWriter()
        #expect(try saved.trackForUpdate(id: id)?.title == "已保存的新标题")
        #expect(saved.findAlbum(byStableId: unrelated.stableId)?.name == "Original album")
        #expect(unrelated.name == "Unrelated pending change")
        #expect(model.player.playlistManager.tracks.first?.metadataRevision != oldRevision)
        #expect(model.player.playlistManager.tracks.first?.id == id)
    }

    @Test("Recovery checks the stored path even after the saved file is moved back", arguments: [false, true])
    func mismatchedRecovery(movedBack: Bool) async throws {
        let (model, data, record, dir) = try await setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = record.title
        data.failSaves = true
        model.draft[.title] = "Saved to B"
        model.save()
        try await requireEventually { !model.isSaving }
        let receipt = try #require(model.receipt)
        let service = TrackTagService(recoveryURL: dir.appending(path: "recovery.json"))
        let backup = try Data(contentsOf: receipt.backupURL)
        // An old bookmark could follow the file to B while the library still pointed to A.
        let other = dir.appending(path: "A.m4a")
        if movedBack {
            try FileManager.default.moveItem(at: receipt.url, to: other)
        } else {
            try backup.write(to: other)
        }
        let originalData = try Data(contentsOf: other)
        data.failSaves = false
        record.urlString = other.absoluteString
        try data.save()
        model.resolveRecovery()
        try await requireEventually { !model.isSaving }
        #expect(model.hasPathMismatch)
        #expect(model.receipt?.id == receipt.id)
        #expect(try await service.pendingRecovery()?.id == receipt.id)
        #expect(try Data(contentsOf: receipt.backupURL) == backup)
        #expect(try Data(contentsOf: other) == originalData)
        #expect(try data.makeLibraryWriter().trackForUpdate(id: record.stableId)?.title == original)
        #expect(model.player.playlistManager.tracks.first?.title == original)
        model.resolveRecovery(skipSync: true)
        try await requireEventually { !model.isSaving }
        #expect(try await service.pendingRecovery() == nil)
        let archived = try Data(contentsOf: dir.appending(path: "\(receipt.id).json"))
        #expect(try JSONDecoder().decode(TagSaveReceipt.self, from: archived).id == receipt.id)
        #expect(try Data(contentsOf: receipt.backupURL) == backup)
        #expect(try await service.read(url: movedBack ? other : receipt.url).text(.title) == "Saved to B")
        try await service.preflight(baseline: service.read(url: other))
    }

    @Test("After restoring the library link a database error must not allow skipping synchronization")
    func restoredLinkRetry() async throws {
        let (model, data, record, dir) = try await setup(useAlias: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        data.failSaves = true
        model.draft[.title] = "Restored"
        model.save()
        try await requireEventually { !model.isSaving }
        let receipt = try #require(model.receipt)
        let link = model.track.url
        try FileManager.default.removeItem(at: link)
        model.resolveRecovery()
        try await requireEventually { !model.isSaving }
        try #require(model.hasPathMismatch)

        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: receipt.url)
        model.resolveRecovery()
        try await requireEventually { !model.isSaving }
        #expect(!model.hasPathMismatch)
        model.resolveRecovery(skipSync: true)
        try await requireEventually { !model.isSaving }
        try #require(model.receipt?.id == receipt.id)
        #expect(FileManager.default.fileExists(atPath: receipt.backupURL.path))

        data.failSaves = false
        model.resolveRecovery()
        try await requireEventually { !model.isSaving }
        #expect(model.receipt == nil)
        #expect(!FileManager.default.fileExists(atPath: receipt.backupURL.path))
        #expect(try data.makeLibraryWriter().trackForUpdate(id: record.stableId)?.title == "Restored")
    }

    @Test("Save failure keeps draft, releases playback gate, and cancels deferred quit")
    func failureAndQuit() async throws {
        let (model, _, _, dir) = try await setup(stage: { if $0 == .write { throw CocoaError(.fileWriteUnknown) } })
        defer { try? FileManager.default.removeItem(at: dir) }
        model.draft[.title] = "draft"
        model.save()
        var reply: Bool?
        model.requestTermination { reply = $0 }
        #expect(reply == nil)
        #expect(await waitUntil { !model.isSaving })
        #expect(reply == false)
        #expect(model.isDirty)
        #expect(model.draft[.title] == "draft")
        #expect(!model.player.isSavingTags)
        #expect(!model.fileWasSaved)
    }

    @Test("Successful save completes deferred quit only after synchronization and cleanup")
    func successfulDeferredQuit() async throws {
        let (model, _, _, dir) = try await setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.draft[.title] = "saved"
        model.save()
        var reply: Bool?
        model.requestTermination { reply = $0 }
        #expect(reply == nil)
        #expect(await waitUntil { !model.isSaving })
        #expect(reply == true)
        #expect(model.receipt == nil)
        #expect(!model.player.isSavingTags)
    }

    @Test("No-op, numeric errors, multivalue fields and dirty close are distinct")
    func draftAndClose() async throws {
        let (model, _, _, dir) = try await setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(!model.isDirty)
        #expect(!model.canSave)
        model.draft[.artist] = "should remain readonly"
        #expect(!model.isDirty)
        model.draft[.trackNumber] = "13"
        #expect(model.validationErrors[.trackNumber] != nil)
        #expect(!model.canSave)
        model.draft[.trackNumber] = "3"
        #expect(model.canSave)
        var dismissed = false
        model.onDismiss = { dismissed = true }
        model.requestClose()
        #expect(model.showUnsavedPrompt)
        #expect(!dismissed)
        model.cancelClose()
        #expect(model.isDirty)
        model.requestClose(); model.discardAndClose()
        #expect(dismissed)
    }

    @Test("Saving through a symbolic link preserves that library reference")
    func symbolicLinkReference() async throws {
        let (model, _, record, dir) = try await setup(useAlias: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let alias = model.track.url
        let localLyrics = alias.deletingPathExtension().appendingPathExtension("lrc")
        try "[00:01.00] Local lyrics".write(to: localLyrics, atomically: true, encoding: .utf8)
        #expect(model.localLyricsURL == localLyrics)
        model.draft[.title] = "Alias edit"
        model.save()
        #expect(await waitUntil { !model.isSaving })
        #expect(model.message == nil)
        #expect(record.urlString == alias.absoluteString)
        #expect(model.player.playlistManager.tracks.first?.url == alias)
        #expect(try FileManager.default.attributesOfItem(atPath: alias.path)[.type] as? FileAttributeType == .typeSymbolicLink)
    }

    @Test("⌘W in another window leaves an unsaved tag draft alone")
    func closeOnlyFocusedEditor() async throws {
        let (model, _, _, dir) = try await setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let delegate = AppDelegate()
        defer { delegate.dockingCoordinator.shutdown() }
        let editorWindow = NSWindow()
        delegate.tagEditor = model
        model.editingWindow = editorWindow
        model.draft[.title] = "Unsaved title"
        #expect(!delegate.handleCommandW(for: NSWindow()))
        #expect(!model.showUnsavedPrompt)
        #expect(delegate.handleCommandW(for: editorWindow))
        #expect(model.showUnsavedPrompt)
    }

    @Test("Pending input is committed before save, close, or quit checks the draft")
    func markedInputBeforeActions() async throws {
        for action in ["close", "save", "quit"] {
            let (model, _, _, dir) = try await setup()
            defer { try? FileManager.default.removeItem(at: dir) }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 280, height: 30))
            field.stringValue = model.draft[.title] ?? ""
            let delegate = TagInputCommitDelegate { model.draft[.title] = field.stringValue }
            field.delegate = delegate
            window.contentView?.addSubview(field)
            model.editingWindow = window
            #expect(window.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.setMarkedText("中文待确认", selectedRange: NSRange(location: 5, length: 0),
                                 replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            #expect(editor.hasMarkedText())
            #expect(!model.isDirty)
            var dismissed = false
            var quitReply: Bool?
            model.onDismiss = { dismissed = true }
            switch action {
            case "save": model.save()
            case "quit": model.requestTermination { quitReply = $0 }
            default: model.requestClose()
            }
            #expect(model.draft[.title] == "中文待确认")
            if action == "save" {
                #expect(await waitUntil { !model.isSaving })
                #expect(model.fileWasSaved)
                #expect(dismissed)
                let saved = try await TrackTagService().read(url: model.track.url)
                #expect(saved.text(.title) == "中文待确认")
            } else {
                #expect(model.showUnsavedPrompt)
                #expect(!dismissed)
                #expect(quitReply == nil)
                model.cancelClose()
                #expect(model.isDirty)
                #expect(!model.showUnsavedPrompt)
                if action == "quit" { #expect(quitReply == false) }
                #expect(field.currentEditor() != nil)
            }
            withExtendedLifetime(delegate) {}
        }
    }

    @Test("Cancelling an unsaved draft prevents restart preparation and quitting")
    func quitEntryProtectsDraft() async throws {
        let (model, _, _, dir) = try await setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let delegate = AppDelegate()
        delegate.tagEditor = model
        model.draft[.title] = "未保存的修改"
        var dismissed = false
        model.onDismiss = { dismissed = true }
        var prepared = false
        var quitReply: Bool?
        delegate.requestQuit(prepare: { prepared = true; return false }, reply: { quitReply = $0 })
        #expect(model.showUnsavedPrompt)
        #expect(!dismissed)
        #expect(!prepared)
        model.cancelClose()
        #expect(model.isDirty)
        #expect(!dismissed)
        #expect(!prepared && quitReply == false)
        quitReply = nil
        delegate.requestQuit(prepare: { prepared = true; return false }, reply: { quitReply = $0 })
        model.discardAndClose()
        #expect(prepared && quitReply == false)
    }

    @Test("Repeated quit requests resolve the earlier caller and keep the draft")
    func repeatedQuitRequests() async throws {
        let (model, _, _, dir) = try await setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.draft[.title] = "未保存的修改"
        var first: Bool?
        var second: Bool?
        model.requestTermination { first = $0 }
        model.requestTermination { second = $0 }
        #expect(first == false)
        #expect(second == nil)
        #expect(model.showUnsavedPrompt)
        model.cancelClose()
        #expect(second == false)
        #expect(model.isDirty)
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }
}

@MainActor
private final class TagInputCommitDelegate: NSObject, NSTextFieldDelegate {
    let commit: () -> Void
    init(commit: @escaping () -> Void) { self.commit = commit }
    func controlTextDidEndEditing(_ notification: Notification) { commit() }
}

@MainActor
private final class TagEditorPlaybackCore: AudioPlayerCoreProtocol {
    var canSeek = true
    weak var delegate: (any AudioPlayerCoreDelegate)?
    var isPlaying = false
    var repeatMode: RepeatMode = .off
    var stopCount = 0
    func loadTrack(_ track: AudioTrack, startingAt time: TimeInterval) async -> Bool { true }
    func enqueueTrack(_ track: AudioTrack) -> AudioEnqueueResult { .enqueued(track.id) }
    func play() { isPlaying = true; delegate?.playerCoreDidUpdatePlaybackState(true) }
    func pause() { isPlaying = false; delegate?.playerCoreDidUpdatePlaybackState(false) }
    func prepareForTrackSwitch() { stopCount += 1; pause() }
    func seek(to time: TimeInterval) {}
    func setVolume(_ volume: Double, immediately: Bool) {}
    func getCurrentPlaybackTime() -> TimeInterval { 0 }
}

@MainActor
private final class FailingTagDataService: TestDataServiceProxy {
    let base: DataService
    var failSaves = false
    init(base: DataService) { self.base = base }
    func makeLibraryWriter() -> any DataServiceProtocol {
        let context = ModelContext(base.modelContainer)
        context.autosaveEnabled = false
        let writer = FailingTagDataService(base: DataService(context: context))
        writer.failSaves = failSaves
        return writer
    }
    func save() throws(AppError) {
        if failSaves { throw AppError.swiftDataFailed(underlying: CocoaError(.fileWriteUnknown)) }
        try base.save()
    }
}

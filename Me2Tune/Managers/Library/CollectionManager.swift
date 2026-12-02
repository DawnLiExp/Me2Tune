//
//  CollectionManager.swift
//  Me2Tune
//
//  专辑收藏状态、文件夹导入与延迟加载
//

import Foundation
import Observation
import OSLog

private let logger = Logger.collection

struct AlbumImportFailure {
    let folder: URL
    let error: AppError
}

@MainActor
@Observable
final class CollectionManager {
    // MARK: - Published States

    private(set) var albums: [Album] = []
    private(set) var isLoaded = false
    private(set) var isLoading = false

    var lastScrollAlbumId: UUID?

    // MARK: - Private Properties

    private let libraryStore: LibraryStore
    private var delayedLoadTask: Task<Void, Never>?

    // MARK: - Computed Properties

    var albumCount: Int {
        albums.count
    }

    // MARK: - Initialization

    init(libraryStore: LibraryStore) {
        self.libraryStore = libraryStore
        logger.debug("✅ CollectionManager initialized")
    }

    // MARK: - Delayed Loading

    func refreshTrackMetadata(_ track: AudioTrack) {
        for albumIndex in albums.indices {
            for trackIndex in albums[albumIndex].tracks.indices where albums[albumIndex].tracks[trackIndex].id == track.id {
                albums[albumIndex].tracks[trackIndex] = track
            }
        }
    }

    func scheduleDelayedLoad(delay: TimeInterval = 0.5) {
        guard delayedLoadTask == nil else {
            logger.debug("Delayed load already scheduled, skipping")
            return
        }

        delayedLoadTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                logger.debug("Delayed load cancelled")
                return
            }

            logger.info("⏰ Starting delayed collection load after \(delay)s sleep")
            await loadCollections()

            self.isLoaded = true
            self.delayedLoadTask = nil
        }
    }

    func populateWithSingleAlbum(_ album: Album) {
        guard !isLoaded else { return }

        if !albums.contains(where: { $0.id == album.id }) {
            albums.append(album)
        }
    }

    func ensureLoaded() async {
        guard !isLoaded else { return }

        if let task = delayedLoadTask {
            task.cancel()
            delayedLoadTask = nil
        }

        isLoading = true
        await loadCollections()
        isLoaded = true
        isLoading = false
    }

    // MARK: - Single Album Loading

    func loadSingleAlbum(id: UUID) async -> Album? {
        if let cached = albums.first(where: { $0.id == id }) {
            return cached
        }

        return libraryStore.album(id: id)
    }

    // MARK: - Album Management

    func addAlbumFromPlaylist(name: String, tracks: [AudioTrack]) async throws(AppError) -> UUID? {
        await ensureLoaded()

        guard !tracks.isEmpty else {
            logger.warning("Cannot create album from empty playlist")
            return nil
        }

        return try createAlbum(name: name, folderURL: nil, tracks: tracks)?.id
    }

    @discardableResult
    func addAlbum(from url: URL) async -> [AlbumImportFailure] {
        await ensureLoaded()
        let importedFolders = Set(albums.compactMap { $0.folderURL?.path })
        return await importFolders(from: url, skipping: importedFolders)
    }

    private func createAlbum(name: String, folderURL: URL?, tracks: [AudioTrack]) throws(AppError) -> Album? {
        // Another import may have committed this folder while metadata was loading.
        if let folderURL, albums.contains(where: { $0.folderURL?.path == folderURL.path }) { return nil }
        guard let album = try libraryStore.createAlbum(name: name, folderURL: folderURL, tracks: tracks) else { return nil }
        albums.append(album)
        logger.info("Added album: \(name) (\(tracks.count) tracks)")
        return album
    }

    func removeAlbum(id: UUID) throws(AppError) {
        try libraryStore.removeAlbum(id: id)
        albums.removeAll { $0.id == id }
    }

    func renameAlbum(id: UUID, newName: String) throws(AppError) {
        guard let index = albums.firstIndex(where: { $0.id == id }), albums[index].name != newName else { return }
        try libraryStore.renameAlbum(id: id, newName: newName)
        albums[index].name = newName
    }

    func moveAlbum(from source: Int, to destination: Int) throws(AppError) {
        guard albums.indices.contains(source), albums.indices.contains(destination), source != destination else { return }
        var reordered = albums
        let moved = reordered.remove(at: source)
        reordered.insert(moved, at: destination)

        try libraryStore.reorderAlbums(reordered.map(\.id))
        albums = reordered
    }

    func clearAllAlbums() throws(AppError) {
        try libraryStore.clearAlbums()
        albums.removeAll()
    }

    // MARK: - Private Methods

    private func loadCollections() async {
        do {
            albums = try libraryStore.albums()
            logger.info("Loaded \(self.albums.count) albums")
        } catch {
            logger.notice("No existing collections to load")
        }
    }

    // MARK: - File Scanning

    @concurrent
    private func importFolders(from url: URL, skipping importedFolders: Set<String>) async -> [AlbumImportFailure] {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        let recursive = fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        var folders = [recursive ? url : url.deletingLastPathComponent()]
        var failures: [AlbumImportFailure] = []

        while let folder = folders.popLast() {
            let needsTracks = !importedFolders.contains(folder.path)
            guard recursive || needsTracks else { continue }
            let contents = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            var audioFiles: [URL] = []
            // Visit children in the directory's original order when popping the stack.
            for item in contents.reversed() {
                if recursive, fileManager.fileExists(atPath: item.path, isDirectory: &isDirectory), isDirectory.boolValue {
                    folders.append(item)
                } else if needsTracks, AudioFileSupport.isSupportedAudioFile(item) {
                    audioFiles.append(item)
                }
            }
            guard !audioFiles.isEmpty else { continue }
            audioFiles.sort { $0.lastPathComponent < $1.lastPathComponent }
            let tracks = await loadTracksFromURLs(audioFiles)
            do {
                _ = try await createAlbum(name: folder.lastPathComponent, folderURL: folder, tracks: tracks)
            } catch {
                failures.append(AlbumImportFailure(folder: folder, error: error))
            }
        }
        return failures
    }

    private func loadTracksFromURLs(_ urls: [URL]) async -> [AudioTrack] {
        await withTaskGroup(of: (Int, AudioTrack).self) { group in
            for (index, url) in urls.enumerated() {
                group.addTask {
                    let track = TrackImportReader.read(url)
                    return (index, track)
                }
            }

            var tracksWithIndex: [(Int, AudioTrack)] = []
            for await result in group {
                tracksWithIndex.append(result)
            }
            return tracksWithIndex.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}

import AppKit
import CryptoKit
import Testing
@testable import Me2Tune

@MainActor
@Suite("封面磁盘索引")
struct ArtworkCacheIndexTests {
    private typealias Entry = ArtworkCacheService.CacheEntry
    private typealias Metadata = ArtworkCacheService.CacheMetadata
    private let old = Date(timeIntervalSince1970: 1_600_000_000)

    @Test("按需读取旧版索引，磁盘命中合并访问时间，未命中保持原记录")
    func legacyIndexAndDeferredAccesses() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ArtworkCacheService(cacheDirectory: root, accessSaveDelay: .milliseconds(250))
        let urls = ["a", "b", "missing"].map { root.appendingPathComponent("music/\($0).mp3") }
        let entries = urls.map { entry($0, name: $0.deletingPathExtension().lastPathComponent) }
        let index = root.appendingPathComponent("cache_metadata.json")
        let seed = try JSONEncoder().encode(Metadata(version: 1, entries: entries))
        try seed.write(to: index)
        let jpeg = try imageData()
        for name in ["a", "b"] { try jpeg.write(to: root.appendingPathComponent("\(name).jpg")) }

        #expect(await cache.artwork(for: urls[0]) != nil)
        #expect(await cache.artwork(for: urls[1]) != nil)
        #expect(await cache.artwork(for: urls[2]) == nil)
        #expect(try Data(contentsOf: index) == seed)
        let deadline = ContinuousClock.now + .seconds(3)
        while try Data(contentsOf: index) == seed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let metadata = try readIndex(root)
        #expect(metadata.version == 1)
        #expect(metadata.entries.count == 3)
        #expect(Set(metadata.entries.filter { $0.lastAccess > old }.map(\.fileName)) == ["a", "b"])
        #expect(metadata.entries.allSatisfy { $0.createdAt == old })
        let reopened = ArtworkCacheService(cacheDirectory: root)
        #expect(await reopened.getCacheStats().totalSize == 3 * 123)
    }

    @Test("同名封面分别持久化，新增和失效吸收待写的访问记录")
    func duplicateNamesAndImmediateWrites() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("a/song.mp3")
        let second = root.appendingPathComponent("b/song.mp3")
        let jpeg = try imageData()
        try addCover(jpeg, for: first)
        try addCover(jpeg, for: second)
        let disk = root.appendingPathComponent("cache")
        let cache = ArtworkCacheService(cacheDirectory: disk, accessSaveDelay: .milliseconds(250))
        #expect(await cache.artwork(for: first) != nil)
        let initial = try #require(readIndex(disk).entries.first)
        #expect(initial.fileName == "song")
        await cache.clearMemoryCache()
        #expect(await cache.artwork(for: first) != nil)
        #expect(await cache.artwork(for: second) != nil)
        let saved = try readIndex(disk)
        #expect(Set(saved.entries.map(\.fileName)) == ["song", "song-1"])
        let firstSaved = try #require(saved.entries.first { $0.urlHash == initial.urlHash })
        #expect(firstSaved.lastAccess > initial.lastAccess)
        try FileManager.default.removeItem(at: second.deletingLastPathComponent())
        let reopened = ArtworkCacheService(cacheDirectory: disk, accessSaveDelay: .milliseconds(250))
        #expect(await reopened.artwork(for: second) != nil)
        await reopened.invalidate(url: first)
        let remaining = try readIndex(disk)
        #expect(remaining.entries.map(\.fileName) == ["song-1"])
        #expect(!FileManager.default.fileExists(atPath: disk.appendingPathComponent("song.jpg").path))
        let index = disk.appendingPathComponent("cache_metadata.json")
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: index.path)
        try await Task.sleep(for: .milliseconds(500))
        let attributes = try FileManager.default.attributesOfItem(atPath: index.path)
        #expect(attributes[.modificationDate] as? Date == old)
        withExtendedLifetime(cache) {}
        withExtendedLifetime(reopened) {}
    }

    @Test("达到容量上限后淘汰未访问的最旧封面，并在一次结构保存中保留最近命中")
    func evictionUsesInMemoryAccessTime() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = root.appendingPathComponent("cache")
        let cache = ArtworkCacheService(cacheDirectory: disk)
        let recent = root.appendingPathComponent("music/recent.mp3")
        let victim = root.appendingPathComponent("music/victim.mp3")
        var entries = [entry(recent, name: "recent"), entry(victim, name: "victim")]
        entries[1].lastAccess = old.addingTimeInterval(1)
        for index in 2..<CacheConfigManager.maxCacheCount {
            entries.append(Entry(urlHash: "unused-\(index)", fileName: "file-\(index)",
                                 lastAccess: old.addingTimeInterval(2), fileSize: 123, createdAt: old))
        }
        try JSONEncoder().encode(Metadata(version: 1, entries: entries))
            .write(to: disk.appendingPathComponent("cache_metadata.json"))
        let jpeg = try imageData()
        for name in ["recent", "victim"] { try jpeg.write(to: disk.appendingPathComponent("\(name).jpg")) }
        #expect(await cache.artwork(for: recent) != nil)
        let added = root.appendingPathComponent("new/added.mp3")
        try addCover(jpeg, for: added)
        #expect(await cache.artwork(for: added) != nil)
        let saved = try readIndex(disk)
        #expect(saved.entries.count == CacheConfigManager.maxCacheCount)
        #expect(saved.entries.contains { $0.fileName == "recent" && $0.lastAccess > old })
        #expect(saved.entries.contains { $0.fileName == "added" })
        #expect(!saved.entries.contains { $0.fileName == "victim" })
        #expect(!FileManager.default.fileExists(atPath: disk.appendingPathComponent("victim.jpg").path))
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func entry(_ url: URL, name: String) -> Entry {
        let hash = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return Entry(urlHash: hash, fileName: name, lastAccess: old, fileSize: 123, createdAt: old)
    }

    private func readIndex(_ disk: URL) throws -> Metadata {
        let data = try Data(contentsOf: disk.appendingPathComponent("cache_metadata.json"))
        return try JSONDecoder().decode(Metadata.self, from: data)
    }

    private func imageData() throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        return try #require(bitmap.representation(using: .jpeg, properties: [:]))
    }

    private func addCover(_ jpeg: Data, for track: URL) throws {
        let folder = track.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try jpeg.write(to: folder.appendingPathComponent("cover.jpg"))
    }
}

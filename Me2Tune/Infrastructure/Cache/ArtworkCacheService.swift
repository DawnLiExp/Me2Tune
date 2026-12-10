//
//  ArtworkCacheService.swift
//  Me2Tune
//
//  封面缓存服务 - 内存+磁盘双层缓存 + LRU清理
//

import AppKit
import CryptoKit
import Foundation
import ImageIO
import OSLog

nonisolated protocol PlaybackArtworkProviding: Sendable {
    func artwork(for url: URL) async -> NSImage?
    func invalidate(url: URL) async
}

actor ArtworkCacheService: PlaybackArtworkProviding {
    // MARK: - Singleton
    
    static let shared = ArtworkCacheService()
    
    // MARK: - Cache Configuration
    
    private let memoryCache = NSCache<NSURL, NSImage>()
    private let thumbnailSize: CGSize = .init(width: 300, height: 300)
    private nonisolated let logger = Logger.artwork
    
    private let diskCacheURL: URL
    private let metadataURL: URL
    private var entriesByHash: [String: CacheEntry] = [:]
    private var indexLoaded = false
    private var accessSaveTask: Task<Void, Never>?
    private let accessSaveDelay: Duration
    
    // MARK: - Concurrent Loading Control
    
    private var loadingTasks: [URL: Task<NSImage?, Never>] = [:]
    private var revisions: [URL: UUID] = [:]

    func invalidate(url: URL) {
        revisions[url] = UUID()
        loadingTasks.removeValue(forKey: url)?.cancel()
        memoryCache.removeObject(forKey: url as NSURL)
        loadIndexIfNeeded()
        guard let entry = entriesByHash.removeValue(forKey: hashURL(url)) else { return }
        try? FileManager.default.removeItem(at: diskCacheURL.appendingPathComponent("\(entry.fileName).jpg"))
        saveMetadata()
    }
    
    // MARK: - Types
    
    struct CacheEntry: Codable, Sendable {
        let urlHash: String
        let fileName: String
        var lastAccess: Date
        let fileSize: Int
        let createdAt: Date
    }
    
    struct CacheMetadata: Codable, Sendable {
        let version: Int
        let entries: [CacheEntry]
    }
    
    // MARK: - Initialization
    
    init(cacheDirectory: URL? = nil, accessSaveDelay: Duration = .seconds(5)) {
        // ✅ 使用静态方法获取路径
        self.diskCacheURL = cacheDirectory ?? CacheConfigManager.getArtworkCacheDirectory()
        self.metadataURL = diskCacheURL.appendingPathComponent("cache_metadata.json")
        self.accessSaveDelay = accessSaveDelay
        
        memoryCache.countLimit = 100
        memoryCache.totalCostLimit = 50 * 1024 * 1024 // 50MB
        
        // 确保目录存在
        try? FileManager.default.createDirectory(
            at: diskCacheURL,
            withIntermediateDirectories: true
        )
        
        logger.info("ArtworkCacheService initialized at: \(self.diskCacheURL.path)")
    }
    
    // MARK: - Public Methods
    
    func artwork(for url: URL) async -> NSImage? {
        let revision = revisions[url]
        // 1. Check memory cache
        if let cached = memoryCache.object(forKey: url as NSURL) {
            return cached
        }
        
        // 2. Check if already loading
        if let existingTask = loadingTasks[url] {
            let result = await existingTask.value
            return revisions[url] == revision ? result : nil
        }
        
        // 3. Create new loading task
        let task = Task<NSImage?, Never> {
            // Check disk cache
            if let diskCached = loadFromDiskCache(url: url) {
                guard revisions[url] == revision, !Task.isCancelled else { return nil }
                cacheInMemory(diskCached, for: url)
                return diskCached
            }
            
            // Extract from audio file
            if let extracted = await extractArtwork(from: url) {
                guard revisions[url] == revision, !Task.isCancelled else { return nil }
                cacheToDisk(extracted, for: url)
                guard revisions[url] == revision, !Task.isCancelled else { return nil }
                cacheInMemory(extracted, for: url)
                return extracted
            }
            
            logger.info("No artwork found for: \(url.lastPathComponent)")
            return nil
        }
        
        loadingTasks[url] = task
        let result = await task.value
        
        if loadingTasks[url] == task {
            loadingTasks[url] = nil
        }
        
        return revisions[url] == revision ? result : nil
    }
    
    func preloadArtworks(for urls: [URL], priority: TaskPriority = .utility) {
        Task(priority: priority) {
            for url in urls {
                _ = await artwork(for: url)
            }
        }
    }
    
    func clearMemoryCache() {
        memoryCache.removeAllObjects()
        logger.debug("Memory cache cleared")
    }
    
    func getCacheStats() async -> (count: Int, totalSize: Int) {
        loadIndexIfNeeded()
        return (entriesByHash.count, entriesByHash.values.reduce(0) { $0 + $1.fileSize })
    }
    
    // MARK: - Private Methods
    
    private func cacheInMemory(_ image: NSImage, for url: URL) {
        memoryCache.setObject(image, forKey: url as NSURL)
    }
    
    private func loadFromDiskCache(url: URL) -> NSImage? {
        loadIndexIfNeeded()
        let urlHash = hashURL(url)
        guard let entry = entriesByHash[urlHash] else { return nil }
        let cacheFile = diskCacheURL.appendingPathComponent("\(entry.fileName).jpg")
        
        guard FileManager.default.fileExists(atPath: cacheFile.path),
              let image = NSImage(contentsOf: cacheFile)
        else {
            return nil
        }
        
        entriesByHash[urlHash]?.lastAccess = Date()
        scheduleAccessSave()
        
        return image
    }
    
    private func cacheToDisk(_ image: NSImage, for url: URL) {
        let urlHash = hashURL(url)
        let fileName = url.deletingPathExtension().lastPathComponent
        let finalFileName = findAvailableFileName(baseFileName: fileName, urlHash: urlHash)
        let cacheFile = diskCacheURL.appendingPathComponent("\(finalFileName).jpg")
        
        guard let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let jpegData = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
        else {
            return
        }
        
        do {
            try jpegData.write(to: cacheFile, options: .atomic)
            
            let fileSize = jpegData.count
            
            entriesByHash[urlHash] = CacheEntry(
                urlHash: urlHash,
                fileName: finalFileName,
                lastAccess: Date(),
                fileSize: fileSize,
                createdAt: Date()
            )
            cleanupIfNeeded()
            saveMetadata()
            
            logger.info("💾 Cached artwork: \(finalFileName).jpg (\(fileSize) bytes)")
        } catch {
            logger.error("Failed to cache artwork: \(error)")
        }
    }
    
    private func extractArtwork(from url: URL) async -> NSImage? {
        if let artworkData = await FileMetadataReader.shared.metadata(
            for: url,
            includingArtworkData: true
        )?.artworkData,
           let source = CGImageSourceCreateWithData(artworkData as CFData, nil),
           let image = thumbnail(from: source) {
            return image
        }

        return extractFolderArtwork(from: url)
    }
    
    private func extractFolderArtwork(from url: URL) -> NSImage? {
        let directory = url.deletingLastPathComponent()
        let fileManager = FileManager.default
        
        guard let contents = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        
        let imageExtensions = ["jpg", "jpeg", "png", "bmp", "tiff", "tif"]
        let imageFiles = contents
            .filter { imageExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        
        guard let firstImage = imageFiles.first,
              let source = CGImageSourceCreateWithURL(firstImage as CFURL, nil)
        else {
            return nil
        }
        
        return thumbnail(from: source)
    }
    
    private func thumbnail(from source: CGImageSource) -> NSImage? {
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }

        // ImageIO limits the long edge. Keep enough pixels on the short edge for the square stretch.
        let size = thumbnailSize
        let longEdge = max(width, height)
        let scale = min(1, size.width / CGFloat(min(width, height)))
        let maxPixels = Int(ceil(CGFloat(longEdge) * scale))
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ] as CFDictionary) else { return nil }
        
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        
        guard let context = CGContext(
            data: nil,
            width: Int(size.width),
            height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }
        
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(origin: .zero, size: size))
        
        guard let resizedCGImage = context.makeImage() else {
            return nil
        }
        
        let newImage = NSImage(size: size)
        let resizedBitmap = NSBitmapImageRep(cgImage: resizedCGImage)
        newImage.addRepresentation(resizedBitmap)
        
        return newImage
    }
    
    // MARK: - Metadata Management
    
    private func hashURL(_ url: URL) -> String {
        let data = Data(url.absoluteString.utf8)
        let hash = SHA256.hash(data: data)
        return hash.compactMap { String(format: "%02x", $0) }.joined()
    }
    
    private func findAvailableFileName(baseFileName: String, urlHash: String) -> String {
        if let existing = entriesByHash[urlHash] {
            return existing.fileName
        }
        
        let existingFileNames = Set(entriesByHash.values.map(\.fileName))
        
        if !existingFileNames.contains(baseFileName) {
            return baseFileName
        }
        
        var counter = 1
        while true {
            let candidate = "\(baseFileName)-\(counter)"
            if !existingFileNames.contains(candidate) {
                return candidate
            }
            counter += 1
            
            if counter > 100 {
                logger.warning("Too many duplicates, using hash fallback")
                return String(urlHash.prefix(8))
            }
        }
    }
    
    private func cleanupIfNeeded() {
        let removeCount = entriesByHash.count - CacheConfigManager.maxCacheCount
        guard removeCount > 0 else { return }
        let oldest = entriesByHash.values.sorted { $0.lastAccess < $1.lastAccess }.prefix(removeCount)
        for entry in oldest {
            entriesByHash.removeValue(forKey: entry.urlHash)
            let fileURL = diskCacheURL.appendingPathComponent("\(entry.fileName).jpg")
            try? FileManager.default.removeItem(at: fileURL)
        }
        logger.info("🧹 LRU cleanup: removed \(removeCount) oldest artworks")
    }
    
    private func loadIndexIfNeeded() {
        guard !indexLoaded else { return }
        indexLoaded = true
        guard let data = try? Data(contentsOf: metadataURL),
              let metadata = try? JSONDecoder().decode(CacheMetadata.self, from: data)
        else { return }
        entriesByHash = Dictionary(metadata.entries.map { ($0.urlHash, $0) }, uniquingKeysWith: { first, _ in first })
    }
    
    private func scheduleAccessSave() {
        guard accessSaveTask == nil else { return }
        accessSaveTask = Task { [weak self, accessSaveDelay] in
            try? await Task.sleep(for: accessSaveDelay)
            await self?.savePendingAccesses()
        }
    }

    private func savePendingAccesses() {
        guard !Task.isCancelled else { return }
        saveMetadata()
    }

    private func saveMetadata() {
        accessSaveTask?.cancel()
        accessSaveTask = nil
        do {
            let metadata = CacheMetadata(version: 1, entries: Array(entriesByHash.values))
            try JSONEncoder().encode(metadata).write(to: metadataURL, options: .atomic)
        } catch {
            logger.error("Failed to save artwork metadata: \(error)")
        }
    }
}

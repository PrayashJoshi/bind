//
//  BindCoverDiskCache.swift
//  Bind
//
//  Two-tier cover preview cache:
//  Tier 1: Fast in-memory NSCache
//  Tier 2: On-disk LRU cache with ImageIO downsampling
//

import Foundation
import AppKit
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import os

// MARK: - Bind Cover Disk Cache Actor

/// Thread-safe actor providing a two-tier cover thumbnail cache:
/// 1. In-memory `NSCache` for immediate zero-I/O frame retrieval;
/// 2. Disk LRU cache in `BindStoragePaths.previewsCacheDirectory` with ImageIO downsampling.
public actor BindCoverDiskCache {
    public static let shared = BindCoverDiskCache()

    private let logger = Logger(subsystem: "com.bind.app", category: "BindCoverDiskCache")

    nonisolated public let cacheDirectory: URL
    nonisolated public let maxDiskBytes: Int64
    nonisolated public let maxMemoryCount: Int
    nonisolated public let targetTrimRatio: Double

    private let memoryCache = NSCache<NSString, NSImage>()

    // MARK: - Initialization

    public init(
        cacheDirectory: URL? = nil,
        maxDiskBytes: Int64 = 100 * 1024 * 1024, // 100 MB default
        maxMemoryCount: Int = 120,
        targetTrimRatio: Double = 0.8 // Trim to 80% of max capacity on eviction
    ) {
        self.cacheDirectory = cacheDirectory ?? BindStoragePaths.previewsCacheDirectory
        self.maxDiskBytes = maxDiskBytes
        self.maxMemoryCount = maxMemoryCount
        self.targetTrimRatio = targetTrimRatio

        self.memoryCache.countLimit = maxMemoryCount
        self.ensureDirectoryExists()
    }

    nonisolated private func ensureDirectoryExists() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: cacheDirectory.path) {
            try? fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        }
    }

    // MARK: - Key Generation & File Mapping

    /// Generates a deterministic cache key for a storage item based on ID, update timestamp, and target dimensions.
    nonisolated public static func cacheKey(
        for item: BindStorageItem,
        targetSize: CGSize = CGSize(width: 400, height: 300)
    ) -> String {
        cacheKey(id: item.id, updatedAt: item.updatedAt, targetSize: targetSize)
    }

    /// Generates a deterministic cache key for an identifier and timestamp.
    nonisolated public static func cacheKey(
        id: String,
        updatedAt: Date,
        targetSize: CGSize = CGSize(width: 400, height: 300)
    ) -> String {
        let ts = Int64(updatedAt.timeIntervalSince1970 * 1000)
        let w = Int(targetSize.width)
        let h = Int(targetSize.height)
        return "\(id)_\(ts)_\(w)x\(h)"
    }

    /// Computes a collision-resistant, filesystem-safe filename for a given cache key.
    nonisolated public static func hashedFileName(forKey key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex).png"
    }

    /// Resolves the filesystem URL for a cached image key.
    nonisolated public func fileURL(forKey key: String) -> URL {
        cacheDirectory.appendingPathComponent(Self.hashedFileName(forKey: key))
    }

    // MARK: - Retrieval

    /// Retrieves an image from the two-tier cache.
    ///
    /// Checks memory cache first. If absent, checks disk cache, performs ImageIO downsampling,
    /// populates memory cache, and updates access timestamp for LRU tracking.
    public func image(forKey key: String, maxPixelSize: Int? = nil) async -> NSImage? {
        // Tier 1: In-memory cache hit
        if let memoryImage = memoryCache.object(forKey: key as NSString) {
            return memoryImage
        }

        // Tier 2: Disk cache hit
        let diskURL = fileURL(forKey: key)
        guard FileManager.default.fileExists(atPath: diskURL.path) else {
            return nil
        }

        let loadedImage: NSImage?
        if let maxPixelSize, maxPixelSize > 0 {
            loadedImage = Self.downsample(fileURL: diskURL, maxPixelSize: maxPixelSize)
        } else {
            loadedImage = Self.downsample(fileURL: diskURL, maxPixelSize: 800) ?? NSImage(contentsOf: diskURL)
        }

        guard let image = loadedImage else {
            // Heal cache: Remove unreadable/corrupted cache file so it can be regenerated cleanly
            try? FileManager.default.removeItem(at: diskURL)
            return nil
        }

        // Populate memory cache
        memoryCache.setObject(image, forKey: key as NSString)

        // Touch modification date for LRU access tracking
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: diskURL.path)

        return image
    }

    // MARK: - Storage

    /// Stores an NSImage into the two-tier cache (memory + atomic PNG disk write).
    public func store(_ image: NSImage, forKey key: String) async throws {
        // 1. Memory tier
        memoryCache.setObject(image, forKey: key as NSString)

        // 2. Encode to PNG
        guard let pngData = Self.pngRepresentation(for: image) else {
            throw BindStorageError.writeFailed("Failed to encode image to PNG representation")
        }

        // 3. Disk tier (atomic write)
        ensureDirectoryExists()
        let destinationURL = fileURL(forKey: key)
        try pngData.write(to: destinationURL, options: .atomic)
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: destinationURL.path)

        // 4. LRU eviction check
        try await evictLRUIfNeeded()
    }

    /// Stores raw image data into disk cache, downsamples for in-memory cache, and enforces LRU limits.
    public func store(imageData: Data, forKey key: String, maxPixelSize: Int? = nil) async throws {
        ensureDirectoryExists()
        let destinationURL = fileURL(forKey: key)
        try imageData.write(to: destinationURL, options: .atomic)
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: destinationURL.path)

        let targetPixel = maxPixelSize ?? 400
        if let thumbnail = Self.downsample(data: imageData, maxPixelSize: targetPixel) {
            memoryCache.setObject(thumbnail, forKey: key as NSString)
        }

        try await evictLRUIfNeeded()
    }

    // MARK: - Eviction & Invalidation

    /// Removes an image from both memory and disk caches.
    public func removeImage(forKey key: String) async throws {
        memoryCache.removeObject(forKey: key as NSString)
        let diskURL = fileURL(forKey: key)
        if FileManager.default.fileExists(atPath: diskURL.path) {
            try FileManager.default.removeItem(at: diskURL)
        }
    }

    /// Checks whether an image is cached either in memory or on disk.
    public func containsImage(forKey key: String) async -> Bool {
        if memoryCache.object(forKey: key as NSString) != nil {
            return true
        }
        return FileManager.default.fileExists(atPath: fileURL(forKey: key).path)
    }

    /// Checks whether the item is currently present in Tier 1 in-memory cache.
    public func hasMemoryCachedImage(forKey key: String) -> Bool {
        memoryCache.object(forKey: key as NSString) != nil
    }

    /// Checks whether the item exists in Tier 2 disk cache.
    public func hasDiskCachedImage(forKey key: String) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(forKey: key).path)
    }

    /// Clears Tier 1 in-memory cache.
    public func clearMemoryCache() {
        memoryCache.removeAllObjects()
    }

    /// Clears Tier 2 disk cache directory.
    public func clearDiskCache() async throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cacheDirectory.path) else { return }
        let items = try fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)
        for item in items {
            try fm.removeItem(at: item)
        }
    }

    /// Clears both memory and disk caches.
    public func clearAll() async throws {
        clearMemoryCache()
        try await clearDiskCache()
    }

    /// Computes the total byte footprint of all files stored in the disk cache.
    public func currentDiskUsage() async -> Int64 {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var total: Int64 = 0
        for file in files {
            if let values = try? file.resourceValues(forKeys: [.fileSizeKey]),
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    /// Returns the number of regular files stored in the disk cache.
    public func diskItemCount() async -> Int {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        return files.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }.count
    }

    /// Enforces the disk LRU eviction policy.
    ///
    /// If total disk usage exceeds `maxDiskBytes`, files are sorted by modification date
    /// ascending (least recently used) and removed until disk usage falls below `targetTrimRatio * maxDiskBytes`.
    public func evictLRUIfNeeded() async throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cacheDirectory.path) else { return }

        let resourceKeys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let fileURLs = try? fm.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: resourceKeys,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        struct CachedEntry {
            let url: URL
            let size: Int64
            let date: Date
        }

        var entries: [CachedEntry] = []
        var totalBytes: Int64 = 0

        for url in fileURLs {
            guard let values = try? url.resourceValues(forKeys: Set(resourceKeys)),
                  values.isRegularFile == true else {
                continue
            }
            let size = Int64(values.fileSize ?? 0)
            let date = values.contentModificationDate ?? Date.distantPast
            totalBytes += size
            entries.append(CachedEntry(url: url, size: size, date: date))
        }

        guard totalBytes > maxDiskBytes else {
            return
        }

        let targetBytes = Int64(Double(maxDiskBytes) * targetTrimRatio)
        entries.sort { $0.date < $1.date }

        for entry in entries {
            guard totalBytes > targetBytes else { break }
            do {
                try fm.removeItem(at: entry.url)
                totalBytes -= entry.size
                logger.debug("LRU evicted cover: \(entry.url.lastPathComponent, privacy: .public), freed: \(entry.size) bytes")
            } catch {
                logger.error("Failed to evict LRU file: \(entry.url.path, privacy: .public): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - ImageIO Downsampling

    /// Downsamples image data to a specified max pixel dimension using ImageIO without full bitmap decompression.
    nonisolated public static func downsample(data: Data, maxPixelSize: Int) -> NSImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        return downsample(imageSource: source, maxPixelSize: maxPixelSize)
    }

    /// Downsamples an image from a file URL to a specified max pixel dimension using ImageIO.
    nonisolated public static func downsample(fileURL: URL, maxPixelSize: Int) -> NSImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        return downsample(imageSource: source, maxPixelSize: maxPixelSize)
    }

    private static func downsample(imageSource: CGImageSource, maxPixelSize: Int) -> NSImage? {
        let downsampleOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]

        guard let cgThumbnail = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, downsampleOptions as CFDictionary) else {
            return nil
        }

        let size = NSSize(width: cgThumbnail.width, height: cgThumbnail.height)
        return NSImage(cgImage: cgThumbnail, size: size)
    }

    // MARK: - PNG Serialization Helper

    private static func pngRepresentation(for image: NSImage) -> Data? {
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let bitmapRep = NSBitmapImageRep(cgImage: cgImage)
            bitmapRep.size = image.size
            return bitmapRep.representation(using: .png, properties: [:])
        }
        if let tiffData = image.tiffRepresentation,
           let bitmapRep = NSBitmapImageRep(data: tiffData) {
            return bitmapRep.representation(using: .png, properties: [:])
        }
        return nil
    }
}

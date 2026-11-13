import ImageIO
import Observation
import OSLog
import UIKit
import UniformTypeIdentifiers

/// Turns any picked image (HEIC, PNG, JPEG…) into what the server accepts: an upright JPEG,
/// longest edge at most 1600 px, with no metadata (no EXIF, no GPS). The server checks and
/// strips again; doing it here keeps uploads small and location data off the network.
enum PhotoEncoder {
    static let maxEdge = 1600
    static let maxInputBytes = 10 * 1024 * 1024

    enum Failure: Error, Equatable {
        case tooLarge, unreadable
    }

    static func jpeg(from data: Data) throws -> Data {
        guard data.count <= maxInputBytes else { throw Failure.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw Failure.unreadable }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,  // applies EXIF orientation to the pixels
            kCGImageSourceThumbnailMaxPixelSize: maxEdge
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw Failure.unreadable
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Failure.unreadable
        }
        // Only the pixels go in: no source properties are copied, so no metadata survives.
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.unreadable }
        return output as Data
    }
}

/// Which copy of a photo to load: the ~200 px avatar thumbnail or the full 1600 px photo.
enum PhotoSize: Sendable {
    case thumbnail, full
}

/// Loads photos through short-lived signed URLs. Full photos stay in memory only; avatar
/// thumbnails are also kept on disk (Caches, at most a week), and signing out (purge) removes
/// both, so no account photos stay behind on the device.
@MainActor
@Observable
final class ProfilePhotoStore {
    private struct Key: Hashable {
        let id: String
        let size: PhotoSize
    }

    private var images: [Key: UIImage] = [:]
    /// Couldn't be loaded after a retry (missing file, offline); shown as initials or a
    /// placeholder instead of a spinner until sign-out.
    private var failed: Set<Key> = []
    @ObservationIgnored private let meService: MeService
    @ObservationIgnored private let diskCache: URL
    @ObservationIgnored private var loading: Set<Key> = []
    private static let logger = Logger(subsystem: "com.sporthop.app", category: "photos")
    private static let diskCacheAge: TimeInterval = 7 * 24 * 3600

    init(meService: MeService, diskCache: URL = ProfilePhotoStore.defaultDiskCache) {
        self.meService = meService
        self.diskCache = diskCache
        Self.removeOldFiles(in: diskCache)
    }

    nonisolated static var defaultDiskCache: URL {
        URL.cachesDirectory.appending(path: "avatar-thumbnails", directoryHint: .isDirectory)
    }

    func image(_ id: String, _ size: PhotoSize) -> UIImage? { images[Key(id: id, size: size)] }

    func hasFailed(_ id: String, _ size: PhotoSize) -> Bool { failed.contains(Key(id: id, size: size)) }

    /// Loads once per session: a failure is logged, retried once after a short pause, and then
    /// remembered, so the avatar settles on initials instead of waiting forever.
    func load(_ id: String, _ size: PhotoSize) async {
        let key = Key(id: id, size: size)
        guard images[key] == nil, !failed.contains(key), !loading.contains(key) else { return }
        loading.insert(key)
        defer { loading.remove(key) }
        if size == .thumbnail, let data = try? Data(contentsOf: diskFile(id)), let image = UIImage(data: data) {
            images[key] = image
            return
        }
        for attempt in 1...2 {
            do {
                let data = try await download(id, size)
                guard let image = UIImage(data: data) else { throw PhotoEncoder.Failure.unreadable }
                images[key] = image
                if size == .thumbnail { saveToDisk(data, id: id) }
                return
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("""
                    Photo \(id, privacy: .private) (\(String(describing: size))) failed, attempt \(attempt): \
                    \(error.localizedDescription, privacy: .public)
                    """)
                if attempt == 1 { try? await Task.sleep(for: .seconds(1)) }
            }
        }
        failed.insert(key)
    }

    /// Loads several avatar thumbnails side by side (a roster or an avatar stack).
    func loadThumbnails(_ ids: [String]) async {
        await withTaskGroup(of: Void.self) { group in
            for id in Set(ids) { group.addTask { await self.load(id, .thumbnail) } }
        }
    }

    /// Shows a just-picked photo right away, before the server copy is downloaded.
    func remember(_ image: UIImage, for id: String) { images[Key(id: id, size: .full)] = image }

    func forget(_ id: String) {
        for size in [PhotoSize.thumbnail, .full] {
            images[Key(id: id, size: size)] = nil
            failed.remove(Key(id: id, size: size))
        }
        try? FileManager.default.removeItem(at: diskFile(id))
    }

    func purge() {
        images = [:]
        failed = []
        try? FileManager.default.removeItem(at: diskCache)
    }

    private func download(_ id: String, _ size: PhotoSize) async throws -> Data {
        let url = try await meService.photoURL(id: id, thumbnail: size == .thumbnail)
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private func diskFile(_ id: String) -> URL {
        diskCache.appending(path: id.replacingOccurrences(of: "/", with: "_") + ".jpg")
    }

    private func saveToDisk(_ data: Data, id: String) {
        do {
            try FileManager.default.createDirectory(at: diskCache, withIntermediateDirectories: true)
            try data.write(to: diskFile(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            Self.logger.error("Thumbnail cache write failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Thumbnails of photos that were since replaced or removed don't linger past a week.
    private static func removeOldFiles(in directory: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let cutoff = Date.now.addingTimeInterval(-diskCacheAge)
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if (modified ?? .distantPast) < cutoff { try? FileManager.default.removeItem(at: file) }
        }
    }
}

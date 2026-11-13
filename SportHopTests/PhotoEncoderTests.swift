import ImageIO
@testable import SportHop
import Testing
import UIKit
import UniformTypeIdentifiers

struct PhotoEncoderTests {
    /// A 3000×2000 photo with GPS and a "rotate 90°" EXIF orientation, like one from the camera.
    private func cameraPhoto() throws -> Data {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 3000, height: 2000), format: {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return format
        }()).image { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
        }
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 41.7151, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 44.8271, kCGImagePropertyGPSLongitudeRef: "E"
            ]
        ]
        CGImageDestinationAddImage(destination, try #require(image.cgImage), properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func properties(_ data: Data) throws -> [CFString: Any] {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    @Test func removesGPSResizesAndAppliesOrientation() throws {
        let original = try cameraPhoto()
        #expect(try properties(original)[kCGImagePropertyGPSDictionary] != nil)

        let jpeg = try PhotoEncoder.jpeg(from: original)
        let result = try properties(jpeg)
        #expect(result[kCGImagePropertyGPSDictionary] == nil)
        #expect(result[kCGImagePropertyOrientation] as? Int ?? 1 == 1)
        // Rotated to portrait, longest edge 1600.
        #expect(result[kCGImagePropertyPixelWidth] as? Int == 1067)
        #expect(result[kCGImagePropertyPixelHeight] as? Int == 1600)
    }

    @Test func rejectsUnreadableAndOversizedInput() {
        #expect(throws: PhotoEncoder.Failure.unreadable) { try PhotoEncoder.jpeg(from: Data("<svg/>".utf8)) }
        #expect(throws: PhotoEncoder.Failure.tooLarge) {
            try PhotoEncoder.jpeg(from: Data(count: PhotoEncoder.maxInputBytes + 1))
        }
    }
}

/// Serves photos as local files and counts requests; IDs in `missing` always fail.
private actor FilePhotoService: MeService {
    let folder: URL
    let missing: Set<String>
    private(set) var requests: [String] = []

    init(folder: URL, missing: Set<String> = []) {
        self.folder = folder
        self.missing = missing
    }

    func fetchMe() async throws -> Me { MockMeService.readyAccount(id: "a") }
    func updateOnboarding(_ patch: OnboardingPatch) async throws -> Me { try await fetchMe() }
    func unregisterDevice(installationID: String) async throws {}
    func checkCanLinkProvider() async throws {}
    func photoURL(id: String, thumbnail: Bool) async throws -> URL {
        requests.append("\(id)\(thumbnail ? "@thumb" : "")")
        if missing.contains(id) { throw APIError.notFound }
        return folder.appending(path: "\(id).jpg")
    }
}

@MainActor
struct ProfilePhotoStoreTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var cache: URL { folder.appending(path: "cache") }

    private func writePhoto(_ id: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        try #require(image.jpegData(compressionQuality: 0.8)).write(to: folder.appending(path: "\(id).jpg"))
    }

    @Test func thumbnailsAreCachedOnDiskAndPurgedOnSignOut() async throws {
        try writePhoto("p1")
        let service = FilePhotoService(folder: folder)
        let store = ProfilePhotoStore(meService: service, diskCache: cache)
        await store.loadThumbnails(["p1", "p1"])
        #expect(store.image("p1", .thumbnail) != nil)
        #expect(store.image("p1", .full) == nil, "sizes are kept apart")
        #expect(await service.requests == ["p1@thumb"])

        let relaunched = ProfilePhotoStore(meService: service, diskCache: cache)
        await relaunched.load("p1", .thumbnail)
        #expect(relaunched.image("p1", .thumbnail) != nil)
        #expect(await service.requests == ["p1@thumb"], "a relaunch reads the thumbnail from disk")

        relaunched.purge()
        #expect(relaunched.image("p1", .thumbnail) == nil)
        #expect(!FileManager.default.fileExists(atPath: cache.path()), "no photos remain after sign-out")
    }

    @Test func failureIsRetriedOnceThenRemembered() async throws {
        let service = FilePhotoService(folder: folder, missing: ["gone"])
        let store = ProfilePhotoStore(meService: service, diskCache: cache)
        await store.load("gone", .thumbnail)
        #expect(store.hasFailed("gone", .thumbnail))
        #expect(await service.requests == ["gone@thumb", "gone@thumb"])
        await store.load("gone", .thumbnail)
        #expect(await service.requests.count == 2, "a failed photo isn't requested again this session")
        store.forget("gone")
        #expect(!store.hasFailed("gone", .thumbnail))
    }
}

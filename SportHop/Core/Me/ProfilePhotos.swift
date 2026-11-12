import ImageIO
import Observation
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

/// Loads photos through short-lived signed URLs and keeps them in memory only, so signing
/// out (purge) leaves no account photos behind on the device.
@MainActor
@Observable
final class ProfilePhotoStore {
    private(set) var images: [String: UIImage] = [:]
    /// Couldn't be loaded (missing file, offline); shown as a placeholder instead of a spinner.
    private(set) var failed: Set<String> = []
    @ObservationIgnored private let meService: MeService
    @ObservationIgnored private var loading: Set<String> = []

    init(meService: MeService) {
        self.meService = meService
    }

    func load(_ id: String) async {
        guard images[id] == nil, !loading.contains(id) else { return }
        loading.insert(id)
        defer { loading.remove(id) }
        failed.remove(id)
        guard let url = try? await meService.photoURL(id: id),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let image = UIImage(data: data) else {
            failed.insert(id)
            return
        }
        images[id] = image
    }

    /// Shows a just-picked photo right away, before the server copy is downloaded.
    func remember(_ image: UIImage, for id: String) { images[id] = image }

    func forget(_ id: String) { images[id] = nil }

    func purge() {
        images = [:]
        failed = []
    }
}

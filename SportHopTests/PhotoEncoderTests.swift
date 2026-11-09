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

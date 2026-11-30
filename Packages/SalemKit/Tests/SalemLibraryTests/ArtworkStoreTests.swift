import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import SalemLibrary

/// Plan D16: JPEG, PNG or HEIC in; two JPEG copies out, at most 1,500 and 600 px.
struct ArtworkStoreTests {
    let store = ArtworkStore(directory: try! temporaryDirectory())

    @Test func storesEachImageOnceAsTwoJPEGs() throws {
        let cover = image(width: 2, height: 2, type: .png)
        let id = try #require(try store.store(cover))
        #expect(try store.store(cover) == id)
        let files = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        #expect(files.sorted() == ArtworkStore.fileNames(of: id).sorted())
        // Small images aren't scaled up.
        #expect(try describe(store.url(for: id)) == "2x2 public.jpeg")
        #expect(try describe(store.thumbnailURL(for: id)) == "2x2 public.jpeg")
    }

    @Test func scalesBigCoversDown() throws {
        let id = try #require(try store.store(image(width: 3_000, height: 2_000, type: .jpeg)))
        #expect(try describe(store.url(for: id)) == "1500x1000 public.jpeg")
        #expect(try describe(store.thumbnailURL(for: id)) == "600x400 public.jpeg")
    }

    @Test func refusesOtherFormatsAndHugeImages() throws {
        #expect(try store.store(Data("not an image".utf8)) == nil)
        #expect(try store.store(image(width: 2, height: 2, type: .gif)) == nil)
        #expect(try store.store(image(width: 6_001, height: 6_000, type: .png)) == nil)  // just over 36 megapixels
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).isEmpty)
    }

    /// A gray image of that size, encoded as `type`.
    private func image(width: Int, height: Int, type: UTType) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// "<width>x<height> <type>" of the image file at `url`.
    private func describe(_ url: URL) throws -> String {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let (width, height) = (
            properties[kCGImagePropertyPixelWidth] as? Int, properties[kCGImagePropertyPixelHeight] as? Int
        )
        return "\(width ?? 0)x\(height ?? 0) \(CGImageSourceGetType(source) as String? ?? "?")"
    }
}

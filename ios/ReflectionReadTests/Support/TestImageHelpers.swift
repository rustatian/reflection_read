import CoreGraphics
import Foundation
import Testing
import UIKit

enum TestImageChannel: Equatable {
    case red
    case blue
    case other
}

enum TestImageHelpers {
    static func makeSolidJPEGData(width: Int, height: Int, color: UIColor) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return try #require(image.jpegData(compressionQuality: 0.9))
    }

    static func dominantChannel(of image: UIImage) -> TestImageChannel {
        guard let cgImage = image.cgImage else { return .other }
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard
            let context = CGContext(
                data: &pixel,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else {
            return .other
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let r = pixel[0]
        let b = pixel[2]
        if r > 200 && b < 60 { return .red }
        if b > 200 && r < 60 { return .blue }
        return .other
    }
}

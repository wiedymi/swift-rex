import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

extension RexLink {
    /// Require one unambiguous QR code. Camera scanners can pass the decoded text directly.
    public init(qrCode image: CGImage) throws {
        guard let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil) else {
            throw RexError.invalidMessage
        }
        let codes = detector.features(in: CIImage(cgImage: image))
        guard codes.count == 1, let text = (codes.first as? CIQRCodeFeature)?.messageString
        else { throw RexError.invalidArgument }
        try self.init(text)
    }
}

extension PairingLink {
    /// The image contains the one-time token. Do not cache it.
    public func qrCode() throws -> CGImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let code = filter.outputImage else { throw RexError.limitExceeded }
        let bounds = code.extent.insetBy(dx: -4, dy: -4)
        let image =
            code
            .composited(over: CIImage(color: .white).cropped(to: bounds))
            .transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let result = CIContext().createCGImage(image, from: image.extent) else {
            throw RexError.invalidMessage
        }
        return result
    }
}

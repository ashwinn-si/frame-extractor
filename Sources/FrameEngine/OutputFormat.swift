import AVFoundation
import CLossless
import ImageIO
import UniformTypeIdentifiers

public enum OutputFormat: String, CaseIterable, Identifiable, Sendable {
    case auto, heic, png, tiff, psd, png8, bmp, tga, jpeg, avif, jpeg2000, gif, pdf
    public var id: String { rawValue }

    public enum Fidelity: Sendable { case exact, rounded, lossy }

    public var name: String {
        switch self {
        case .auto: return "Automatic"
        case .heic: return "HEIC"
        case .png: return "PNG (16-bit)"
        case .png8: return "PNG (8-bit)"
        case .tiff: return "TIFF (16-bit)"
        case .psd: return "Photoshop (16-bit)"
        case .bmp: return "BMP"
        case .tga: return "TGA"
        case .jpeg: return "JPEG"
        case .avif: return "AVIF"
        case .jpeg2000: return "JPEG 2000"
        case .gif: return "GIF"
        case .pdf: return "PDF"
        }
    }

    public var fileExtension: String {
        switch self {
        case .auto: return ""
        case .png8: return "png"
        case .tiff: return "tiff"
        case .jpeg: return "jpg"
        case .jpeg2000: return "jp2"
        default: return rawValue
        }
    }

    public var fidelity: Fidelity {
        switch self {
        case .auto, .heic: return .exact
        case .png, .tiff, .psd, .png8, .bmp, .tga: return .rounded
        case .jpeg, .avif, .jpeg2000, .gif, .pdf: return .lossy
        }
    }

    public var sixteenBit: Bool { [.png, .tiff, .psd].contains(self) }

    /// iPhone videos (.mov) become HEIC and ordinary MP4s become PNG.
    public func resolved(for info: VideoInfo) -> OutputFormat {
        self == .auto ? (info.isMP4 ? .png : .heic) : self
    }

    var typeIdentifier: CFString {
        switch self {
        case .png, .png8: return UTType.png.identifier as CFString
        case .tiff: return UTType.tiff.identifier as CFString
        case .psd: return "com.adobe.photoshop-image" as CFString
        case .bmp: return UTType.bmp.identifier as CFString
        case .tga: return "com.truevision.tga-image" as CFString
        case .jpeg: return UTType.jpeg.identifier as CFString
        case .avif: return "public.avif" as CFString
        case .jpeg2000: return "public.jpeg-2000" as CFString
        case .gif: return UTType.gif.identifier as CFString
        case .pdf: return UTType.pdf.identifier as CFString
        case .auto, .heic: return "" as CFString
        }
    }
}

/// One decoded frame, held in memory exactly as the decoder produced it.
final class RawFrame: @unchecked Sendable {
    var pic = fx_picture()
    let colorSpace: CGColorSpace
    let color: ColorTags
    let chromaTop: Bool
    private let storage: UnsafeMutableRawPointer

    init(_ pb: CVPixelBuffer, info: VideoInfo) throws {
        guard CVPixelBufferGetPixelFormatType(pb) == info.nativePixelFormat, CVPixelBufferGetPlaneCount(pb) == 2 else {
            throw ExtractionError.decoder("macOS decoded this video into an unexpected pixel layout.")
        }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bytes = info.depth == 8 ? 1 : 2
        let cw = info.chroma == 444 ? w : (w + 1) / 2, ch = info.chroma == 420 ? (h + 1) / 2 : h
        color = .read({ CVBufferCopyAttachment(pb, $0, nil) }, height: min(w, h), fullRange: info.color.fullRange)
        let siting = CVBufferCopyAttachment(pb, kCVImageBufferChromaLocationTopFieldKey, nil) as? String
        chromaTop = siting == kCVImageBufferChromaLocation_TopLeft as String
        let attachments = CVBufferCopyAttachments(pb, .shouldPropagate) ?? [:] as CFDictionary
        colorSpace = CVImageBufferCreateColorSpaceFromAttachments(attachments)?.takeRetainedValue()
            ?? CGColorSpace(name: CGColorSpace.itur_709)!

        storage = .allocate(byteCount: (w * h + 2 * cw * ch) * bytes, alignment: 64)
        pic.width = Int32(w); pic.height = Int32(h); pic.depth = Int32(info.depth); pic.chroma = Int32(info.chroma)
        pic.fullRange = color.fullRange ? 1 : 0
        pic.primaries = Int32(color.primaries); pic.transfer = Int32(color.transfer); pic.matrix = Int32(color.matrix)
        pic.planes = (storage, storage + w * h * bytes, storage + (w * h + cw * ch) * bytes)
        pic.strides = (Int32(w * bytes), Int32(cw * bytes), Int32(cw * bytes))

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        fx_split_biplanar(CVPixelBufferGetBaseAddressOfPlane(pb, 0), Int32(CVPixelBufferGetBytesPerRowOfPlane(pb, 0)),
                          CVPixelBufferGetBaseAddressOfPlane(pb, 1), Int32(CVPixelBufferGetBytesPerRowOfPlane(pb, 1)),
                          info.depth == 8 ? 0 : 6, &pic)
    }
    deinit { storage.deallocate() }
}

enum FrameEncoder {
    static func encode(_ f: RawFrame, time: Double, info: VideoInfo, format: OutputFormat, preset: String = "ultrafast") throws -> Data {
        let date = info.creationDate?.addingTimeInterval(time)
        if format == .heic { return try heic(f, date: date, info: info, preset: preset) }
        return try rgb(f, date: date, info: info, format: format)
    }

    private static func heic(_ f: RawFrame, date: Date?, info: VideoInfo, preset: String) throws -> Data {
        var enc = fx_encoded()
        switch fx_encode_lossless(&f.pic, preset, &enc) {
        case 0: break
        case -2: throw ExtractionError.notExact
        default: throw ExtractionError.encoder("The HEIC encoder could not handle this \(f.pic.width)×\(f.pic.height) frame.")
        }
        defer { fx_encoded_free(&enc) }
        let writer = HEIFWriter(width: Int(f.pic.width), height: Int(f.pic.height), depth: info.depth, chroma: info.chroma,
                                color: f.color, orientation: info.orientation,
                                iccProfile: f.color.isHDR ? nil : f.colorSpace.copyICCData() as Data?)
        let exif = ExifBuilder(make: info.make, model: info.model, date: date, timeZone: info.timeZone).build()
        return try writer.makeFile(headers: Data(bytes: enc.headers, count: enc.headersSize),
                                   frame: Data(bytes: enc.frame, count: enc.frameSize), exif: exif)
    }

    private static func rgb(_ f: RawFrame, date: Date?, info: VideoInfo, format: OutputFormat) throws -> Data {
        let o = info.orientation
        let w = Int(o.swapsSides ? f.pic.height : f.pic.width), h = Int(o.swapsSides ? f.pic.width : f.pic.height)
        let wide = format.sixteenBit, stride = w * 3 * (wide ? 2 : 1)
        guard let mem = malloc(stride * h) else { throw ExtractionError.encoder("Not enough memory for this frame.") }
        fx_to_rgb(&f.pic, f.chromaTop ? 1 : 0, wide ? 0 : 1, o.mirrored ? 1 : 0, Int32(o.quarterTurnsCW), mem, stride)

        let provider = CGDataProvider(dataInfo: nil, data: mem, size: stride * h) { _, p, _ in free(UnsafeMutableRawPointer(mutating: p)) }!
        let bitmap = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | (wide ? CGBitmapInfo.byteOrder16Little.rawValue : 0))
        guard var image = CGImage(width: w, height: h, bitsPerComponent: wide ? 16 : 8, bitsPerPixel: wide ? 48 : 24,
                                  bytesPerRow: stride, space: f.colorSpace, bitmapInfo: bitmap, provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw ExtractionError.encoder("Could not create the image.")
        }
        // BMP and TGA can't carry a colour profile, so HDR has to be converted or it would look washed out.
        if f.color.isHDR, format == .bmp || format == .tga,
           let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            image = c.makeImage() ?? image
        }
        var tiff: [CFString: Any] = [:], exif: [CFString: Any] = [:]
        if let m = info.make { tiff[kCGImagePropertyTIFFMake] = m }
        if let m = info.model { tiff[kCGImagePropertyTIFFModel] = m }
        if let date {
            let s = ExifBuilder.stamp(date, info.timeZone)
            tiff[kCGImagePropertyTIFFDateTime] = s.date
            exif = [kCGImagePropertyExifDateTimeOriginal: s.date, kCGImagePropertyExifSubsecTimeOriginal: s.sub,
                    kCGImagePropertyExifOffsetTimeOriginal: s.offset]
        }
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: format == .avif ? 0.99 : 1.0]   // AVIF refuses 1.0
        if format == .tiff { tiff[kCGImagePropertyTIFFCompression] = 5 }   // LZW, lossless
        if !tiff.isEmpty { props[kCGImagePropertyTIFFDictionary] = tiff }
        if !exif.isEmpty { props[kCGImagePropertyExifDictionary] = exif }

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, format.typeIdentifier, 1, nil) else {
            throw ExtractionError.encoder("This Mac can't write \(format.name) files.")
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest), data.length > 0 else {
            throw ExtractionError.encoder("Could not write this frame as \(format.name).")
        }
        return data as Data
    }
}

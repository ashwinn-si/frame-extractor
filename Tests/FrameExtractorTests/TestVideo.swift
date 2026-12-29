import AVFoundation
import ImageIO

/// A short clip whose frames start at chosen times. Each frame carries its number as a barcode, so a test can tell which one was saved.
struct TestVideo {
    static let width = 320, height = 176, bits = 8
    let url: URL
    var folder: URL { url.deletingLastPathComponent() }

    /// Many tiny frames with long still stretches, like a screen recording. The last frame ends at 10.06 s.
    static let screenRecording = [0, 3000, 3012, 3024, 6000, 6012].map { CMTime(value: $0, timescale: 600) }
    static let screenRecordingEnd = CMTime(value: 6036, timescale: 600)

    /// - Parameter from: where the edit starts. Anything earlier stays in the file but isn't shown.
    static func make(_ times: [CMTime], end: CMTime, from: CMTime = .zero) async throws -> TestVideo {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FrameExtractorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("clip.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieTimeScale = 90000
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: true, AVVideoAverageBitRateKey: 4_000_000]])
        input.mediaTimeScale = times.last!.timescale
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error! }
        writer.startSession(atSourceTime: from)
        for (i, t) in times.enumerated() {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            guard adaptor.append(barcode(i), withPresentationTime: t) else { throw writer.error! }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        if let e = writer.error { throw e }
        return TestVideo(url: url)
    }

    /// Changes the edit list in place, the way trimming and slow motion do.
    func edit(_ change: (AVMutableMovie) throws -> Void) throws {
        let movie = try AVMutableMovie(url: url, options: nil, error: ())
        try change(movie)
        try movie.writeHeader(to: url, fileType: .mov, options: .addMovieHeaderToDestination)
    }

    func delete() { try? FileManager.default.removeItem(at: folder) }

    private static func barcode(_ number: Int) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let pb = buffer!
        CVPixelBufferLockBaseAddress(pb, []); defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let base = CVPixelBufferGetBaseAddress(pb)!, stride = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<height {
            let row = (base + y * stride).assumingMemoryBound(to: UInt32.self)
            for x in 0..<width { row[x] = number >> (x * bits / width) & 1 == 1 ? 0xFFFF_FFFF : 0xFF00_0000 }
        }
        return pb
    }

    /// The number in the barcode of a saved image.
    static func number(in data: Data) -> Int? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == width, image.height == height,
              let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        c.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let p = c.data!.assumingMemoryBound(to: UInt8.self) + height / 2 * width
        return (0..<bits).reduce(0) { $0 | (p[($1 * 2 + 1) * width / (bits * 2)] > 127 ? 1 << $1 : 0) }
    }
}

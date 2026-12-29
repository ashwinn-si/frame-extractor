import AVFoundation
import CoreVideo
import VideoToolbox

public enum ExtractionError: LocalizedError {
    case noVideo, unsupported(String), decoder(String), encoder(String), notExact, diskFull, cancelled
    public var errorDescription: String? {
        switch self {
        case .noVideo: return "This file has no video track that macOS can read."
        case .unsupported(let s), .decoder(let s), .encoder(let s): return s
        case .notExact: return "A frame failed the pixel check, so it was not saved."
        case .diskFull: return "Your disk is almost full. Extraction stopped; the frames already saved are fine."
        case .cancelled: return "Extraction was cancelled."
        }
    }
}

/// ITU-T H.273 colour code points, copied from the video into each image.
public struct ColorTags: Equatable, Sendable {
    public var primaries = 1, transfer = 1, matrix = 1
    public var fullRange = false
    public var isHDR: Bool { transfer == 16 || transfer == 18 }

    static func read(_ value: (CFString) -> Any?, height: Int, fullRange: Bool) -> ColorTags {
        var t = ColorTags()
        if height < 720 { t.primaries = 6; t.matrix = 6 }
        t.fullRange = fullRange
        if let s = value(kCVImageBufferColorPrimariesKey) as? String {
            let c = Int(CVColorPrimariesGetIntegerCodePointForString(s as CFString)); if c != 2 { t.primaries = c }
        }
        if let s = value(kCVImageBufferTransferFunctionKey) as? String {
            let c = Int(CVTransferFunctionGetIntegerCodePointForString(s as CFString)); if c != 2 { t.transfer = c }
        }
        if let s = value(kCVImageBufferYCbCrMatrixKey) as? String {
            let c = Int(CVYCbCrMatrixGetIntegerCodePointForString(s as CFString)); if c != 2 { t.matrix = c }
        }
        return t
    }
}

/// How the stored picture must be turned for display: mirror left-right first, then rotate clockwise.
public struct Orientation: Equatable, Sendable {
    public var mirrored = false
    public var quarterTurnsCW = 0

    init(mirrored: Bool = false, quarterTurnsCW: Int = 0) { self.mirrored = mirrored; self.quarterTurnsCW = quarterTurnsCW }
    init(_ t: CGAffineTransform) {
        mirrored = t.a * t.d - t.b * t.c < 0
        // Undo the mirror (x -> -x) to leave a pure rotation.
        let a = mirrored ? -t.a : t.a, b = mirrored ? -t.b : t.b
        let turns = Int((atan2(b, a) / (.pi / 2)).rounded())
        quarterTurnsCW = ((turns % 4) + 4) % 4
    }
    public var swapsSides: Bool { quarterTurnsCW % 2 == 1 }
}

public struct VideoInfo: @unchecked Sendable {
    public let url: URL
    public let asset: AVURLAsset
    let track: AVAssetTrack
    public let codecName: String
    public let width: Int, height: Int          // as stored
    public let depth: Int, chroma: Int
    public let color: ColorTags
    public let orientation: Orientation
    public let duration: Double
    public let fps: Double
    public let creationDate: Date?
    public let timeZone: TimeZone
    public let make: String?, model: String?
    /// Which stored part of the track plays when.
    let edits: [AVAssetTrackSegment]
    let hasSampleCursors: Bool
    /// Gaps in the timeline. The reader fills them with a blank picture that isn't in the video.
    let gaps: [Range<Double>]
    func isGap(_ t: Double) -> Bool { gaps.contains { $0.contains(t + 0.0001) } }

    public var displayWidth: Int { orientation.swapsSides ? height : width }
    public var displayHeight: Int { orientation.swapsSides ? width : height }
    public var isMP4: Bool { ["mp4", "m4v"].contains(url.pathExtension.lowercased()) }

    public static func load(_ url: URL) async throws -> VideoInfo {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks: [AVAssetTrack]
        do { tracks = try await asset.loadTracks(withMediaType: .video) } catch {
            throw ExtractionError.decoder("macOS can't open this file as a video. It may be damaged or only partly copied.")
        }
        guard let track = tracks.first else { throw ExtractionError.noVideo }
        let (formats, transform, range, fps) = try await track.load(.formatDescriptions, .preferredTransform, .timeRange, .nominalFrameRate)
        guard let fd = formats.first else { throw ExtractionError.noVideo }
        let dims = CMVideoFormatDescriptionGetDimensions(fd)
        let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] ?? [:]
        let atoms = ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any]
        let full = (ext[kCMFormatDescriptionExtension_FullRangeVideo as String] as? NSNumber)?.boolValue ?? false

        var depth = 8, chroma = 420, name: String
        let fourCC = CMFormatDescriptionGetMediaSubType(fd).fourCC
        switch fourCC {
        case "hvc1", "hev1", "dvh1", "dvhe", "muxa":
            name = "HEVC"
            if let c = atoms?["hvcC"] as? Data, c.count > 18 {
                let b = [UInt8](c); chroma = [400, 420, 422, 444][Int(b[16] & 3)]; depth = 8 + Int(max(b[17] & 7, b[18] & 7))
            }
        case "avc1", "avc3":
            name = "H.264"
            if let c = atoms?["avcC"] as? Data { (depth, chroma) = avcFormat([UInt8](c)) }
        case "apcn", "apch", "apcs", "apco": name = "ProRes 422"; depth = 10; chroma = 422
        case "ap4h", "ap4x": name = "ProRes 4444"; depth = 12; chroma = 444
        case "av01":
            name = "AV1"
            if let c = atoms?["av1C"] as? Data, c.count > 2 {
                let b = c[c.startIndex + 2]; depth = b & 0x40 != 0 ? (b & 0x20 != 0 ? 12 : 10) : 8
                chroma = b & 0x08 == 0 ? 444 : b & 0x04 == 0 ? 422 : 420
            }
        default: name = fourCC.trimmingCharacters(in: .whitespaces)
        }
        guard depth <= 10, chroma != 400 else {
            throw ExtractionError.unsupported("\(name) at \(depth)-bit \(chroma == 400 ? "greyscale" : "\(chroma)") can't be extracted without loss, so this app won't open it.")
        }

        var date: Date?, tz = TimeZone.current, make: String?, model: String?
        for item in (try? await asset.load(.metadata)) ?? [] {
            switch item.identifier {
            case .quickTimeMetadataCreationDate:
                if let s = try? await item.load(.stringValue) {
                    date = ISO8601DateFormatter().date(from: s) ?? parseDate(s); tz = zone(in: s) ?? tz
                }
            case .quickTimeMetadataMake: make = try? await item.load(.stringValue)
            case .quickTimeMetadataModel: model = try? await item.load(.stringValue)
            default: break
            }
        }
        if date == nil, let item = try? await asset.load(.creationDate) {
            date = try? await item.load(.dateValue)
        }
        // Files without a real clock store the 1904 epoch.
        if let d = date, d.timeIntervalSince1970 < 0 { date = nil }

        let edits = (try? await track.load(.segments)) ?? []
        let gaps = edits.filter(\.isEmpty).compactMap { seg -> Range<Double>? in
            let r = seg.timeMapping.target
            return r.duration.seconds > 0 ? r.start.seconds..<r.end.seconds : nil
        }

        return VideoInfo(url: url, asset: asset, track: track, codecName: name,
                         width: Int(dims.width), height: Int(dims.height), depth: depth, chroma: chroma,
                         color: .read({ ext[$0 as String] }, height: min(Int(dims.width), Int(dims.height)), fullRange: full),
                         orientation: Orientation(transform), duration: range.duration.seconds, fps: Double(fps),
                         creationDate: date, timeZone: tz, make: make, model: model,
                         edits: edits, hasSampleCursors: (try? await track.load(.canProvideSampleCursors)) ?? false, gaps: gaps)
    }

    private static func parseDate(_ s: String) -> Date? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        return f.date(from: s)
    }
    private static func zone(in s: String) -> TimeZone? {
        if s.hasSuffix("Z") { return TimeZone(secondsFromGMT: 0) }
        guard let m = s.range(of: #"[+-]\d\d:?\d\d$"#, options: .regularExpression) else { return nil }
        let t = s[m].replacingOccurrences(of: ":", with: "")
        guard let h = Int(t.dropFirst().prefix(2)), let mi = Int(t.suffix(2)) else { return nil }
        return TimeZone(secondsFromGMT: (t.hasPrefix("-") ? -1 : 1) * (h * 3600 + mi * 60))
    }

    /// High profiles append chroma format and bit depth after the parameter sets.
    private static func avcFormat(_ b: [UInt8]) -> (Int, Int) {
        guard b.count > 6, ![66, 77, 88].contains(b[1]) else { return (8, 420) }
        var i = 5
        for mask in [UInt8(0x1F), 0xFF] {
            guard i < b.count else { return (8, 420) }
            let n = Int(b[i] & mask); i += 1
            for _ in 0..<n { guard i + 1 < b.count else { return (8, 420) }; i += 2 + Int(b[i]) << 8 + Int(b[i + 1]) }
        }
        guard i + 2 < b.count else { return (8, 420) }
        return (8 + Int(max(b[i + 1] & 7, b[i + 2] & 7)), [400, 420, 422, 444][Int(b[i] & 3)])
    }

    /// The decoder's own layout for this video, so CoreVideo never converts or scales anything.
    var nativePixelFormat: OSType {
        switch (depth, chroma, color.fullRange) {
        case (8, 420, false): return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case (8, 420, true): return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case (8, 422, false): return kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange
        case (8, 422, true): return kCVPixelFormatType_422YpCbCr8BiPlanarFullRange
        case (8, _, false): return kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
        case (8, _, true): return kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
        case (_, 420, false): return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case (_, 420, true): return kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        case (_, 422, false): return kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        case (_, 422, true): return kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
        case (_, _, false): return kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
        case (_, _, true): return kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
        }
    }
}

extension FourCharCode {
    var fourCC: String { String(bytes: [24, 16, 8, 0].map { UInt8(self >> $0 & 255) }, encoding: .ascii) ?? "????" }
}

import AVFoundation

public enum FrameSelection: Equatable, Sendable {
    case every                 // all frames
    case nth(Int)              // 1 of every n frames
    case interval(Double)      // 1 frame per this many seconds
    case times([Double])       // hand-picked frames
}

public struct ExtractionJob: Sendable {
    public var info: VideoInfo
    public var folder: URL
    public var format: OutputFormat
    public var selection: FrameSelection
    public var range: ClosedRange<Double>?
    public init(info: VideoInfo, folder: URL, format: OutputFormat, selection: FrameSelection = .every, range: ClosedRange<Double>? = nil) {
        self.info = info; self.folder = folder; self.format = format; self.selection = selection; self.range = range
    }
    public var estimatedFrames: Int {
        let d = range.map { $0.upperBound - $0.lowerBound } ?? info.duration
        // A part of a frame still shows that frame. The small margin absorbs rounding in the duration.
        let all = max(1, Int((d * info.fps - 0.01).rounded(.up)))
        switch selection {
        case .times(let t): return t.count
        case .every: return all
        case .nth(let n): return (all + max(1, n) - 1) / max(1, n)
        case .interval(let s): return min(all, max(1, Int((d / max(s, 0.001)).rounded(.up))))
        }
    }
}

public final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock(); private var on = false
    public init() {}
    public func cancel() { lock.withLock { on = true } }
    public var isCancelled: Bool { lock.withLock { on } }
}

public enum Extractor {
    /// Extracts frames into `job.folder` (which must exist). Blocks; call it off the main thread.
    @discardableResult
    public static func run(_ job: ExtractionJob, cancel: CancelFlag = CancelFlag(),
                           progress: @escaping @Sendable (_ saved: Int, _ bytes: Int64) -> Void = { _, _ in }) throws -> Int {
        let info = job.info, format = job.format.resolved(for: info)
        if case .times(let times) = job.selection {
            return try runPicked(times, job, format, cancel, progress)
        }
        let (reader, output) = try makeReader(info, range: job.range)
        defer { reader.cancelReading() }

        // Each worker holds a frame plus encoder buffers, so very large frames get fewer workers.
        let pixels = info.width * info.height
        let workers = max(2, min(ProcessInfo.processInfo.activeProcessorCount, 120_000_000 / max(pixels, 1)))
        let slots = DispatchSemaphore(value: workers), group = DispatchGroup()
        let queue = DispatchQueue(label: "encode", qos: .userInitiated, attributes: .concurrent)
        let state = RunState()
        let base = info.url.deletingPathExtension().lastPathComponent

        var index = 0, nextTime = job.range?.lowerBound ?? 0
        var more = true
        while more, !cancel.isCancelled, state.error == nil {
            try autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { more = false; return }
                guard let pb = CMSampleBufferGetImageBuffer(sample) else { return }
                let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                if info.isGap(t) { return }
                index += 1
                switch job.selection {
                case .every, .times: break
                case .nth(let n): if (index - 1) % max(1, n) != 0 { return }
                case .interval(let s):
                    if t < nextTime - 0.0005 { return }
                    while nextTime <= t + 0.0005 { nextTime += max(s, 0.001) }
                }
                if index % 16 == 1, freeSpace(job.folder) < 1_000_000_000 { state.fail(ExtractionError.diskFull); return }
                slots.wait()
                let raw: RawFrame
                do { raw = try RawFrame(pb, info: info) } catch { slots.signal(); throw error }
                // The reader gives a frame that began before the range the time of the range instead.
                let start = index == 1 && job.range != nil ? info.storedFrame(at: t)?.start ?? t : t
                let name = String(format: "%@_%06d_%@", base, index, stamp(start))
                queue.async(group: group) {
                    defer { slots.signal() }
                    guard state.error == nil, !cancel.isCancelled else { return }
                    autoreleasepool {
                        do {
                            let data = try FrameEncoder.encode(raw, time: start, info: info, format: format)
                            try write(data, name, format, job.folder)
                            let (n, b) = state.add(data.count)
                            progress(n, b)
                        } catch { state.fail(error) }
                    }
                }
            }
        }
        group.wait()
        if let e = state.error { throw e }
        if cancel.isCancelled { throw ExtractionError.cancelled }
        if reader.status == .failed {
            throw ExtractionError.decoder("The video could not be read to the end: \(reader.error?.localizedDescription ?? "unknown error")")
        }
        return state.count
    }

    private static func runPicked(_ times: [Double], _ job: ExtractionJob, _ format: OutputFormat, _ cancel: CancelFlag,
                                  _ progress: @escaping @Sendable (Int, Int64) -> Void) throws -> Int {
        let state = RunState(), base = job.info.url.deletingPathExtension().lastPathComponent
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 4; queue.qualityOfService = .userInitiated
        for time in times.sorted() {
            queue.addOperation {
                guard state.error == nil, !cancel.isCancelled else { return }
                autoreleasepool {
                    do {
                        guard freeSpace(job.folder) > 1_000_000_000 else { throw ExtractionError.diskFull }
                        let r = try frame(at: time, info: job.info, format: format)
                        try write(r.data, "\(base)_\(stamp(r.time))", format, job.folder)
                        let (n, b) = state.add(r.data.count)
                        progress(n, b)
                    } catch { state.fail(error) }
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        if let e = state.error { throw e }
        if cancel.isCancelled { throw ExtractionError.cancelled }
        return state.count
    }

    /// Saves without ever replacing a file: adds " 2", " 3"… if the name is taken.
    private static func write(_ data: Data, _ name: String, _ format: OutputFormat, _ folder: URL) throws {
        var n = 1
        while true {
            let url = folder.appendingPathComponent("\(name)\(n == 1 ? "" : " \(n)").\(format.fileExtension)")
            do { return try data.write(to: url, options: .withoutOverwriting) }
            catch CocoaError.fileWriteFileExists { n += 1 }
            catch { try? FileManager.default.removeItem(at: url); throw error }
        }
    }

    /// The single frame showing at `time`, encoded in memory. Also used to estimate output size.
    public static func frame(at time: Double, info: VideoInfo, format: OutputFormat) throws -> (data: Data, time: Double) {
        let wanted = max(0, time)
        let (reader, output) = try makeReader(info, range: max(0, wanted - 1)...(wanted + 1))
        defer { reader.cancelReading() }
        var best: (CVPixelBuffer, Double)?
        while let s = output.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(s) else { continue }
            let t = CMSampleBufferGetPresentationTimeStamp(s).seconds
            if info.isGap(t) { continue }
            if best != nil, t > wanted + 0.0005 { break }
            best = (pb, t)
        }
        guard let (pb, readerTime) = best else { throw ExtractionError.decoder("No frame was found at this position.") }
        // The reader gives a frame that began before its range the time of the range instead.
        let t = info.storedFrame(at: readerTime)?.start ?? readerTime
        let raw = try RawFrame(pb, info: info)
        return (try FrameEncoder.encode(raw, time: t, info: info, format: format.resolved(for: info)), t)
    }

    public static func stamp(_ t: Double) -> String {
        let ms = Int((max(0, t) * 1000).rounded())
        return String(format: "%02dm%02d.%03ds", ms / 60000, ms / 1000 % 60, ms % 1000)
    }

    public static func freeSpace(_ url: URL) -> Int64 {
        let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // External drives report 0 for "important usage".
        if let n = v?.volumeAvailableCapacityForImportantUsage, n > 0 { return n }
        return v?.volumeAvailableCapacity.map(Int64.init) ?? .max
    }

    private static func makeReader(_ info: VideoInfo, range: ClosedRange<Double>?) throws -> (AVAssetReader, AVAssetReaderTrackOutput) {
        let reader = try AVAssetReader(asset: info.asset)
        let output = AVAssetReaderTrackOutput(track: info.track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: info.nativePixelFormat])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ExtractionError.decoder("macOS can't decode this video.") }
        reader.add(output)
        if let r = range {
            reader.timeRange = CMTimeRange(start: CMTime(seconds: r.lowerBound, preferredTimescale: 90000),
                                           end: CMTime(seconds: r.upperBound, preferredTimescale: 90000))
        }
        guard reader.startReading() else {
            throw ExtractionError.decoder("macOS can't decode this video: \(reader.error?.localizedDescription ?? "unknown error")")
        }
        return (reader, output)
    }
}

private final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private var saved = 0, bytes: Int64 = 0, failure: Error?
    var error: Error? { lock.withLock { failure } }
    var count: Int { lock.withLock { saved } }
    func fail(_ e: Error) { lock.withLock { if failure == nil { failure = e } } }
    func add(_ n: Int) -> (Int, Int64) { lock.withLock { saved += 1; bytes += Int64(n); return (saved, bytes) } }
}

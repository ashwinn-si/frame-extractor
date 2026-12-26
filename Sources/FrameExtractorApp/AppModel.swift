import AVFoundation
import AppKit
import FrameEngine
import Observation
import UniformTypeIdentifiers

enum FrameMode: String, CaseIterable, Identifiable {
    case picked = "Selected", every = "All", interval = "Interval"
    var id: String { rawValue }
}

enum IntervalUnit: String, CaseIterable, Identifiable {
    case seconds, frames
    var id: String { rawValue }
}

struct PickedFrame: Identifiable, Equatable {
    let id = UUID()
    let time: Double
    var thumbnail: NSImage?
}

@MainActor @Observable
final class AppModel {
    enum Phase: Equatable {
        case idle
        case running(done: Int, total: Int)
        case finished(count: Int, bytes: Int64, folder: URL)
    }

    private(set) var info: VideoInfo?
    private(set) var isLoading = false
    private(set) var phase: Phase = .idle
    private(set) var frameBytes: Int?          // measured size of one frame in the chosen format
    private(set) var picks: [PickedFrame] = []
    private(set) var now = 0.0
    var errorText: String?

    var format: OutputFormat = OutputFormat(rawValue: UserDefaults.standard.string(forKey: "format") ?? "") ?? .auto {
        didSet { if format != oldValue { UserDefaults.standard.set(format.rawValue, forKey: "format"); phase = .idle; measure() } }
    }
    var mode: FrameMode = .picked { didSet { if mode != oldValue { phase = .idle } } }
    var every = 1.0
    var unit: IntervalUnit = .seconds
    var start: Double?
    var end: Double?
    /// The default folder. Each video gets one folder of its own inside it.
    var folder: URL = UserDefaults.standard.string(forKey: "folder").map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("Extracted Frames") {
        didSet { UserDefaults.standard.set(folder.path, forKey: "folder") }
    }

    let player = AVPlayer()
    private var cancelFlag = CancelFlag()
    private var measureTask: Task<Void, Never>?
    private var thumbnailer: AVAssetImageGenerator?

    init() {
        player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { if t.seconds.isFinite { self?.now = max(0, t.seconds) } }
        }
    }

    var isRunning: Bool { if case .running = phase { return true }; return false }
    var resolved: OutputFormat? { info.map { format.resolved(for: $0) } }
    var hasRange: Bool { start != nil || end != nil }
    var canExport: Bool { info != nil && !isRunning && (mode != .picked || !picks.isEmpty) }

    private var selection: FrameSelection {
        switch mode {
        case .picked: return .times(picks.map(\.time))
        case .every: return .every
        case .interval: return unit == .frames ? .nth(max(1, Int(every))) : .interval(max(0.01, every))
        }
    }
    private var range: ClosedRange<Double>? {
        guard let info, hasRange, mode != .picked else { return nil }
        let s = start ?? 0, e = end ?? info.duration
        return s < e ? s...e : nil
    }
    private var job: ExtractionJob? {
        info.map { ExtractionJob(info: $0, folder: videoFolder, format: format, selection: selection, range: range) }
    }
    private var videoFolder: URL {
        folder.appendingPathComponent(info?.url.deletingPathExtension().lastPathComponent ?? "Video")
    }
    var estimatedFrames: Int { job?.estimatedFrames ?? 0 }
    var estimatedBytes: Int64? { frameBytes.map { Int64($0) * Int64(estimatedFrames) } }
    var freeBytes: Int64 {
        var u = folder
        while !FileManager.default.fileExists(atPath: u.path), u.path != "/" { u.deleteLastPathComponent() }
        return Extractor.freeSpace(u)
    }

    // MARK: Opening

    func chooseVideo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie]
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    func open(_ url: URL) {
        guard !isRunning else { return }
        isLoading = true
        Task {
            defer { isLoading = false }
            do {
                let new = try await VideoInfo.load(url)
                info = new; start = nil; end = nil; picks = []; now = 0; phase = .idle
                let g = AVAssetImageGenerator(asset: new.asset)
                g.appliesPreferredTrackTransform = true; g.maximumSize = CGSize(width: 320, height: 320)
                g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
                thumbnailer = g
                player.replaceCurrentItem(with: AVPlayerItem(asset: new.asset))
                measure()
            } catch { errorText = error.localizedDescription }
        }
    }

    func drop(_ providers: [NSItemProvider]) -> Bool {
        guard !isRunning, let p = providers.first else { return false }
        if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                Task { @MainActor in if let url { self.open(url) } }
            }
            return true
        }
        // Photos hands over a temporary file that disappears afterwards, so keep a copy.
        p.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, error in
            var copy: URL?
            if let url {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let to = dir.appendingPathComponent(url.lastPathComponent)
                if (try? FileManager.default.copyItem(at: url, to: to)) != nil { copy = to }
            }
            let message = error?.localizedDescription ?? "That item could not be opened as a video."
            Task { @MainActor [copy] in if let copy { self.open(copy) } else { self.errorText = message } }
        }
        return true
    }

    // MARK: Player

    func step(_ n: Int) { player.pause(); player.currentItem?.step(byCount: n) }
    func seek(_ t: Double) {
        player.pause()
        player.seek(to: CMTime(seconds: t, preferredTimescale: 90000), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: Picked frames

    func addFrame() {
        guard let info, !isRunning else { return }
        player.pause()
        let t = max(0, player.currentTime().seconds), frame = 1 / max(info.fps, 1)
        mode = .picked; phase = .idle
        guard !picks.contains(where: { abs($0.time - t) < frame / 2 }) else { return }
        let pick = PickedFrame(time: t)
        picks.append(pick); picks.sort { $0.time < $1.time }
        guard let g = thumbnailer else { return }
        Task {
            guard let image = try? await g.image(at: CMTime(seconds: t, preferredTimescale: 90000)).image else { return }
            if let i = picks.firstIndex(where: { $0.id == pick.id }) { picks[i].thumbnail = NSImage(cgImage: image, size: .zero) }
        }
    }
    func remove(_ pick: PickedFrame) { picks.removeAll { $0.id == pick.id } }
    func removeAll() { picks = [] }

    // MARK: Part of video

    func markStart() { start = now; if let e = end, e <= now { end = nil } }
    func markEnd() { end = now; if let s = start, s >= now { start = nil } }
    func clearRange() { start = nil; end = nil }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url { folder = url }
    }

    // MARK: Extracting

    /// Encodes one real frame from the middle of the video, so the size estimate is honest.
    private func measure() {
        measureTask?.cancel(); frameBytes = nil
        guard let info else { return }
        let format = format
        measureTask = Task {
            let n = await Task.detached(priority: .utility) {
                try? Extractor.frame(at: info.duration / 2, info: info, format: format).data.count
            }.value
            if !Task.isCancelled { frameBytes = n }
        }
    }

    func extract() {
        guard let job, canExport else { return }
        player.pause()
        cancelFlag = CancelFlag()
        let flag = cancelFlag, total = job.estimatedFrames
        let out = job.folder
        phase = .running(done: 0, total: total)
        let tally = Tally()
        Task {
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Extracting frames")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            do {
                let count = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Int, Error>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        c.resume(with: Result {
                            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
                            return try Extractor.run(job, cancel: flag) { n, bytes in
                                guard tally.update(n, bytes) else { return }
                                Task { @MainActor in
                                    if case .running(let d, let t) = self.phase, n > d, !flag.isCancelled { self.phase = .running(done: n, total: max(t, n)) }
                                }
                            }
                        })
                    }
                }
                phase = .finished(count: count, bytes: tally.bytes, folder: out)
            } catch ExtractionError.cancelled {
                phase = tally.count > 0 ? .finished(count: tally.count, bytes: tally.bytes, folder: out) : .idle
                Self.removeIfEmpty(out)
            } catch {
                phase = tally.count > 0 ? .finished(count: tally.count, bytes: tally.bytes, folder: out) : .idle
                Self.removeIfEmpty(out)
                errorText = error.localizedDescription
            }
        }
    }

    func cancel() { cancelFlag.cancel() }

    /// rmdir only succeeds on an empty folder, so saved frames can never be removed here.
    private static func removeIfEmpty(_ url: URL) { rmdir(url.path) }
}

/// Latest progress, thinned out so the interface isn't redrawn hundreds of times a second.
private final class Tally: @unchecked Sendable {
    private let lock = NSLock(); private var n = 0, b: Int64 = 0, last = Date.distantPast
    var count: Int { lock.withLock { n } }
    var bytes: Int64 { lock.withLock { b } }
    func update(_ count: Int, _ bytes: Int64) -> Bool {
        lock.withLock {
            n = max(n, count); b = max(b, bytes)
            guard Date().timeIntervalSince(last) > 0.1 else { return false }
            last = Date(); return true
        }
    }
}

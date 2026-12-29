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
    let span: FrameSpan
    var time: Double { span.start }
}

struct Problem: Equatable {
    let title: String, message: String
}

@MainActor @Observable
final class AppModel {
    enum Phase: Equatable {
        case idle
        case running(done: Int, total: Int)
        /// `count` is lower than `total` when the export was stopped or failed part-way.
        case finished(count: Int, total: Int, bytes: Int64, folder: URL)
    }

    private(set) var info: VideoInfo?
    private(set) var isLoading = false
    private(set) var phase: Phase = .idle
    private(set) var frameBytes: Int?          // measured size of one frame in the chosen format
    private(set) var picks: [PickedFrame] = []
    private(set) var thumbnails: [UUID: NSImage] = [:]
    private(set) var recents: [URL] = NSDocumentController.shared.recentDocumentURLs
    private(set) var now = 0.0
    var problem: Problem?
    @ObservationIgnored weak var undoManager: UndoManager?

    var format: OutputFormat = OutputFormat(rawValue: UserDefaults.standard.string(forKey: "format") ?? "") ?? .auto {
        didSet { if format != oldValue { UserDefaults.standard.set(format.rawValue, forKey: "format"); clearResult(); measure() } }
    }
    var mode: FrameMode = .picked { didSet { if mode != oldValue { clearResult() } } }
    var every = 1.0 { didSet { if every != oldValue { clearResult() } } }
    var unit: IntervalUnit = .seconds { didSet { if unit != oldValue { clearResult() } } }
    private(set) var start: Double? { didSet { if start != oldValue { clearResult() } } }
    private(set) var end: Double? { didSet { if end != oldValue { clearResult() } } }
    /// The default folder. Each video gets one folder of its own inside it.
    var folder: URL = UserDefaults.standard.string(forKey: "folder").map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("Extracted Frames") {
        didSet { UserDefaults.standard.set(folder.path, forKey: "folder") }
    }

    let player = AVPlayer()
    private var cancelFlag = CancelFlag()
    private var openTask: Task<Void, Never>?
    private var savedPicks: [URL: [PickedFrame]] = [:]   // so reopening a video brings its frames back
    private var whenStopped: (() -> Void)?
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
    var canExport: Bool { info != nil && !isRunning && !isLoading && (mode != .picked || !picks.isEmpty) && intervalProblem == nil }
    var intervalProblem: String? {
        guard mode == .interval else { return nil }
        if unit == .frames { return every >= 1 && every <= 1_000_000 && every == every.rounded() ? nil : "Enter a whole number, 1 or more." }
        return every > 0 ? nil : "Enter a number above 0."
    }
    var exportedFolder: URL? { if case .finished(_, _, _, let folder) = phase { return folder }; return nil }
    /// The earlier result no longer describes what Export would do.
    private func clearResult() { if !isRunning { phase = .idle } }

    private var selection: FrameSelection {
        switch mode {
        case .picked: return .times(picks.map(\.time))
        case .every: return .every
        case .interval: return unit == .frames ? .nth(max(1, Int(every))) : .interval(max(0.01, every))
        }
    }
    private var range: ClosedRange<Double>? {
        guard let info, hasRange, mode != .picked else { return nil }
        // The reader stops just before the end time, so step past it to include the frame at End.
        // Start just inside the frame at Start, or rounding could let in the frame before it.
        let s = start.map { $0 + FrameSpan.tolerance } ?? 0, e = end.map { $0 + 0.001 } ?? info.duration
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

    /// `temporary` marks a copy handed over by Photos, which is no use in Open Recent.
    func open(_ url: URL, temporary: Bool = false) {
        guard !isRunning else {
            problem = Problem(title: "Can’t Open “\(url.lastPathComponent)” Yet",
                              message: "Frames are being exported. Stop the export or wait for it to finish, then open this video.")
            return
        }
        openTask?.cancel()
        isLoading = true
        openTask = Task {
            do {
                let new = try await VideoInfo.load(url)
                guard !Task.isCancelled else { return }
                if let old = info { savedPicks[old.url] = picks }
                undoManager?.removeAllActions(withTarget: self)
                info = new; start = nil; end = nil; picks = savedPicks[new.url] ?? []; now = 0; phase = .idle
                let g = AVAssetImageGenerator(asset: new.asset)
                g.appliesPreferredTrackTransform = true; g.maximumSize = CGSize(width: 320, height: 320)
                g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
                thumbnailer = g
                player.replaceCurrentItem(with: AVPlayerItem(asset: new.asset))
                if !temporary { NSDocumentController.shared.noteNewRecentDocumentURL(url); recents = NSDocumentController.shared.recentDocumentURLs }
                measure()
            } catch {
                guard !Task.isCancelled else { return }
                problem = Problem(title: "Couldn’t Open “\(url.lastPathComponent)”", message: error.localizedDescription)
            }
            isLoading = false
        }
    }

    func clearRecents() { NSDocumentController.shared.clearRecentDocuments(nil); recents = [] }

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
            Task { @MainActor [copy] in if let copy { self.open(copy, temporary: true) } else { self.problem = Problem(title: "Couldn’t Open the Dropped Item", message: message) } }
        }
        return true
    }

    // MARK: Player

    private var shownFrame: FrameSpan? { info?.frame(at: player.currentTime().seconds) }

    func togglePlay() { if player.rate == 0 { player.play() } else { player.pause() } }
    func step(_ n: Int) { player.pause(); player.currentItem?.step(byCount: n) }
    func seek(_ t: Double) {
        player.pause()
        player.seek(to: CMTime(seconds: t, preferredTimescale: 90000), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: Picked frames

    func addFrame() {
        guard !isRunning else { return }
        player.pause()
        guard let span = shownFrame else { return }
        mode = .picked
        guard !picks.contains(where: { $0.span.contains(span.start) }) else { return }
        let pick = PickedFrame(span: span)
        setPicks((picks + [pick]).sorted { $0.time < $1.time }, "Add Frame")
        guard let g = thumbnailer else { return }
        Task {
            guard let image = try? await g.image(at: CMTime(seconds: span.seekTime, preferredTimescale: 90000)).image else { return }
            thumbnails[pick.id] = NSImage(cgImage: image, size: .zero)
        }
    }
    /// The selected frame that the player is showing, if any.
    var currentPick: PickedFrame? {
        guard mode == .picked, let info else { return nil }
        // At the very end the player reports the video's length, but still shows the last frame.
        let t = min(now, info.duration - 2 * FrameSpan.tolerance)
        return picks.first { $0.span.contains(t) }
    }
    func remove(_ pick: PickedFrame) { setPicks(picks.filter { $0.id != pick.id }, "Remove Frame") }
    func removeAll() { setPicks([], "Remove All Frames") }

    private func setPicks(_ new: [PickedFrame], _ action: String) {
        guard !isRunning else { return }
        let old = picks
        undoManager?.registerUndo(withTarget: self) { model in MainActor.assumeIsolated { model.setPicks(old, action) } }
        undoManager?.setActionName(action)
        mode = .picked; picks = new; clearResult()
    }

    // MARK: Part of video

    func markStart() { guard let t = shownFrame?.start else { return }; start = t; if let e = end, e < t { end = nil } }
    func markEnd() { guard let t = shownFrame?.start else { return }; end = t; if let s = start, s > t { start = nil } }
    func clearRange() { start = nil; end = nil }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "Choose"
        guard let window = NSApp.mainWindow else { return }
        panel.beginSheetModal(for: window) { [weak self] in if $0 == .OK, let url = panel.url { self?.folder = url } }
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
        problem = nil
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
                phase = .finished(count: count, total: count, bytes: tally.bytes, folder: out)
            } catch {
                let saved = tally.count
                phase = saved > 0 ? .finished(count: saved, total: max(total, saved), bytes: tally.bytes, folder: out) : .idle
                Self.removeIfEmpty(out)
                if case ExtractionError.cancelled = error {} else {
                    problem = Problem(title: saved > 0 ? "The Export Stopped Early" : "Couldn’t Export Frames", message: error.localizedDescription)
                }
            }
            whenStopped?(); whenStopped = nil
        }
    }

    func cancel() { cancelFlag.cancel() }
    func showExport() { if let exportedFolder { NSWorkspace.shared.open(exportedFolder) } }
    /// Stops the export, then calls back once the frames being written are complete.
    func stop(then done: @escaping () -> Void) {
        guard isRunning else { return done() }
        whenStopped = done; cancel()
    }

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

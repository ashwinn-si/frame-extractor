import AVFoundation

/// The stretch of the video during which one frame is on screen, in seconds.
public struct FrameSpan: Equatable, Sendable {
    public let start: Double, end: Double
    /// Times get rounded on their way through the player, so one this close to a frame's start belongs to that frame.
    public static let tolerance = 0.0005
    /// A time that is safely inside the frame, for seeking to it.
    public var seekTime: Double { start + min(Self.tolerance, (end - start) / 2) }
    public func contains(_ t: Double) -> Bool { t >= start - Self.tolerance && t < end - Self.tolerance }
}

extension VideoInfo {
    /// The frame on screen at `time`. Frames can last any length of time, so this looks it up in the file.
    /// Past the end it is the last frame.
    public func frame(at time: Double) -> FrameSpan {
        if let span = storedFrame(at: time) { return span }
        // No such information in this file: assume evenly spaced frames.
        let length = 1 / max(fps, 1), start = min(max(0, time), max(0, duration - length))
        return FrameSpan(start: start, end: start + length)
    }

    /// Nil inside a gap, or when macOS can't look up single frames in this file.
    func storedFrame(at time: Double) -> FrameSpan? {
        guard hasSampleCursors, time.isFinite else { return nil }
        let t = CMTime(seconds: max(0, time) + FrameSpan.tolerance, preferredTimescale: 1_000_000)
        // Trimmed, joined or slowed-down videos show the stored frames at other times than the file gives them.
        guard let edit = edits.last(where: { $0.timeMapping.target.start <= t }), !edit.isEmpty else { return nil }
        let shown = edit.timeMapping.target, stored = edit.timeMapping.source
        guard shown.duration > .zero, stored.duration > .zero else { return nil }
        let inside = min(t, shown.end - CMTime(value: 1, timescale: 1_000_000))
        let wanted = CMTimeMapTimeFromRangeToRange(inside, fromRange: shown, toRange: stored)
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: wanted) else { return nil }
        func onTimeline(_ t: CMTime) -> CMTime { CMTimeMapTimeFromRangeToRange(t, fromRange: stored, toRange: shown) }
        let start = max(shown.start, onTimeline(cursor.presentationTimeStamp))
        var end = shown.end
        if cursor.stepInPresentationOrder(byCount: 1) == 1 { end = min(end, onTimeline(cursor.presentationTimeStamp)) }
        guard start <= inside, inside < end else { return nil }
        return FrameSpan(start: start.seconds, end: end.seconds)
    }
}

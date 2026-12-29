import AVFoundation
import FrameEngine
import Testing

extension FrameExtractorTests {
    @Suite struct FrameSpanTests {
        /// Checks every frame against what a full export of the video finds, picture and time.
        private func check(_ video: TestVideo, frames expected: [(number: Int, start: Double)], end: Double) async throws {
            let info = try await VideoInfo.load(video.url)
            for (i, f) in expected.enumerated() {
                let next = i + 1 < expected.count ? expected[i + 1].start : end
                for t in [f.start, (f.start + next) / 2, next - 0.001] {
                    let span = info.frame(at: t)
                    #expect(abs(span.start - f.start) < 0.0001 && abs(span.end - next) < 0.0001, "asked \(t), got \(span)")
                    let saved = try Extractor.frame(at: span.start, info: info, format: .png8)
                    #expect(TestVideo.number(in: saved.data) == f.number, "asked \(t)")
                    #expect(abs(saved.time - f.start) < 0.0001, "asked \(t), saved as \(saved.time)")
                }
            }
            try Extractor.run(ExtractionJob(info: info, folder: video.folder, format: .png8))
            let files = try FileManager.default.contentsOfDirectory(at: video.folder, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "png" }.sorted { $0.path < $1.path }
            let numbers = try files.map { TestVideo.number(in: try Data(contentsOf: $0)) }
            #expect(numbers == expected.map(\.number))
        }

        @Test func unevenFrames() async throws {
            let video = try await TestVideo.make(TestVideo.screenRecording, end: TestVideo.screenRecordingEnd); defer { video.delete() }
            try await check(video, frames: TestVideo.screenRecording.enumerated().map { ($0, $1.seconds) }, end: 10.06)
            let info = try await VideoInfo.load(video.url)
            #expect(info.frame(at: 10.06) == info.frame(at: 10.03) && info.frame(at: 99) == info.frame(at: 10.03))
        }

        @Test func evenFrames() async throws {
            let video = try await TestVideo.make((0..<20).map { CMTime(value: $0 * 1001, timescale: 24000) }, end: CMTime(value: 20 * 1001, timescale: 24000))
            defer { video.delete() }
            try await check(video, frames: (0..<20).map { ($0, Double($0) * 1001 / 24000) }, end: 20 * 1001 / 24000)
        }

        /// The trim starts part-way through frame 3, so frames 0 to 2 are in the file but never shown.
        @Test func trimmedStart() async throws {
            let video = try await TestVideo.make((0..<12).map { CMTime(value: $0 * 60, timescale: 600) }, end: CMTime(value: 720, timescale: 600),
                                                 from: CMTime(value: 210, timescale: 600))
            defer { video.delete() }
            try await check(video, frames: (3..<12).map { ($0, max(0, Double($0) * 0.1 - 0.35)) }, end: 0.85)
        }

        /// Half a second of nothing between frames 5 and 6.
        @Test func gapInTheMiddle() async throws {
            let video = try await TestVideo.make((0..<12).map { CMTime(value: $0 * 60, timescale: 600) }, end: CMTime(value: 720, timescale: 600))
            defer { video.delete() }
            try video.edit { $0.insertEmptyTimeRange(CMTimeRange(start: CMTime(value: 360, timescale: 600), duration: CMTime(value: 300, timescale: 600))) }
            let info = try await VideoInfo.load(video.url)
            for i in 0..<12 {
                let start = Double(i) * 0.1 + (i < 6 ? 0 : 0.5), span = info.frame(at: start + 0.05)
                #expect(abs(span.start - start) < 0.0001 && abs(span.end - start - 0.1) < 0.0001, "frame \(i): \(span)")
                let saved = try Extractor.frame(at: span.start, info: info, format: .png8)
                #expect(TestVideo.number(in: saved.data) == i)
            }
        }

        @Test func slowMotion() async throws {
            let video = try await TestVideo.make((0..<12).map { CMTime(value: $0 * 60, timescale: 600) }, end: CMTime(value: 720, timescale: 600))
            defer { video.delete() }
            // 0.4 to 0.8 s plays at a quarter of the speed.
            try video.edit { $0.scale(CMTimeRange(start: CMTime(value: 240, timescale: 600), duration: CMTime(value: 240, timescale: 600)),
                                               toDuration: CMTime(value: 960, timescale: 600)) }
            let starts = [0, 0.1, 0.2, 0.3, 0.4, 0.8, 1.2, 1.6, 2, 2.1, 2.2, 2.3]
            try await check(video, frames: starts.enumerated().map { ($0, $1) }, end: 2.4)
        }
    }
}

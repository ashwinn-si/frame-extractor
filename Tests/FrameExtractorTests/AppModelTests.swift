import AVFoundation
import FrameEngine
import Testing
@testable import FrameExtractorApp

extension FrameExtractorTests {
    @MainActor @Suite struct AppModelTests {
        private func open(_ video: TestVideo) async throws -> AppModel {
            let model = AppModel()
            model.open(video.url, temporary: true)
            while model.isLoading { try await Task.sleep(for: .milliseconds(5)) }
            try #require(model.info != nil, "\(model.problem?.message ?? "")")
            while model.player.currentItem?.status == .unknown { try await Task.sleep(for: .milliseconds(5)) }
            return model
        }
        private func show(_ t: CMTime, in model: AppModel) async {
            _ = await model.player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        /// The barcode of the frame the engine saves for each selected frame.
        private func saved(_ model: AppModel) throws -> [Int?] {
            let info = try #require(model.info)
            return try model.picks.map { TestVideo.number(in: try Extractor.frame(at: $0.time, info: info, format: .png8).data) }
        }

        @Test func everyFrameOfAScreenRecordingCanBeSelected() async throws {
            let video = try await TestVideo.make(TestVideo.screenRecording, end: TestVideo.screenRecordingEnd); defer { video.delete() }
            let model = try await open(video)
            for t in TestVideo.screenRecording { await show(t, in: model); model.addFrame() }
            let numbers = try saved(model)
            #expect(numbers == [0, 1, 2, 3, 4, 5])
        }

        @Test func aFrameIsSelectedOnlyOnce() async throws {
            let video = try await TestVideo.make(TestVideo.screenRecording, end: TestVideo.screenRecordingEnd); defer { video.delete() }
            let model = try await open(video)
            for t in [0.0, 1, 3, 4.9] { await show(CMTime(seconds: t, preferredTimescale: 600), in: model); model.addFrame() }
            #expect(model.picks.map(\.time) == [0])
        }

        @Test func theEndOfTheVideoSelectsTheLastFrame() async throws {
            let video = try await TestVideo.make(TestVideo.screenRecording, end: TestVideo.screenRecordingEnd); defer { video.delete() }
            let model = try await open(video)
            await show(TestVideo.screenRecordingEnd, in: model); model.addFrame()
            let numbers = try saved(model)
            #expect(numbers == [5])
        }

        /// 23.976 fps times don't fit the 1/90000 s clock used for seeking, so they get rounded.
        @Test func filmRateRangesHoldExactlyTheMarkedFrames() async throws {
            let times = (0..<24).map { CMTime(value: $0 * 1001, timescale: 24000) }
            let video = try await TestVideo.make(times, end: CMTime(value: 24 * 1001, timescale: 24000)); defer { video.delete() }
            let model = try await open(video)
            model.format = .png8; model.folder = video.folder; model.mode = .every
            await show(times[3], in: model); model.markStart()
            await show(times[7], in: model); model.markEnd()
            model.extract()
            while model.isRunning { try await Task.sleep(for: .milliseconds(5)) }
            let folder = try #require(model.exportedFolder)
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).sorted { $0.path < $1.path }
            let numbers = try files.map { TestVideo.number(in: try Data(contentsOf: $0)) }
            #expect(numbers == [3, 4, 5, 6, 7])
        }

        @Test func clickingASelectedFrameShowsThatFrame() async throws {
            let times = (0..<24).map { CMTime(value: $0 * 1001, timescale: 24000) }
            let video = try await TestVideo.make(times, end: CMTime(value: 24 * 1001, timescale: 24000)); defer { video.delete() }
            let model = try await open(video)
            for t in times { await show(t, in: model); model.addFrame() }
            let numbers = try saved(model)
            #expect(numbers == Array(0..<24))
            for (i, pick) in model.picks.enumerated() {
                let other = times[i == 0 ? 23 : 0]
                await show(other, in: model)
                model.seek(pick.span.seekTime)
                for _ in 0..<400 where model.player.currentTime() == other { try await Task.sleep(for: .milliseconds(5)) }
                // The player shows the last frame that starts at or before its time.
                #expect(times.last { $0 <= model.player.currentTime() } == times[i])
            }
        }
    }
}

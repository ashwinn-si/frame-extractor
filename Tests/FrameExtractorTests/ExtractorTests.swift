import AVFoundation
import FrameEngine
import Testing

extension FrameExtractorTests {
    @Suite struct ExtractorTests {
        @Test(arguments: [(0.0, 0, 0.0), (0.5, 0, 0.0), (3, 0, 0.0), (4.99, 0, 0.0), (5, 1, 5.0), (5.03, 2, 5.02), (8, 3, 5.04), (10.01, 4, 10.0), (10.05, 5, 10.02)])
        func savesTheFrameOnScreenWithItsRealTime(asked: Double, number: Int, time: Double) async throws {
            let video = try await TestVideo.make(TestVideo.screenRecording, end: TestVideo.screenRecordingEnd); defer { video.delete() }
            let info = try await VideoInfo.load(video.url)
            let r = try Extractor.frame(at: asked, info: info, format: .png8)
            #expect(TestVideo.number(in: r.data) == number)
            #expect(abs(r.time - time) < 0.0005, "got \(r.time)")
        }

        @Test func aRangeStartingInsideALongFrameNamesItByItsRealTime() async throws {
            let video = try await TestVideo.make(TestVideo.screenRecording, end: TestVideo.screenRecordingEnd); defer { video.delete() }
            let info = try await VideoInfo.load(video.url)
            try Extractor.run(ExtractionJob(info: info, folder: video.folder, format: .png8, selection: .every, range: 3...5.021))
            let names = try FileManager.default.contentsOfDirectory(atPath: video.folder.path).filter { $0.hasSuffix(".png") }.sorted()
            #expect(names == ["clip_000001_00m00.000s.png", "clip_000002_00m05.000s.png", "clip_000003_00m05.020s.png"])
            let numbers = try names.map { TestVideo.number(in: try Data(contentsOf: video.folder.appendingPathComponent($0))) }
            #expect(numbers == [0, 1, 2])
        }
    }
}

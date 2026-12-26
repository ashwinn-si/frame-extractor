// Command-line front end, used for testing: framex VIDEO FOLDER [format] [every|nth:N|sec:S] [start-end]
import Foundation
import FrameEngine

let a = CommandLine.arguments
guard a.count >= 3 else { print("usage: framex VIDEO FOLDER [format] [every|nth:N|sec:S|times:T,T,...|at:T] [start-end]"); exit(2) }
do {
    let info = try await VideoInfo.load(URL(fileURLWithPath: a[1]))
    let folder = URL(fileURLWithPath: a[2])
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    guard let format = OutputFormat(rawValue: a.count > 3 ? a[3] : "auto") else { print("unknown format"); exit(2) }
    print("\(info.codecName) \(info.width)x\(info.height) \(info.depth)-bit \(info.chroma) color \(info.color.primaries)/\(info.color.transfer)/\(info.color.matrix) full=\(info.color.fullRange) turns=\(info.orientation.quarterTurnsCW) mirrored=\(info.orientation.mirrored) \(info.duration)s @\(info.fps)")
    let mode = a.count > 4 ? a[4].split(separator: ":").map(String.init) : ["every"]
    let start = Date()
    if mode[0] == "at" {
        let r = try Extractor.frame(at: Double(mode[1])!, info: info, format: format)
        try r.data.write(to: folder.appendingPathComponent("single_\(Extractor.stamp(r.time)).\(format.resolved(for: info).fileExtension)"))
        print("frame at \(r.time)")
    } else {
        let sel: FrameSelection = mode[0] == "nth" ? .nth(Int(mode[1])!) : mode[0] == "sec" ? .interval(Double(mode[1])!)
            : mode[0] == "times" ? .times(mode[1].split(separator: ",").compactMap { Double($0) }) : .every
        var range: ClosedRange<Double>?
        if a.count > 5 { let p = a[5].split(separator: "-").compactMap { Double($0) }; range = p[0]...p[1] }
        let n = try Extractor.run(ExtractionJob(info: info, folder: folder, format: format, selection: sel, range: range))
        let s = Date().timeIntervalSince(start)
        print(String(format: "saved %d frames in %.2fs (%.1f/s)", n, s, Double(n) / s))
    }
} catch { print("error: \(error.localizedDescription)"); exit(1) }

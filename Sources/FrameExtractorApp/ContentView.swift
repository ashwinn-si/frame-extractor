import AVKit
import FrameEngine
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var targeted = false

    var body: some View {
        Group {
            if model.info == nil { DropArea(targeted: targeted) } else { Workspace() }
        }
        .onDrop(of: [.fileURL, .movie], isTargeted: $targeted) { model.drop($0) }
        .alert("Something went wrong", isPresented: Binding(get: { model.errorText != nil }, set: { if !$0 { model.errorText = nil } })) {
            Button("OK") {}
        } message: { Text(model.errorText ?? "") }
    }
}

private struct DropArea: View {
    @Environment(AppModel.self) private var model
    var targeted: Bool

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "film.stack")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(targeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .padding(.bottom, 6)
            Text("Drop a video here").font(.title2.weight(.semibold))
            Text("iPhone video (HEVC) or MP4").foregroundStyle(.secondary)
            Button("Choose Video…") { model.chooseVideo() }
                .controlSize(.large).buttonStyle(.borderedProminent).padding(.top, 10)
                .disabled(model.isLoading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(targeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), style: StrokeStyle(lineWidth: 1.5, dash: [7, 6]))
        }
        .padding(24)
    }
}

private struct Workspace: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 16) {
                PlayerView(player: model.player)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                Transport()
                if model.mode == .picked { Tray() }
            }
            .padding(20)
            Divider()
            Inspector().frame(width: 310)
        }
        .navigationTitle(model.info?.url.lastPathComponent ?? "Frame Extractor")
        .navigationSubtitle(subtitle)
        .toolbar {
            Button("Open Video", systemImage: "folder") { model.chooseVideo() }.disabled(model.isRunning)
        }
    }

    private var subtitle: String {
        guard let i = model.info else { return "" }
        var parts = [i.codecName, "\(i.displayWidth) × \(i.displayHeight)", "\(Int(i.fps.rounded())) fps"]
        if i.color.isHDR { parts.append("HDR") }
        return parts.joined(separator: "  ·  ")
    }
}

private struct Transport: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            ControlGroup {
                Button { model.step(-1) } label: { Label("Previous Frame", systemImage: "chevron.left") }.help("Previous frame")
                Button { model.step(1) } label: { Label("Next Frame", systemImage: "chevron.right") }.help("Next frame")
            }
            .labelStyle(.iconOnly).fixedSize()
            Text(clock(model.now)).monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            if model.mode == .picked {
                Button { model.addFrame() } label: { Label("Add This Frame", systemImage: "plus") }
                    .disabled(model.isRunning).help("Add the frame you see to your selection (⌘D)")
            } else {
                Button(model.start.map { "Start \(clock($0))" } ?? "Set Start") { model.markStart() }
                Button(model.end.map { "End \(clock($0))" } ?? "Set End") { model.markEnd() }
                if model.hasRange { Button("Whole Video") { model.clearRange() } }
            }
        }
        .controlSize(.large)
    }
}

/// The hand-picked frames.
private struct Tray: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Selected Frames").font(.headline)
                if !model.picks.isEmpty { Text("\(model.picks.count)").foregroundStyle(.secondary).monospacedDigit() }
                Spacer()
                if !model.picks.isEmpty { Button("Remove All") { model.removeAll() }.buttonStyle(.link).disabled(model.isRunning) }
            }
            if model.picks.isEmpty {
                Text("Find a frame you like, then click Add This Frame.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 92)
                    .background(.quinary, in: RoundedRectangle(cornerRadius: 10))
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 10) { ForEach(model.picks) { Thumb(pick: $0) } }.padding(.vertical, 2)
                }
                .frame(height: 92)
            }
        }
    }
}

private struct Thumb: View {
    @Environment(AppModel.self) private var model
    let pick: PickedFrame
    @State private var hovering = false

    var body: some View {
        Button { model.seek(pick.time) } label: {
            VStack(spacing: 4) {
                Group {
                    if let t = pick.thumbnail { Image(nsImage: t).resizable().scaledToFit() }
                    else { Rectangle().fill(.quaternary).aspectRatio(16 / 9, contentMode: .fit) }
                }
                .frame(height: 68).clipShape(RoundedRectangle(cornerRadius: 7))
                Text(clock(pick.time)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Frame at \(clock(pick.time))")
        .overlay(alignment: .topTrailing) {
            if hovering, !model.isRunning {
                Button("Remove Frame", systemImage: "xmark.circle.fill") { model.remove(pick) }
                    .labelStyle(.iconOnly).buttonStyle(.plain).font(.title3)
                    .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6)).padding(4)
            }
        }
        .onHover { hovering = $0 }
        .contextMenu { Button("Remove Frame") { model.remove(pick) } }
    }
}

private struct Inspector: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Frames", selection: $model.mode) { ForEach(FrameMode.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden()
                if model.mode == .interval {
                    LabeledContent("One frame every") {
                        HStack(spacing: 6) {
                            TextField("Amount", value: $model.every, format: .number).labelsHidden()
                                .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 48)
                            Picker("Unit", selection: $model.unit) { ForEach(IntervalUnit.allCases) { Text($0.rawValue).tag($0) } }
                                .labelsHidden().fixedSize()
                        }
                    }
                }
            } header: { Text("Frames") }

            Section {
                Picker("Format", selection: $model.format) {
                    Text("Automatic (\(model.info?.isMP4 == true ? "PNG" : "HEIC"))").tag(OutputFormat.auto)
                    Section("Lossless") { items([.heic, .png, .tiff, .psd]) }
                    Section("8-bit") { items([.png8, .bmp, .tga]) }
                    Section("Smaller, some quality loss") { items([.jpeg, .avif, .jpeg2000, .gif, .pdf]) }
                }
                .labelsHidden()
            } header: { Text("Format") } footer: {
                Label(note.text, systemImage: note.icon).foregroundStyle(note.warn ? .orange : .secondary)
            }

            Section {
                LabeledContent {
                    Button("Change…") { model.chooseFolder() }
                } label: {
                    Label(model.folder.lastPathComponent, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                }
                .help(model.folder.path)
            } header: { Text("Save to") } footer: {
                Text("All frames from this video go into one folder here.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .disabled(model.isRunning)
        .safeAreaInset(edge: .bottom) { Footer().padding(20) }
    }

    private func items(_ f: [OutputFormat]) -> some View { ForEach(f) { Text($0.name).tag($0) } }

    private var note: (text: String, icon: String, warn: Bool) {
        guard let f = model.resolved else { return ("", "checkmark.seal", false) }
        let hdr = model.info?.color.isHDR == true
        switch f.fidelity {
        case .exact: return ("Exact copy of every pixel in the video.", "checkmark.seal", false)
        case .rounded where f.sixteenBit: return ("Full resolution, no compression loss.", "checkmark.seal", false)
        case .rounded:
            return hdr ? ("HDR colours need 16-bit. Expect banding.", "exclamationmark.triangle", true)
                       : ("No compression loss. Colours are rounded to 8-bit.", "info.circle", false)
        case .lossy: return ("Loses some quality, even at the best setting.", "exclamationmark.triangle", true)
        }
    }
}

private struct Footer: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch model.phase {
            case .running(let done, let total):
                ProgressView(value: Double(min(done, total)), total: Double(max(total, 1)))
                Text("\(done.formatted()) of \(total.formatted()) frames").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                Button { model.cancel() } label: { Text("Stop").frame(maxWidth: .infinity) }
                    .controlSize(.large).keyboardShortcut(.cancelAction)
            case .finished(let count, let bytes, let folder):
                HStack {
                    Label("Saved \(frames(count)), \(size(bytes))", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Spacer()
                    Button("Show") { NSWorkspace.shared.open(folder) }
                }
                .font(.callout)
                exportButton
            case .idle:
                if model.estimatedFrames > 0 { estimate }
                exportButton
            }
        }
    }

    private var tooBig: Bool { (model.estimatedBytes ?? 0) > model.freeBytes - 1_000_000_000 }

    private var estimate: some View {
        let count = (model.mode == .picked ? "" : "About ") + frames(model.estimatedFrames)
        let text = model.estimatedBytes.map { "\(count), \(model.mode == .picked ? "about " : "")\(size($0))" } ?? count
        return Label(tooBig ? "\(text). Only \(size(model.freeBytes)) is free." : text, systemImage: tooBig ? "exclamationmark.triangle" : "photo.stack")
            .font(.callout).foregroundStyle(tooBig ? .orange : .secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var exportButton: some View {
        Button { model.extract() } label: { Text("Export Frames").frame(maxWidth: .infinity) }
            .controlSize(.large).buttonStyle(.borderedProminent).keyboardShortcut("e").disabled(!model.canExport)
    }

    private func frames(_ n: Int) -> String { "\(n.formatted()) \(n == 1 ? "frame" : "frames")" }
    private func size(_ b: Int64) -> String { b.formatted(.byteCount(style: .file)) }
}

private func clock(_ t: Double) -> String { String(format: "%d:%05.2f", Int(t) / 60, t - Double(Int(t) / 60 * 60)) }

private struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player; v.controlsStyle = .inline; v.allowsPictureInPicturePlayback = false
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {}
}

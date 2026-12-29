import AVKit
import FrameEngine
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.undoManager) private var undoManager
    @State private var targeted = false

    var body: some View {
        Group {
            if model.info == nil { EmptyState() } else { Workspace() }
        }
        .overlay { if targeted { Rectangle().strokeBorder(.tint, lineWidth: 3).allowsHitTesting(false) } }
        .onDrop(of: [.fileURL, .movie], isTargeted: $targeted) { model.drop($0) }
        .onChange(of: undoManager, initial: true) { model.undoManager = undoManager }
        .alert(model.problem?.title ?? "", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })) {
            Button("OK") {}
        } message: { Text(model.problem?.message ?? "") }
    }
}

private struct EmptyState: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ContentUnavailableView {
            Label("No Video", systemImage: "film.stack")
        } description: {
            Text("Drop an iPhone video or MP4 here, or choose one.")
        } actions: {
            if model.isLoading {
                ProgressView("Opening…").controlSize(.small)
            } else {
                Button("Choose Video…") { model.chooseVideo() }.keyboardShortcut(.defaultAction)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct Workspace: View {
    @Environment(AppModel.self) private var model
    @SceneStorage("showsInspector") private var showsInspector = true

    var body: some View {
        VStack(spacing: 0) {
            PlayerView(player: model.player)
                .overlay { if model.isLoading { ProgressView().controlSize(.large) } }
            Divider()
            Transport().padding(.horizontal, 12).padding(.vertical, 8)
            if model.mode == .picked {
                Divider()
                Filmstrip()
            }
            Divider()
            StatusBar().padding(.horizontal, 12).frame(minHeight: 32)
        }
        .inspector(isPresented: $showsInspector) {
            Inspector().inspectorColumnWidth(min: 260, ideal: 290, max: 380)
        }
        .navigationTitle(model.info?.url.lastPathComponent ?? "Frame Extractor")
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem {
                Button("Open Video", systemImage: "folder") { model.chooseVideo() }
                    .disabled(model.isRunning).help("Open another video (⌘O)")
            }
            ToolbarSpacer(.fixed)
            ToolbarItem {
                Button("Export") { model.extract() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canExport).help("Export frames (⌘E)")
            }
            ToolbarSpacer(.fixed)
            ToolbarItem {
                Button("Inspector", systemImage: "sidebar.trailing") { showsInspector.toggle() }
                    .help(showsInspector ? "Hide the inspector" : "Show the inspector")
            }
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
                Button { model.step(-1) } label: { Label("Previous Frame", systemImage: "chevron.left") }.help("Previous frame (⌘[)")
                Button { model.step(1) } label: { Label("Next Frame", systemImage: "chevron.right") }.help("Next frame (⌘])")
            }
            .labelStyle(.iconOnly).fixedSize()
            Text(clock(model.now)).monospacedDigit().foregroundStyle(.secondary).fixedSize()
            Spacer()
            if model.mode == .picked {
                Button("Add This Frame", systemImage: "plus") { model.addFrame() }
                    .disabled(model.isRunning).help("Add the frame you see to your selection (⌘D)")
            } else {
                Group {
                    if model.hasRange {
                        Text("\(clock(model.start ?? 0)) – \(clock(model.end ?? model.info?.duration ?? 0))").monospacedDigit()
                            .accessibilityLabel("From \(clock(model.start ?? 0)) to \(clock(model.end ?? model.info?.duration ?? 0))")
                    }
                    Button("Set Start") { model.markStart() }.help("Export from the frame you see")
                    Button("Set End") { model.markEnd() }.help("Export up to and including the frame you see")
                    Button("Whole Video") { model.clearRange() }.disabled(!model.hasRange)
                }
                .disabled(model.isRunning).fixedSize()
            }
        }
    }
}

/// The hand-picked frames.
private struct Filmstrip: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.picks.isEmpty {
                Text("Find a frame you like, then click Add This Frame.").foregroundStyle(.secondary).frame(maxWidth: .infinity)
            } else {
                ScrollViewReader { scroll in
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) { ForEach(model.picks) { Thumb(pick: $0) } }.padding(.horizontal, 12)
                    }
                    .onChange(of: model.currentPick?.id) { _, id in if let id { scroll.scrollTo(id) } }
                }
            }
        }
        .frame(height: 104)
        .contextMenu { if !model.picks.isEmpty { Button("Remove All Frames") { model.removeAll() }.disabled(model.isRunning) } }
    }
}

private struct Thumb: View {
    @Environment(AppModel.self) private var model
    let pick: PickedFrame
    @State private var hovering = false

    var body: some View {
        let isCurrent = model.currentPick == pick
        Button { model.seek(pick.span.seekTime) } label: {
            VStack(spacing: 3) {
                Group {
                    if let t = model.thumbnails[pick.id] { Image(nsImage: t).resizable().scaledToFit() }
                    else { Rectangle().fill(.quaternary).aspectRatio(16 / 9, contentMode: .fit) }
                }
                .frame(height: 64).clipShape(RoundedRectangle(cornerRadius: 4))
                .padding(3)
                .overlay { if isCurrent { RoundedRectangle(cornerRadius: 6).strokeBorder(.tint, lineWidth: 2.5) } }
                Text(clock(pick.time)).font(.caption).monospacedDigit().foregroundStyle(isCurrent ? .primary : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Frame at \(clock(pick.time))")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityAction(named: "Remove Frame") { model.remove(pick) }
        .onDeleteCommand { model.remove(pick) }
        .overlay(alignment: .topTrailing) {
            if hovering || isCurrent, !model.isRunning {
                Button("Remove Frame", systemImage: "xmark.circle.fill") { model.remove(pick) }
                    .labelStyle(.iconOnly).buttonStyle(.plain).font(.title3)
                    .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6)).padding(6)
                    .help("Remove this frame (⌘⌫)")
            }
        }
        .onHover { hovering = $0 }
        .contextMenu { Button("Remove Frame") { model.remove(pick) }.disabled(model.isRunning) }
    }
}

private struct Inspector: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Frames", selection: $model.mode) { ForEach(FrameMode.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().buttonSizing(.flexible)
                if model.mode == .interval {
                    LabeledContent("Every") {
                        HStack(spacing: 6) {
                            TextField("Amount", value: $model.every, format: .number).labelsHidden()
                                .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 56)
                            Picker("Unit", selection: $model.unit) { ForEach(IntervalUnit.allCases) { Text($0.rawValue).tag($0) } }
                                .labelsHidden().fixedSize()
                        }
                    }
                }
            } header: { Text("Frames") } footer: {
                if let text = model.intervalProblem { Note(text: text, icon: "exclamationmark.triangle.fill", warn: true) }
            }

            Section {
                Picker("Format", selection: $model.format) {
                    Text("Automatic (\(model.info?.isMP4 == true ? "PNG" : "HEIC"))").tag(OutputFormat.auto)
                    Section("Lossless") { items([.heic, .png, .tiff, .psd]) }
                    Section("8-bit") { items([.png8, .bmp, .tga]) }
                    Section("Smaller, some quality loss") { items([.jpeg, .avif, .jpeg2000, .gif, .pdf]) }
                }
                LabeledContent("Save to") {
                    HStack(spacing: 6) {
                        Text(model.folder.lastPathComponent).lineLimit(1).truncationMode(.middle).help(model.folder.path)
                        Button("Change…") { model.chooseFolder() }
                    }
                }
            } header: { Text("Export") } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Note(text: note.text, icon: note.icon, warn: note.warn)
                    Text("Each video gets its own folder.").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .disabled(model.isRunning)
    }

    private func items(_ f: [OutputFormat]) -> some View { ForEach(f) { Text($0.name).tag($0) } }

    private var note: (text: String, icon: String, warn: Bool) {
        guard let f = model.resolved else { return ("", "checkmark.seal", false) }
        let hdr = model.info?.color.isHDR == true
        switch f.fidelity {
        case .exact: return ("Exact copy of every pixel in the video.", "checkmark.seal", false)
        case .rounded where f.sixteenBit: return ("Full resolution, no compression loss.", "checkmark.seal", false)
        case .rounded:
            return hdr ? ("HDR colours need 16-bit. Expect banding.", "exclamationmark.triangle.fill", true)
                       : ("No compression loss. Colours are rounded to 8-bit.", "info.circle", false)
        case .lossy: return ("Loses some quality, even at the best setting.", "exclamationmark.triangle.fill", true)
        }
    }
}

/// Only the icon is coloured: orange and green text is too faint to read on a light background.
private struct Note: View {
    let text: String, icon: String
    var warn = false, tint: Color = .orange
    var body: some View {
        Label { Text(text).foregroundStyle(warn ? .primary : .secondary) } icon: { Image(systemName: icon).foregroundStyle(warn ? tint : .secondary) }
    }
}

/// What Export will do, how far it is, and what it did.
private struct StatusBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            switch model.phase {
            case .running(let done, let total):
                ProgressView(value: Double(min(done, total)), total: Double(max(total, 1))).frame(maxWidth: 260)
                    .accessibilityLabel("Export progress")
                Text("\(done.formatted()) of \(frames(total))").foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("Stop") { model.cancel() }.keyboardShortcut(.cancelAction).help("Stop the export (⌘.)")
            case .finished(let count, let total, let bytes, _):
                let stopped = count < total
                Note(text: result(count, total, bytes), icon: stopped ? "exclamationmark.circle.fill" : "checkmark.circle.fill",
                     warn: true, tint: stopped ? .orange : .green)
                Spacer()
                Button("Show in Finder") { model.showExport() }.help("Show the exported frames (⇧⌘R)")
            case .idle:
                if model.canExport { Note(text: estimate, icon: tooBig ? "exclamationmark.triangle.fill" : "photo.stack", warn: tooBig) }
                Spacer()
            }
        }
        .font(.callout).controlSize(.small)
        .onChange(of: model.phase) { _, phase in
            if case .finished(let count, let total, let bytes, _) = phase {
                AccessibilityNotification.Announcement(result(count, total, bytes)).post()
            }
        }
    }

    private var tooBig: Bool { (model.estimatedBytes ?? 0) > model.freeBytes - 1_000_000_000 }

    private var estimate: String {
        let count = (model.mode == .picked ? "" : "About ") + frames(model.estimatedFrames)
        let text = model.estimatedBytes.map { "\(count), \(model.mode == .picked ? "about " : "")\(size($0))" } ?? count
        return tooBig ? "\(text). Only \(size(model.freeBytes)) is free." : text
    }

    private func result(_ count: Int, _ total: Int, _ bytes: Int64) -> String {
        count < total ? "Stopped. Saved \(count.formatted()) of \(frames(total)), \(size(bytes))" : "Saved \(frames(count)), \(size(bytes))"
    }
    private func frames(_ n: Int) -> String { "\(n.formatted()) \(n == 1 ? "frame" : "frames")" }
    private func size(_ b: Int64) -> String { b.formatted(.byteCount(style: .file)) }
}

private func clock(_ t: Double) -> String {
    let c = Int((max(0, t) * 100).rounded())
    return String(format: "%d:%02d.%02d", c / 6000, c / 100 % 60, c % 100)
}

private struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player; v.controlsStyle = .inline; v.allowsPictureInPicturePlayback = false
        // Space and the arrow keys work straight away, without clicking the video first.
        DispatchQueue.main.async { v.window?.makeFirstResponder(v) }
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {}
}

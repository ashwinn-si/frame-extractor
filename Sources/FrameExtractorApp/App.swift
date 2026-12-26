import SwiftUI

@main
struct FrameExtractorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("Frame Extractor", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 560)
                // The window shows the progress and the Stop button, so it stays until the export ends.
                .windowDismissBehavior(model.isRunning ? .disabled : .automatic)
                .onOpenURL { model.open($0) }
                .onAppear { delegate.model = model }
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            FileCommands(model: model)
            InspectorCommands()
            FrameCommands(model: model)
            // There is no help book, and the standard item only opens a "not available" message.
            CommandGroup(replacing: .help) {}
        }
    }
}

private struct FileCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open Video…") { model.chooseVideo() }.keyboardShortcut("o").disabled(model.isRunning)
            Menu("Open Recent") {
                ForEach(model.recents, id: \.self) { url in Button(url.lastPathComponent) { model.open(url) } }
                Divider()
                Button("Clear Menu") { model.clearRecents() }.disabled(model.recents.isEmpty)
            }
            .disabled(model.isRunning)
        }
        CommandGroup(after: .saveItem) {
            Divider()
            Button("Export Frames") { model.extract() }.keyboardShortcut("e").disabled(!model.canExport)
            Button("Stop Export") { model.cancel() }.keyboardShortcut(".").disabled(!model.isRunning)
            Button("Show in Finder") { model.showExport() }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(model.exportedFolder == nil)
            Divider()
            Button("Change Save Folder…") { model.chooseFolder() }.disabled(model.info == nil || model.isRunning)
        }
    }
}

private struct FrameCommands: Commands {
    let model: AppModel
    private var idle: Bool { model.info != nil && !model.isRunning }

    var body: some Commands {
        CommandMenu("Frame") {
            Button("Play/Pause") { model.togglePlay() }.disabled(model.info == nil)
            Button("Previous Frame") { model.step(-1) }.keyboardShortcut("[").disabled(model.info == nil)
            Button("Next Frame") { model.step(1) }.keyboardShortcut("]").disabled(model.info == nil)
            Divider()
            Button("Add This Frame") { model.addFrame() }.keyboardShortcut("d").disabled(!idle)
            Button("Remove This Frame") { if let pick = model.currentPick { model.remove(pick) } }
                .keyboardShortcut(.delete).disabled(!idle || model.currentPick == nil)
            Button("Remove All Frames") { model.removeAll() }.disabled(!idle || model.mode != .picked || model.picks.isEmpty)
            Divider()
            Button("Set Start") { model.markStart() }.disabled(!idle || model.mode == .picked)
            Button("Set End") { model.markEnd() }.disabled(!idle || model.mode == .picked)
            Button("Use Whole Video") { model.clearRange() }.disabled(!idle || model.mode == .picked || !model.hasRange)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?
    private var isAsking = false
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    @MainActor func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.isRunning else { return .terminateNow }
        guard !isAsking else { return .terminateCancel }
        let alert = NSAlert()
        alert.messageText = "Stop exporting and quit?"
        alert.informativeText = "Frames saved so far will be kept."
        alert.addButton(withTitle: "Keep Exporting")
        alert.addButton(withTitle: "Stop and Quit")
        // Quit only after the frames being written are complete, so no cut-off file is left behind.
        let answer = { (response: NSApplication.ModalResponse) in
            self.isAsking = false
            guard response == .alertSecondButtonReturn else { return }
            model.stop { sender.terminate(nil) }
        }
        isAsking = true
        if let window = sender.windows.first(where: { $0.isVisible && $0.canBecomeMain }) {
            window.deminiaturize(nil)
            alert.beginSheetModal(for: window, completionHandler: answer)
        } else {
            answer(alert.runModal())
        }
        return .terminateCancel
    }
}

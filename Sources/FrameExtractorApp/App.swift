import SwiftUI

@main
struct FrameExtractorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("Frame Extractor", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 600)
                .onOpenURL { model.open($0) }
                .onAppear { delegate.model = model }
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Video…") { model.chooseVideo() }.keyboardShortcut("o").disabled(model.isRunning)
            }
            CommandMenu("Frame") {
                Button("Add This Frame") { model.addFrame() }
                    .keyboardShortcut("d").disabled(model.info == nil || model.isRunning)
                Divider()
                Button("Previous Frame") { model.step(-1) }.keyboardShortcut("[").disabled(model.info == nil)
                Button("Next Frame") { model.step(1) }.keyboardShortcut("]").disabled(model.info == nil)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    @MainActor func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model?.isRunning == true else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Stop extracting and quit?"
        alert.informativeText = "Frames saved so far will be kept."
        alert.addButton(withTitle: "Keep Extracting")
        alert.addButton(withTitle: "Stop and Quit")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }
}

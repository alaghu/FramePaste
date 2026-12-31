import SwiftUI
import Combine
import Carbon.HIToolbox
import ScreenCaptureKit
@main
struct FramePasteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @ObservedObject var model = Model.shared

    var body: some Scene {
        MenuBarExtra("FramePaste", systemImage: "camera.viewfinder") {
            Button("Capture Screen (⌥Z)") { model.run() }
            Divider()
            // Newest first; click to copy again
            Menu("Recent Captures") {
                if model.history.isEmpty { Text("No captures yet") }
                ForEach(Array(model.history.enumerated()), id: \.offset) { i, shot in
                    Button { model.copy(shot) } label: {
                        Label { Text("Shot \(i + 1)") } icon: { Image(nsImage: model.thumb(shot)) }
                            .labelStyle(.titleAndIcon)
                    }
                }
            }
            Divider()
            Button("Quit") { NSApp.terminate(nil) }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Model.shared.start() }
}

@MainActor
final class Model: ObservableObject {
    static let shared = Model()
    @Published var history: [NSImage] = []   // in memory, cleared on quit
    private var hotKey: EventHotKeyRef?

    func start() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            MainActor.assumeIsolated { Model.shared.run() }
            return noErr
        }, 1, &spec, nil, nil)
        RegisterEventHotKey(UInt32(kVK_ANSI_Z), UInt32(optionKey),
                            EventHotKeyID(signature: OSType(0x534E4150), id: 1),
                            GetApplicationEventTarget(), 0, &hotKey)
    }

    func run() {
        guard CGPreflightScreenCaptureAccess() else { askForAccess(); return }
        Task { await capture() }
    }

    private func askForAccess() {
        let asked = UserDefaults.standard.bool(forKey: "askedForAccess")
        UserDefaults.standard.set(true, forKey: "askedForAccess")
        CGRequestScreenCaptureAccess()      // system prompt, first time only
        guard asked else { return }

        let alert = NSAlert()
        alert.messageText = "FramePaste needs Screen Recording access"
        alert.informativeText = "Turn on FramePaste in System Settings, then quit and reopen the app."
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private func capture() async {
        do {
            let content = try await SCShareableContent.current
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
            else { return }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            let size = filter.contentRect.size
            let scale = CGFloat(filter.pointPixelScale)
            config.width = Int(size.width * scale)
            config.height = Int(size.height * scale)
            let cg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let image = NSImage(cgImage: cg, size: size)
            history = Array(([image] + history).prefix(3))
            copy(image)
            NSSound(named: "Tink")?.play()
        } catch { NSLog("Capture failed: \(error)") }
    }

    func copy(_ image: NSImage) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }

    func thumb(_ image: NSImage) -> NSImage {
        let small = image.copy() as! NSImage
        let ratio = min(48 / image.size.width, 32 / image.size.height)
        small.size = NSSize(width: image.size.width * ratio, height: image.size.height * ratio)
        return small
    }
}

import SwiftUI
import Combine
import Carbon.HIToolbox
import ScreenCaptureKit
import StoreKit

let proID = "com.anand.framepaste.pro"   // must match App Store Connect
let multiID = "com.anand.framepaste.multiscreen"

@main
struct FramePasteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @ObservedObject var model = Model.shared

    var body: some Scene {
        MenuBarExtra("FramePaste", systemImage: "camera.viewfinder") {
            Button("Capture Screen (⌥Z)") { model.run(1) }
            Button(model.isPro ? "Capture Region (⌥X)" : "Capture Region (Pro)") { model.run(2) }
                .disabled(!model.isPro)
            Button(model.hasMulti ? "Capture All Screens (⌥A)" : "Capture All Screens (Multi-Screen)") { model.run(3) }
                .disabled(!model.hasMulti)
            Divider()
            // Newest first; click to copy again
            ForEach(Array(model.history.prefix(model.limit).enumerated()), id: \.offset) { i, shot in
                Button { model.copy(shot) } label: {
                    Label { Text("Shot \(i + 1)") } icon: { Image(nsImage: model.thumb(shot)) }
                        .labelStyle(.titleAndIcon)
                }
            }
            Divider()
            if !model.isPro {
                Button("Upgrade to Pro") { Task { await model.buy(proID) } }
            } else if !model.hasMulti {
                Button("Add Multi-Screen") { Task { await model.buy(multiID) } }
            }
            if !model.isPro || !model.hasMulti {
                Button("Restore Purchases") { Task { await model.restore() } }
            }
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
    @Published var isPro = false
    @Published var hasMulti = false   // add-on, works only with Pro
    var limit: Int { isPro ? 10 : 2 }
    private var keys: [EventHotKeyRef?] = [nil, nil, nil]
    private var overlay: NSWindow?

    func start() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let number = id.id
            MainActor.assumeIsolated { Model.shared.run(number) }
            return noErr
        }, 1, &spec, nil, nil)
        for (i, code) in [kVK_ANSI_Z, kVK_ANSI_X, kVK_ANSI_A].enumerated() {
            let id = EventHotKeyID(signature: OSType(0x534E4150), id: UInt32(i + 1))
            RegisterEventHotKey(UInt32(code), UInt32(optionKey), id,
                                GetApplicationEventTarget(), 0, &keys[i])
        }
        Task { await refresh() }
        Task {
            for await update in Transaction.updates {
                if case .verified(let t) = update { await t.finish() }
                await refresh()
            }
        }
    }

    // 1 = one screen, 2 = region (Pro), 3 = all screens (Multi-Screen)
    func run(_ action: UInt32) {
        guard CGPreflightScreenCaptureAccess() else { askForAccess(); return }
        guard overlay == nil else { return }
        if action == 3 { if hasMulti { Task { await captureAll() } }; return }
        let mouse = NSEvent.mouseLocation
        // Multi-Screen follows the pointer; otherwise use the primary screen
        guard
              let screen = hasMulti ? NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
                                 : NSScreen.screens.first,
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else { return }
        if action == 1 { Task { await capture(id, nil) }; return }
        guard isPro else { return }

        let window = KeyWindow(contentRect: screen.frame, styleMask: .borderless,
                               backing: .buffered, defer: false)
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = NSColor.black.withAlphaComponent(0.2)
        window.isReleasedWhenClosed = false
        let view = SelectionView()
        view.done = { rect in
            self.overlay?.close()
            self.overlay = nil
            guard let rect else { return }
            Task {
                try? await Task.sleep(for: .milliseconds(150))  // let the overlay disappear
                await self.capture(id, rect)
            }
        }
        window.contentView = view
        overlay = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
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

    func capture(_ displayID: CGDirectDisplayID, _ region: CGRect?) async {
        do {
            let (cg, size, _) = try await grab(displayID, region)
            save(NSImage(cgImage: cg, size: size))
        } catch { NSLog("Capture failed: \(error)") }
    }

    // Stitch every screen into one image, matching the layout in Display settings
    func captureAll() async {
        do {
            var shots: [(CGImage, CGRect, CGFloat)] = []
            for screen in NSScreen.screens {
                guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
                else { continue }
                let (cg, _, scale) = try await grab(id, nil)
                shots.append((cg, screen.frame, scale))
            }
            let all = shots.reduce(CGRect.null) { $0.union($1.1) }
            let s = shots.map { $0.2 }.max() ?? 1
            guard let ctx = CGContext(data: nil, width: Int(all.width * s), height: Int(all.height * s),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return }
            for (cg, f, _) in shots {
                ctx.draw(cg, in: CGRect(x: (f.minX - all.minX) * s, y: (f.minY - all.minY) * s,
                                        width: f.width * s, height: f.height * s))
            }
            if let cg = ctx.makeImage() { save(NSImage(cgImage: cg, size: all.size)) }
        } catch { NSLog("Capture failed: \(error)") }
    }

    private func grab(_ displayID: CGDirectDisplayID, _ region: CGRect?) async throws
        -> (CGImage, CGSize, CGFloat) {
        let content = try await SCShareableContent.current
        guard let display = content.displays.first(where: { $0.displayID == displayID })
        else { throw CocoaError(.featureUnsupported) }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        let area = region ?? CGRect(origin: .zero, size: filter.contentRect.size)
        if let region { config.sourceRect = region }
        let scale = CGFloat(filter.pointPixelScale)
        config.width = Int(area.width * scale)
        config.height = Int(area.height * scale)
        let cg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return (cg, area.size, scale)
    }

    private func save(_ image: NSImage) {
        history.insert(image, at: 0)
        history = Array(history.prefix(10))
        copy(image)
        NSSound(named: "Tink")?.play()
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

    func refresh() async {
        var owned: Set<String> = []
        for await result in Transaction.currentEntitlements {
            if case .verified(let t) = result { owned.insert(t.productID) }
        }
        isPro = owned.contains(proID)
        hasMulti = isPro && owned.contains(multiID)
    }

    func buy(_ productID: String) async {
        do {
            guard let product = try await Product.products(for: [productID]).first else { return }
            if case .success(let result) = try await product.purchase(),
               case .verified(let t) = result {
                await t.finish()
                await refresh()
            }
        } catch { NSLog("Purchase failed: \(error)") }
    }

    func restore() async {
        try? await AppStore.sync()
        await refresh()
    }
}

final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

final class SelectionView: NSView {
    var done: ((CGRect?) -> Void)?
    private var start = CGPoint.zero
    private var rect = CGRect.zero
    override var isFlipped: Bool { true }              // top-left origin, as capture expects
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with e: NSEvent) { start = convert(e.locationInWindow, from: nil) }
    override func mouseDragged(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        rect = CGRect(x: min(start.x, p.x), y: min(start.y, p.y),
                      width: abs(p.x - start.x), height: abs(p.y - start.y)).intersection(bounds)
        needsDisplay = true
    }
    override func mouseUp(with e: NSEvent) { done?(rect.width > 4 && rect.height > 4 ? rect : nil) }
    override func keyDown(with e: NSEvent) { if e.keyCode == 53 { done?(nil) } }   // Esc
    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setStroke()
        NSBezierPath(rect: rect).stroke()
    }
}

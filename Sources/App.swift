import AppKit
import SwiftUI

@MainActor
final class Model: ObservableObject {
    struct Entry: Identifiable {
        let id = UUID()
        let report: StripReport
    }

    @Published var entries: [Entry] = []
    @Published var isTargeted = false
    @Published var current: (name: String, done: Int, total: Int)?
    private var pending: [URL] = []
    /// Called each time the queue empties.
    var onFinish: () -> Void = {}

    func add(_ urls: [URL]) {
        pending += urls
        if current == nil { next() }
    }

    private func next() {
        guard !pending.isEmpty else { current = nil; return }
        let url = pending.removeFirst()
        current = (url.lastPathComponent, 0, 1)
        DispatchQueue.global(qos: .userInitiated).async {
            let report = Stripper.process(url) { done, total in
                DispatchQueue.main.async { self.current = (url.lastPathComponent, done, total) }
            }
            DispatchQueue.main.async {
                self.entries.insert(Entry(report: report), at: 0)
                self.next()
                if self.current == nil { self.onFinish() }
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(spacing: 16) {
            dropZone
            if !model.entries.isEmpty {
                ScrollView {
                    VStack(spacing: 8) { ForEach(model.entries) { EntryRow(report: $0.report) } }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .padding(20)
        .frame(minWidth: 420, minHeight: 340)
    }

    private var dropZone: some View {
        VStack(spacing: 10) {
            if let current = model.current {
                ProgressView(value: Double(current.done), total: Double(max(current.total, 1))).frame(width: 220)
                Text("Stripping \(current.name)").font(.headline).lineLimit(1).truncationMode(.middle)
                Text("\(current.done) of \(current.total)").foregroundStyle(.secondary).monospacedDigit()
            } else {
                Image(systemName: "photo.badge.arrow.down").font(.system(size: 44)).foregroundStyle(.tint)
                Text("Drop photos, videos or folders here").font(.title3.weight(.semibold))
                Text("The clean copy is saved next to the original as stripped_…")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, minHeight: 200, maxHeight: model.entries.isEmpty ? .infinity : 200)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.accentColor.opacity(model.isTargeted ? 0.15 : 0.04)))
        .overlay(RoundedRectangle(cornerRadius: 14)
            .strokeBorder(model.isTargeted ? Color.accentColor : Color.secondary.opacity(0.4),
                          style: StrokeStyle(lineWidth: 2, dash: [8, 6])))
    }
}

struct EntryRow: View {
    let report: StripReport

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: icon.0).foregroundStyle(icon.1)
                VStack(alignment: .leading) {
                    Text((report.output ?? report.source).lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let output = report.output {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
                }
            }
            if !report.problems.isEmpty {
                DisclosureGroup("Details") {
                    Text(report.problems.joined(separator: "\n"))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }

    private var icon: (String, Color) {
        if report.output == nil { return ("xmark.circle.fill", .red) }
        return report.problems.isEmpty ? ("checkmark.circle.fill", .green) : ("exclamationmark.triangle.fill", .orange)
    }

    private var summary: String {
        guard report.output != nil else { return "Nothing was saved" }
        let images = report.strippedCount == 1 ? "1 file stripped" : "\(report.strippedCount) files stripped"
        return report.problems.isEmpty ? images : "\(images), \(report.problems.count) to check"
    }
}

/// Accepts drops anywhere in the window.
final class DropView: NSHostingView<ContentView> {
    private let model: Model

    init(model: Model) {
        self.model = model
        super.init(rootView: ContentView(model: model))
        registerForDraggedTypes([.fileURL])
    }

    required init(rootView: ContentView) { fatalError() }
    required init?(coder: NSCoder) { fatalError() }

    private func urls(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        model.isTargeted = !urls(sender).isEmpty
        return model.isTargeted ? .copy : []
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { model.isTargeted ? .copy : [] }
    override func draggingExited(_ sender: NSDraggingInfo?) { model.isTargeted = false }
    override func draggingEnded(_ sender: NSDraggingInfo) { model.isTargeted = false }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let dropped = urls(sender)
        model.add(dropped)
        return !dropped.isEmpty
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSSoundDelegate {
    let model = Model()
    var window: NSWindow!
    private var hasLaunched = false
    private var launchedByDrop = false
    private var quack: NSSound?

    func applicationWillFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 460),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Strip MetaData"
        window.contentView = DropView(model: model)
        window.center()
        window.setFrameAutosaveName("main")

        let menu = NSMenu()
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        appItem.submenu = NSMenu()
        appItem.submenu?.addItem(withTitle: "About Strip MetaData", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appItem.submenu?.addItem(.separator())
        appItem.submenu?.addItem(withTitle: "Hide Strip MetaData", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appItem.submenu?.addItem(withTitle: "Quit Strip MetaData", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let windowItem = NSMenuItem()
        menu.addItem(windowItem)
        windowItem.submenu = NSMenu(title: "Window")
        windowItem.submenu?.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu?.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        NSApp.mainMenu = menu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        hasLaunched = true
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Called for files dropped on the app's icon in Finder or the Dock.
    func application(_ application: NSApplication, open urls: [URL]) {
        // Files that started the app arrive before it finishes launching.
        if !hasLaunched {
            launchedByDrop = true
            model.onFinish = { [weak self] in self?.finishDrop() }
        }
        model.add(urls.filter(\.isFileURL))
    }

    /// Quack and quit, unless something was left out. Then stay open to show what.
    private func finishDrop() {
        guard launchedByDrop, quack == nil, !model.entries.contains(where: { $0.report.leftSomethingOut }) else { return }
        quack = Bundle.main.url(forResource: "quack", withExtension: "wav").flatMap { NSSound(contentsOf: $0, byReference: false) }
        quack?.delegate = self
        guard quack?.play() == true else { return quit() }
        // In case the sound never reports that it ended.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.quit() }
    }

    nonisolated func sound(_ sound: NSSound, didFinishPlaying finished: Bool) {
        DispatchQueue.main.async { self.quit() }
    }

    private func quit() {
        if model.current == nil {
            NSApp.terminate(nil)
        } else {
            quack = nil // more files arrived during the quack, so finish those first
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { model.current == nil }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.current != nil else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Files are still being stripped"
        alert.informativeText = "If you quit now, the copy will be incomplete."
        alert.addButton(withTitle: "Keep Going")
        alert.addButton(withTitle: "Quit Anyway")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        return true
    }
}

@main
enum Main {
    @MainActor static func main() {
        // "StripMetaData --cli path ..." runs without a window, for scripts and tests.
        let arguments = CommandLine.arguments
        if arguments.count > 1, arguments[1] == "--cli" {
            var failed = false
            for path in arguments.dropFirst(2) {
                let report = Stripper.process(URL(fileURLWithPath: path))
                if let output = report.output { print(output.path) } else { failed = true }
                for problem in report.problems { FileHandle.standardError.write(Data((problem + "\n").utf8)) }
            }
            exit(failed ? 1 : 0)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

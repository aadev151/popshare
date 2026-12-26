// PopShare: select something anywhere on the Mac, get a share bar next to it.
// Rebuild after editing: bash build.sh (from this folder)

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - What was selected

enum Payload {
    case text(String)
    case files([URL])

    /// Items in the form macOS sharing services expect. A lone link is shared as a real URL.
    var shareItems: [Any] {
        switch self {
        case .text(let s):
            if let url = Payload.link(in: s) { return [url] }
            return [s]
        case .files(let urls):
            return urls
        }
    }

    static func link(in s: String) -> URL? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t.rangeOfCharacter(from: .whitespacesAndNewlines) != nil { return nil }
        let full = t.lowercased().hasPrefix("www.") ? "https://" + t : t
        guard let url = URL(string: full), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else { return nil }
        return url
    }
}

struct Selection {
    let payload: Payload?   // nil: the app did not say what is selected, so copy it if a button is clicked
    let bounds: CGRect?     // Cocoa screen coordinates (origin bottom-left)
}

// MARK: - Settings

enum Prefs {
    static let store = UserDefaults.standard

    static var enabled: Bool {
        get { store.object(forKey: "enabled") as? Bool ?? true }
        set { store.set(newValue, forKey: "enabled") }
    }
    static var finder: Bool {
        get { store.object(forKey: "finder") as? Bool ?? true }
        set { store.set(newValue, forKey: "finder") }
    }
    static var rightClick: Bool {
        get { store.object(forKey: "rightClick") as? Bool ?? true }
        set { store.set(newValue, forKey: "rightClick") }
    }
    static var hiddenButtons: [String] {
        get { store.stringArray(forKey: "hiddenButtons") ?? [] }
        set { store.set(newValue, forKey: "hiddenButtons") }
    }
    static var pausedApps: [String] {
        get { store.stringArray(forKey: "pausedApps") ?? [] }
        set { store.set(newValue, forKey: "pausedApps") }
    }
    static func toggle(_ value: String, in list: [String]) -> [String] {
        list.contains(value) ? list.filter { $0 != value } : list + [value]
    }
}

// MARK: - Reading the selection

@MainActor
enum Reader {
    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success else { return nil }
        return value
    }

    static func param(_ el: AXUIElement, _ name: String, _ arg: CFTypeRef) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, name as CFString, arg, &value) == .success else { return nil }
        return value
    }

    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = attr(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func children(_ el: AXUIElement) -> [AXUIElement] {
        (attr(el, "AXChildren") as? [AXUIElement]) ?? []
    }

    /// Accessibility uses a top-left origin, AppKit uses bottom-left.
    static func flip(_ r: CGRect) -> CGRect {
        let h = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
    }

    static func rect(_ v: CFTypeRef?) -> CGRect? {
        guard let v = v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CGRect.zero
        guard AXValueGetValue(v as! AXValue, .cgRect, &r), r.width > 0, r.height > 0 else { return nil }
        return flip(r)
    }

    enum AXResult {
        case found(Selection)
        case empty            // a web page with no selection, though it may just be late to say so
        case nothing      // definitely no selection, or a password field
        case unknown      // app does not say; copy it if a button is clicked
    }

    static func viaAccessibility(_ app: NSRunningApplication) -> AXResult {
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.4)
        guard let el = element(appEl, "AXFocusedUIElement") else { return .unknown }
        if (attr(el, "AXSubrole") as? String) == "AXSecureTextField" { return .nothing }

        let direct = attr(el, "AXSelectedText") as? String
        if let s = direct, !blank(s) {
            var box: CGRect?
            if let range = attr(el, "AXSelectedTextRange") {
                box = rect(param(el, "AXBoundsForRange", range))
            }
            return .found(Selection(payload: .text(s), bounds: box))
        }

        // Safari and other web views
        if let marker = attr(el, "AXSelectedTextMarkerRange"),
           let s = param(el, "AXStringForTextMarkerRange", marker) as? String, !blank(s) {
            let box = rect(param(el, "AXBoundsForTextMarkerRange", marker))
            return .found(Selection(payload: .text(s), bounds: box))
        }
        let marked = attr(el, "AXSelectedTextMarkerRange").flatMap { param(el, "AXStringForTextMarkerRange", $0) }

        // Apple's own apps report honestly, so an empty selection really is empty.
        if (app.bundleIdentifier ?? "").hasPrefix("com.apple.") {
            if direct != nil { return .nothing }
            return copyIsEnabled(appEl) ? .unknown : .nothing
        }
        // A web page that can describe its selection, and says it is empty.
        if marked != nil && (attr(el, "AXRole") as? String) == "AXWebArea" { return .empty }
        return .unknown
    }

    /// Chromium and Electron apps only report selections once something asks for accessibility.
    /// Ask, then give them a moment. Reading the selection this way leaves the clipboard alone.
    static func askAgain(_ app: NSRunningApplication) async -> AXResult {
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.4)
        _ = attr(appEl, "AXRole")
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var result = AXResult.unknown
        for _ in 0..<3 {
            try? await Task.sleep(nanoseconds: 120_000_000)
            result = viaAccessibility(app)
            switch result {
            case .found, .nothing: return result
            case .empty, .unknown: continue
            }
        }
        return result
    }

    /// The address of the link at a point, if the app reports one.
    static func link(at mouse: NSPoint) -> Payload? {
        let p = flip(CGRect(x: mouse.x, y: mouse.y, width: 0, height: 0)).origin
        let everything = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(everything, 0.15)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(everything, Float(p.x), Float(p.y), &hit) == .success else { return nil }
        var current = hit
        for _ in 0..<5 {
            guard let el = current else { return nil }
            if (attr(el, "AXRole") as? String) == "AXLink", let url = attr(el, "AXURL") as? URL {
                return .text(url.absoluteString)
            }
            current = element(el, "AXParent")
        }
        return nil
    }

    static func blank(_ s: String) -> Bool {
        s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Looks for an enabled Command-C item in the menu bar, so we never cause an error beep.
    static func copyIsEnabled(_ appEl: AXUIElement) -> Bool {
        guard let bar = element(appEl, "AXMenuBar") else { return false }
        for top in children(bar).dropFirst(2).prefix(3) {
            for menu in children(top) {
                for item in children(menu) {
                    guard (attr(item, "AXMenuItemCmdChar") as? String) == "C",
                          (attr(item, "AXMenuItemCmdModifiers") as? Int) == 0 else { continue }
                    return (attr(item, "AXEnabled") as? Bool) ?? false
                }
            }
        }
        return false
    }

    /// For apps that do not report their selection: press Command-C, read it, then put the clipboard back.
    /// Only call this after a click on a share button.
    static func viaCopy() async -> Payload? {
        if IsSecureEventInputEnabled() { return nil }
        let source = CGEventSource(stateID: .privateState)
        let key = CGKeyCode(kVK_ANSI_C)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return nil }
        down.flags = .maskCommand
        up.flags = .maskCommand
        return await capture(patience: 0.6, wantsImage: false) {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    /// Runs something that copies, reads what landed on the clipboard, then restores the clipboard.
    static func capture(patience: Double, wantsImage: Bool, trigger: () -> Void) async -> Payload? {
        let pb = NSPasteboard.general
        let saved: [NSPasteboardItem] = (pb.pasteboardItems ?? []).map { old in
            let copy = NSPasteboardItem()
            for type in old.types {
                if let data = old.data(forType: type) { copy.setData(data, forType: type) }
            }
            // Asks clipboard history apps not to list the restored item as a new copy.
            copy.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))
            return copy
        }
        let before = pb.changeCount
        trigger()

        var waited = 0.0
        while pb.changeCount == before && waited < patience {
            try? await Task.sleep(nanoseconds: 20_000_000)
            waited += 0.02
        }
        if pb.changeCount == before { return nil }
        try? await Task.sleep(nanoseconds: 30_000_000)

        var payload = wantsImage ? imageFile(pb) : read(pb)
        if wantsImage {
            // Browsers can take a moment to put a large image on the clipboard.
            var tries = 0
            while payload == nil && tries < 20 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                payload = imageFile(pb)
                tries += 1
            }
            if payload == nil { payload = read(pb) }
        }
        pb.clearContents()
        if !saved.isEmpty { pb.writeObjects(saved) }
        return payload
    }

    static func read(_ pb: NSPasteboard) -> Payload? {
        let onlyFiles: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: onlyFiles) as? [URL], !urls.isEmpty {
            return .files(urls)
        }
        if let s = pb.string(forType: .string), !blank(s) { return .text(s) }
        return imageFile(pb)
    }

    static func imageFile(_ pb: NSPasteboard) -> Payload? {
        guard let image = NSImage(pasteboard: pb), let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]),
              let url = Temp.write(png, name: Temp.imageName) else { return nil }
        return .files([url])
    }

    // MARK: Right-click menus

    struct CopyItem {
        let element: AXUIElement
        let menu: AXUIElement
        let isImage: Bool
        let isLink: Bool
        var known: Payload?        // already read without copying
    }

    /// Frames of open menus in other apps, in top-left coordinates.
    static func menuWindows() -> [CGRect] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        let me = Int(ProcessInfo.processInfo.processIdentifier)
        var frames: [CGRect] = []
        for info in list {
            guard (info["kCGWindowLayer"] as? Int) == 101,       // the level macOS uses for menus
                  (info["kCGWindowOwnerPID"] as? Int) != me,
                  let dict = info["kCGWindowBounds"] as? NSDictionary,
                  let raw = CGRect(dictionaryRepresentation: dict as CFDictionary) else { continue }
            frames.append(raw)
        }
        return frames
    }

    /// Finds the menu that just opened at the pointer.
    static func openMenu(near mouse: NSPoint) -> AXUIElement? {
        let p = flip(CGRect(x: mouse.x, y: mouse.y, width: 0, height: 0)).origin
        var points: [CGPoint] = []
        for frame in menuWindows() where frame.insetBy(dx: -20, dy: -20).contains(p) {
            points.append(CGPoint(x: frame.midX, y: frame.minY + 18))
            points.append(CGPoint(x: frame.midX, y: frame.midY))
        }
        for (dx, dy) in [(14.0, 14.0), (-14.0, 14.0), (14.0, -14.0), (-14.0, -14.0)] {
            points.append(CGPoint(x: p.x + CGFloat(dx), y: p.y + CGFloat(dy)))
        }

        let everything = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(everything, 0.4)
        for point in points {
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(everything, Float(point.x), Float(point.y), &hit) == .success else { continue }
            var current = hit
            for _ in 0..<4 {
                guard let el = current else { break }
                if (attr(el, "AXRole") as? String) == "AXMenu" { return el }
                current = element(el, "AXParent")
            }
        }
        return nil
    }

    /// The most useful copy command in a menu: the image, then selected content, then a link.
    static func copyItem(in menu: AXUIElement) -> CopyItem? {
        let images = ["copy image", "copy photo", "copy picture", "копировать изображение", "скопировать изображение"]
        let plain = ["copy", "копировать", "скопировать"]
        let links = ["copy link address", "copy link", "копировать адрес ссылки", "копировать ссылку", "скопировать ссылку"]
        var best: (rank: Int, element: AXUIElement)?
        for item in children(menu).prefix(80) {
            guard let title = (attr(item, "AXTitle") as? String)?.lowercased() else { continue }
            let rank: Int
            if images.contains(title) { rank = 0 }
            else if plain.contains(title) || title.hasPrefix("copy \u{201C}") { rank = 1 }   // Finder: Copy “name”
            else if links.contains(title) { rank = 2 }
            else { continue }
            if (attr(item, "AXEnabled") as? Bool) == false { continue }
            if let b = best, b.rank <= rank { continue }
            best = (rank, item)
        }
        guard let b = best else { return nil }
        return CopyItem(element: b.element, menu: menu, isImage: b.rank == 0, isLink: b.rank == 2, known: nil)
    }

    static func press(_ item: CopyItem) async -> Payload? {
        if let payload = item.known {
            AXUIElementPerformAction(item.menu, "AXCancel" as CFString)
            return payload
        }
        return await capture(patience: 2.5, wantsImage: item.isImage) {
            _ = AXUIElementPerformAction(item.element, "AXPress" as CFString)
        }
    }

    static func finderSelection() -> [URL] {
        let script = """
        tell application "Finder"
            set pathList to ""
            repeat with f in (get selection)
                set pathList to pathList & POSIX path of (f as alias) & linefeed
            end repeat
            return pathList
        end tell
        """
        var error: NSDictionary?
        guard let out = NSAppleScript(source: script)?.executeAndReturnError(&error).stringValue else { return [] }
        return out.split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
    }
}

enum Temp {
    static let imageName = "Shared image.png"

    static func isOurImage(_ url: URL) -> Bool {
        url.lastPathComponent == imageName && url.path.contains("/PopShare/")
    }

    static func write(_ data: Data, name: String) -> URL? {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PopShare", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(name)
            try data.write(to: url)
            return url
        } catch {
            return nil
        }
    }

    static func clean() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PopShare", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }
}

// MARK: - Share targets

enum Target: String, CaseIterable {
    case airdrop = "AirDrop"
    case messages = "Messages"
    case whatsapp = "WhatsApp"
    case mail = "Mail"
    case notes = "Notes"
    case claude = "Claude"
    case brave = "Brave Search"
    case copy = "Copy"
    case more = "More…"

    static let whatsappID = "net.whatsapp.WhatsApp"
    static let messagesID = "com.apple.MobileSMS"
    static let mailID = "com.apple.mail"
    static let claudeID = "com.anthropic.claudefordesktop"
    static let braveID = "com.brave.Browser"

    @MainActor static func appIcon(_ bundleID: String) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    static func symbol(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }

    @MainActor var icon: NSImage? {
        switch self {
        case .airdrop: return NSSharingService(named: .sendViaAirDrop)?.image ?? Target.symbol("dot.radiowaves.up.forward")
        case .messages: return Target.appIcon("com.apple.MobileSMS") ?? Target.symbol("message.fill")
        case .whatsapp: return Target.appIcon(Target.whatsappID) ?? Target.symbol("phone.bubble.left.fill")
        case .mail: return Target.appIcon("com.apple.mail") ?? Target.symbol("envelope.fill")
        case .notes: return Target.appIcon("com.apple.Notes") ?? Target.symbol("note.text")
        case .claude: return Target.appIcon(Target.claudeID) ?? Target.symbol("sparkle")
        case .brave: return Target.appIcon(Target.braveID) ?? Target.symbol("magnifyingglass")
        case .copy: return Target.symbol("doc.on.doc")
        case .more: return Target.symbol("square.and.arrow.up")
        }
    }
}

// MARK: - The popup

final class BarButton: NSButton {
    var onClick: (() -> Void)?

    init(icon: NSImage?, name: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        title = ""
        let sized = icon?.copy() as? NSImage
        if let s = sized, !s.isTemplate { s.size = NSSize(width: 22, height: 22) }
        image = sized
        imagePosition = .imageOnly
        isBordered = false
        toolTip = name
        setAccessibilityLabel(name)
        wantsLayer = true
        layer?.cornerRadius = 7
        target = self
        action = #selector(BarButton.clicked)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
    }
    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = nil
    }
    @objc func clicked() { onClick?() }
}

@MainActor
final class Popup {
    let panel: NSPanel
    let background = NSVisualEffectView()
    private(set) var isMessage = false

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 40),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.allowsToolTipsWhenApplicationIsInactive = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        background.material = .popover
        background.state = .active
        background.blendingMode = .behindWindow
        background.wantsLayer = true
        background.layer?.cornerRadius = 11
        background.layer?.masksToBounds = true
        panel.contentView = background
    }

    /// `menu` is set when the bar goes beside an open right-click menu instead of a selection.
    /// `forFiles` leaves out the buttons that only work with text.
    func showButtons(at anchor: CGRect, menu: Bool = false, forFiles: Bool = false, onPick: @escaping (Target, NSView) -> Void) {
        clear()
        isMessage = false
        let hidden = Prefs.hiddenButtons
        var x: CGFloat = 4
        for target in Target.allCases where !hidden.contains(target.rawValue) && !(forFiles && target == .brave) {
            let button = BarButton(icon: target.icon, name: target.rawValue)
            button.frame.origin = NSPoint(x: x, y: 4)
            button.onClick = { [weak button] in
                if let b = button { onPick(target, b) }
            }
            background.addSubview(button)
            x += 34
        }
        if x == 4 { return }
        panel.level = menu ? .popUpMenu : .floating
        if menu {
            presentBeside(menu: anchor, size: NSSize(width: x + 2, height: 40))
        } else {
            present(size: NSSize(width: x + 2, height: 40), anchor: anchor)
        }
    }

    func showMessage(_ text: String, at anchor: CGRect) {
        clear()
        isMessage = true
        panel.level = .floating
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.sizeToFit()
        label.frame.origin = NSPoint(x: 12, y: (36 - label.frame.height) / 2)
        background.addSubview(label)
        present(size: NSSize(width: label.frame.width + 24, height: 36), anchor: anchor)
    }

    func hide() { panel.orderOut(nil) }

    func button(at point: NSPoint) -> BarButton? {
        let local = NSPoint(x: point.x - panel.frame.minX, y: point.y - panel.frame.minY)
        for view in background.subviews {
            if let b = view as? BarButton, b.frame.contains(local) { return b }
        }
        return nil
    }

    private func clear() {
        for view in Array(background.subviews) { view.removeFromSuperview() }
    }

    /// To the right of the selection. If there is no room, just below it.
    private func present(size: NSSize, anchor: CGRect) {
        let center = NSPoint(x: anchor.midX, y: anchor.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        var x = anchor.maxX + 8
        var y = anchor.midY - size.height / 2
        if x + size.width > area.maxX {
            x = area.maxX - size.width - 6
            y = anchor.minY - size.height - 8
            if y < area.minY { y = anchor.maxY + 8 }
        }
        place(size: size, x: x, y: y, in: area)
    }

    /// Right of the menu, level with its top. If there is no room, above it, then to its left.
    private func presentBeside(menu: CGRect, size: NSSize) {
        let center = NSPoint(x: menu.midX, y: menu.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        var x = menu.maxX + 6
        var y = menu.maxY - size.height
        if x + size.width > area.maxX {
            if menu.maxY + 6 + size.height <= area.maxY {
                x = min(menu.minX, area.maxX - size.width - 6)
                y = menu.maxY + 6
            } else {
                x = menu.minX - size.width - 6
            }
        }
        place(size: size, x: x, y: y, in: area)
    }

    private func place(size: NSSize, x wantedX: CGFloat, y wantedY: CGFloat, in area: NSRect) {
        let x = max(area.minX + 6, wantedX)
        let y = min(max(area.minY + 6, wantedY), area.maxY - size.height - 6)
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
        panel.invalidateShadow()
    }
}

// MARK: - Menu items that run a closure

final class MenuAction: NSMenuItem {
    private var run: () -> Void = {}

    convenience init(_ title: String, checked: Bool = false, run: @escaping () -> Void) {
        self.init(title: title, action: #selector(MenuAction.fire), keyEquivalent: "")
        self.run = run
        self.target = self
        self.state = checked ? .on : .off
    }

    @objc func fire() { run() }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate,
                         NSSharingServiceDelegate, NSSharingServicePickerDelegate {
    static weak var shared: AppDelegate?

    var popup: Popup!
    var statusItem: NSStatusItem!
    var monitors: [Any] = []
    var hotKey: EventHotKeyRef?

    var generation = 0                 // bumped on every mouse press; stale lookups give up
    var pressPoint = NSPoint.zero
    var pressWindow: (id: Int, frame: CGRect)?
    var pressDragCount = 0
    var lastFinderSelection: [URL] = []

    var pressWasOnMenu = false

    // Right-click mode: the bar sits beside another app's open menu.
    var menuItem: Reader.CopyItem?
    var clickTap: CFMachPort?
    var pressedButton: BarButton?
    var swallowNextUp = false

    var anchor = CGRect.zero
    var pickerOpen = false
    var activePicker: NSSharingServicePicker?
    var activeService: NSSharingService?
    var sourceApp: NSRunningApplication?
    var copying = false                // a clicked button is waiting for its copy
    var handoffID: String?             // the share continues in this app, so it must end up in front

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        Temp.clean()
        popup = Popup()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "square.and.arrow.up.circle.fill",
                                           accessibilityDescription: "PopShare")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 18, weight: .medium))
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        installEditMenu()
        askForAccessibility()
        Task { @MainActor in
            while !AXIsProcessTrusted() {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            self.start()
        }
    }

    /// Never visible, but without it Command-C and Command-V do not work inside share windows.
    func installEditMenu() {
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        let main = NSMenu()
        main.addItem(NSMenuItem())          // the app menu slot
        let holder = NSMenuItem()
        holder.submenu = edit
        main.addItem(holder)
        NSApp.mainMenu = main
    }

    func askForAccessibility() {
        let options: [String: Any] = ["AXTrustedCheckOptionPrompt": true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    func start() {
        watch(.leftMouseDown) { me, event in
            if event.modifierFlags.contains(.control) { me.rightDown() } else { me.mouseDown() }
        }
        watch(.leftMouseUp) { me, event in
            me.mouseUp(clicks: event.clickCount, shift: event.modifierFlags.contains(.shift))
        }
        watch(.keyDown) { me, event in
            if !event.modifierFlags.contains(.command) { me.hide() }
        }
        watch(.scrollWheel) { me, _ in me.hide() }
        watch(.rightMouseDown) { me, _ in me.rightDown() }

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(AppDelegate.appChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        registerHotKey()
        if !Prefs.store.bool(forKey: "welcomed") {
            Prefs.store.set(true, forKey: "welcomed")
            popup.showMessage("PopShare is on. Select some text.", at: mouseAnchor())
            hideMessageSoon(4)
        }
    }

    func watch(_ mask: NSEvent.EventTypeMask, _ handler: @escaping @MainActor (AppDelegate, NSEvent) -> Void) {
        let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { event in
            MainActor.assumeIsolated {
                if let me = AppDelegate.shared { handler(me, event) }
            }
        }
        if let m = monitor { monitors.append(m) }
    }

    @objc func appChanged(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app?.processIdentifier == ProcessInfo.processInfo.processIdentifier { return }
        pickerOpen = false
        if !popup.isMessage { popup.hide() }   // notes like "press Command-V" stay up while the app opens
    }

    // Control-Option-S shows the bar for whatever is selected, e.g. after Command-A.
    func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            MainActor.assumeIsolated { AppDelegate.shared?.hotKeyPressed() }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: 0x50534852, id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_S), UInt32(controlKey | optionKey), id,
                            GetApplicationEventTarget(), 0, &hotKey)
    }

    // MARK: Detecting a selection

    func hide() {
        if !pickerOpen { popup.hide() }
    }

    func mouseAnchor() -> CGRect {
        let p = NSEvent.mouseLocation
        return CGRect(x: p.x - 4, y: p.y - 10, width: 8, height: 20)
    }

    func windowFrame(id: Int? = nil) -> (id: Int, frame: CGRect)? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        let mouse = NSEvent.mouseLocation
        for info in list {
            guard (info["kCGWindowLayer"] as? Int) == 0,
                  let number = info["kCGWindowNumber"] as? Int,
                  let dict = info["kCGWindowBounds"] as? NSDictionary,
                  let raw = CGRect(dictionaryRepresentation: dict as CFDictionary) else { continue }
            if let wanted = id {
                if number == wanted { return (number, raw) }
            } else if Reader.flip(raw).contains(mouse) {
                return (number, raw)
            }
        }
        return nil
    }

    func mouseDown() {
        hide()
        menuItem = nil
        generation += 1
        pressPoint = NSEvent.mouseLocation
        pressWindow = windowFrame()
        let spot = Reader.flip(CGRect(origin: pressPoint, size: .zero)).origin
        pressWasOnMenu = Reader.menuWindows().contains { $0.contains(spot) }
        pressDragCount = NSPasteboard(name: .drag).changeCount
    }

    func mouseUp(clicks: Int, shift: Bool) {
        if pressWasOnMenu { return }     // choosing a menu item is not selecting
        guard Prefs.enabled, !pickerOpen,
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !Prefs.pausedApps.contains(app.bundleIdentifier ?? "") else { return }

        // Dragging a file or a piece of text somewhere is not selecting.
        if NSPasteboard(name: .drag).changeCount != pressDragCount { return }

        let current = generation
        let spot = mouseAnchor()

        if app.bundleIdentifier == "com.apple.finder" {
            guard Prefs.finder, clicks < 2 else { return }
            Task { @MainActor in
                // Wait long enough to know this is not a double-click to open.
                try? await Task.sleep(nanoseconds: 380_000_000)
                guard current == self.generation else { return }
                let files = Reader.finderSelection()
                let isNew = files != self.lastFinderSelection
                self.lastFinderSelection = files
                if isNew && !files.isEmpty && current == self.generation {
                    self.show(Selection(payload: .files(files), bounds: nil), at: spot, app: app)
                }
            }
            return
        }

        let end = NSEvent.mouseLocation
        let dragged = abs(end.x - pressPoint.x) + abs(end.y - pressPoint.y) > 4
        guard dragged || clicks >= 2 || shift else { return }

        // Moving or resizing a window is not selecting either.
        if dragged, let w = pressWindow, let now = windowFrame(id: w.id), now.frame != w.frame { return }

        let overArrow = pointerIsArrow()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 130_000_000)
            guard current == self.generation else { return }
            await self.lookUp(app: app, spot: spot, generation: current, overArrow: overArrow)
        }
    }

    func pointerIsArrow() -> Bool {
        guard let now = NSCursor.currentSystem else { return false }
        return now.hotSpot == NSCursor.arrow.hotSpot && now.image.size == NSCursor.arrow.image.size
    }

    // MARK: Right-click

    /// Lets the normal menu open, then puts the bar beside it if the menu can copy something.
    func rightDown() {
        hide()
        menuItem = nil
        generation += 1
        pressWasOnMenu = true          // a Control-click also ends in a left mouse up; ignore it
        guard Prefs.enabled, Prefs.rightClick, !pickerOpen,
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !Prefs.pausedApps.contains(app.bundleIdentifier ?? "") else { return }
        let current = generation
        let mouse = NSEvent.mouseLocation
        let spot = mouseAnchor()
        let link = Reader.link(at: mouse)
        Task { @MainActor in
            for _ in 0..<12 {
                try? await Task.sleep(nanoseconds: 60_000_000)
                guard current == self.generation else { return }
                guard let menu = Reader.openMenu(near: mouse) else { continue }
                guard var item = Reader.copyItem(in: menu) else { return }
                if item.isLink {
                    item.known = link
                } else if !item.isImage, case .found(let s) = Reader.viaAccessibility(app),
                          let b = s.bounds, b.insetBy(dx: -4, dy: -4).contains(mouse) {
                    item.known = s.payload     // the click was on the selected text itself
                }
                await self.showBar(besideMenu: Reader.rect(Reader.attr(menu, "AXFrame")) ?? spot,
                                   item: item, app: app, generation: current)
                return
            }
        }
    }

    func showBar(besideMenu frame: CGRect, item: Reader.CopyItem, app: NSRunningApplication, generation current: Int) async {
        guard let tap = makeClickTap() else { return }
        anchor = frame
        sourceApp = app
        menuItem = item
        pressedButton = nil
        popup.showButtons(at: frame, menu: true, forFiles: item.isImage) { [weak self] target, view in
            self?.pickFromMenu(target, view)
        }
        CGEvent.tapEnable(tap: tap, enable: true)

        // Go away together with the menu.
        let center = Reader.flip(frame).origin
        let probe = CGPoint(x: center.x + frame.width / 2, y: center.y + frame.height / 2)
        let canTrack = Reader.menuWindows().contains { $0.contains(probe) }
        while current == generation && popup.panel.isVisible {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if canTrack && pressedButton == nil && !Reader.menuWindows().contains(where: { $0.contains(probe) }) { break }
        }
        if current == generation {
            menuItem = nil
            popup.hide()
        }
        if menuItem == nil && !swallowNextUp { CGEvent.tapEnable(tap: tap, enable: false) }
    }

    /// While a menu is open, macOS treats any click outside it as "close the menu" and drops the click.
    /// This tap catches clicks on the bar first. It is switched on only while the bar is beside a menu.
    func makeClickTap() -> CFMachPort? {
        if let tap = clickTap { return tap }
        let mask = CGEventMask(1 << CGEventType.leftMouseDown.rawValue) | CGEventMask(1 << CGEventType.leftMouseUp.rawValue)
        let made = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                     eventsOfInterest: mask, callback: { _, type, event, _ in
            let swallow = MainActor.assumeIsolated { AppDelegate.shared?.tapped(type) ?? false }
            return swallow ? nil : Unmanaged.passUnretained(event)
        }, userInfo: nil)
        guard let tap = made else { return nil }
        CGEvent.tapEnable(tap: tap, enable: false)
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        clickTap = tap
        return tap
    }

    /// Returns true to keep the click away from everything else.
    func tapped(_ type: CGEventType) -> Bool {
        switch type {
        case .leftMouseDown:
            let point = NSEvent.mouseLocation
            guard menuItem != nil, popup.panel.isVisible, popup.panel.frame.contains(point) else { return false }
            pressedButton = popup.button(at: point)
            swallowNextUp = true
            return true
        case .leftMouseUp:
            guard swallowNextUp else { return false }
            swallowNextUp = false
            let button = pressedButton
            pressedButton = nil
            if let b = button, popup.button(at: NSEvent.mouseLocation) === b {
                Task { @MainActor in b.onClick?() }
            }
            return true
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if menuItem != nil, let tap = clickTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        default:
            return false
        }
    }

    func pickFromMenu(_ target: Target, _ view: NSView) {
        guard let item = menuItem else { return }
        menuItem = nil
        generation += 1                // stops showBar from hiding the bar when the menu closes
        let current = generation
        if let tap = clickTap { CGEvent.tapEnable(tap: tap, enable: false) }
        popup.panel.level = .floating
        Task { @MainActor in
            let payload = await Reader.press(item)
            guard current == self.generation else { return }
            if let p = payload {
                self.share(p, to: target, from: view)
            } else {
                self.tell("Could not copy that")
            }
        }
    }

    /// `overArrow` means the pointer was a plain arrow, so the drag was probably not over text.
    func lookUp(app: NSRunningApplication, spot: CGRect, generation current: Int, overArrow: Bool = false) async {
        var found: Selection?
        switch Reader.viaAccessibility(app) {
        case .found(let s): found = s
        case .nothing: return
        case .empty, .unknown:
            switch await Reader.askAgain(app) {
            case .found(let s): found = s
            case .nothing, .empty: return
            case .unknown:
                // Still no answer. Show the bar without copying; a click on a button copies.
                if IsSecureEventInputEnabled() || overArrow { return }
                found = Selection(payload: nil, bounds: nil)
            }
        }
        guard let selection = found, current == generation else { return }

        // Sit beside the text itself when it is a short run near the pointer, otherwise beside the pointer.
        var place = spot
        if let b = selection.bounds, b.height <= 60,
           b.insetBy(dx: -80, dy: -60).contains(NSPoint(x: spot.midX, y: spot.midY)) {
            place = b
        }
        show(selection, at: place, app: app)
    }

    func hotKeyPressed() {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        generation += 1
        let current = generation
        let spot = mouseAnchor()
        Task { @MainActor in
            var tries = 0
            while !NSEvent.modifierFlags.intersection([.control, .option]).isEmpty && tries < 60 {
                try? await Task.sleep(nanoseconds: 25_000_000)
                tries += 1
            }
            if app.bundleIdentifier == "com.apple.finder" {
                let files = Reader.finderSelection()
                if !files.isEmpty { self.show(Selection(payload: .files(files), bounds: nil), at: spot, app: app) }
                return
            }
            await self.lookUp(app: app, spot: spot, generation: current)
        }
    }

    func show(_ selection: Selection, at place: CGRect, app: NSRunningApplication) {
        anchor = place
        sourceApp = app
        var forFiles = false
        if case .files? = selection.payload { forFiles = true }
        popup.showButtons(at: place, forFiles: forFiles) { [weak self] target, view in
            guard let me = self else { return }
            if let payload = selection.payload {
                me.share(payload, to: target, from: view)
            } else {
                me.copyThenShare(to: target, from: view, app: app)
            }
        }
    }

    /// The only place a plain selection is copied, and only because a button was clicked.
    func copyThenShare(to target: Target, from view: NSView, app: NSRunningApplication) {
        guard !copying, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return }
        copying = true
        let current = generation
        Task { @MainActor in
            let payload = await Reader.viaCopy()
            self.copying = false
            guard current == self.generation else { return }
            if let p = payload {
                self.share(p, to: target, from: view)
            } else {
                self.tell("Nothing is selected")
            }
        }
    }

    // MARK: Sharing

    func share(_ payload: Payload, to target: Target, from view: NSView) {
        switch target {
        case .copy:
            putOnClipboard(payload)
            tell("Copied")

        case .whatsapp:
            shareToWhatsApp(payload)

        case .claude:
            shareToClaude(payload)

        case .brave:
            searchInBrave(payload)

        case .airdrop:
            var items = payload.shareItems
            // AirDrop takes files and links, not loose text, so text travels as a small .txt file.
            if case .text(let s) = payload, Payload.link(in: s) == nil {
                guard let url = Temp.write(Data(s.utf8), name: "Shared text.txt") else { return }
                items = [url]
            }
            perform(.sendViaAirDrop, items: items, payload: payload, appID: nil)

        case .messages:
            perform(.composeMessage, items: payload.shareItems, payload: payload, appID: Target.messagesID, handsOff: true)

        case .mail:
            shareToMail(payload)

        case .notes:
            perform(NSSharingService.Name("com.apple.Notes.SharingExtension"),
                    items: payload.shareItems, payload: payload, appID: "com.apple.Notes")

        case .more:
            let picker = NSSharingServicePicker(items: payload.shareItems)
            picker.delegate = self
            activePicker = picker
            pickerOpen = true
            NSApp.activate(ignoringOtherApps: true)
            picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        }
    }

    func perform(_ name: NSSharingService.Name, items: [Any], payload: Payload, appID: String?, handsOff: Bool = false) {
        if let service = NSSharingService(named: name), service.canPerform(withItems: items) {
            popup.hide()
            service.delegate = self
            activeService = service
            handoffID = handsOff ? appID : nil
            NSApp.activate(ignoringOtherApps: true)
            service.perform(withItems: items)
        } else if let id = appID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            putOnClipboard(payload)
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            tell("Copied. Press ⌘V to paste it in.")
        } else {
            tell("That is not available for this selection")
        }
    }

    /// Opens links or files in another app and brings that app to the front.
    func open(_ urls: [URL], in app: URL, payload: Payload) {
        popup.hide()
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: config) { _, error in
            guard error != nil else { return }
            Task { @MainActor in
                guard let me = AppDelegate.shared else { return }
                me.putOnClipboard(payload)
                me.tell("That did not open. Copied instead.")
            }
        }
    }

    static func encoded(_ s: String) -> String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return s.addingPercentEncoding(withAllowedCharacters: safe) ?? ""
    }

    /// Straight to Mail. The .composeEmail service goes to the default email app, which can be a browser.
    func shareToMail(_ payload: Payload) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Target.mailID) else {
            perform(.composeEmail, items: payload.shareItems, payload: payload, appID: nil)
            return
        }
        switch payload {
        case .text(let s):
            if let url = URL(string: "mailto:?body=" + AppDelegate.encoded(s)) { open([url], in: app, payload: payload) }
        case .files(let urls):
            open(urls, in: app, payload: payload)
        }
    }

    /// A new chat with the text filled in or the files attached. Nothing is sent.
    /// Claude has no way for other apps to offer a list of existing chats.
    func shareToClaude(_ payload: Payload) {
        let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Target.claudeID)
        switch payload {
        case .text(let s):
            guard let app = app else {
                popup.hide()
                if let url = URL(string: "https://claude.ai/new?q=" + AppDelegate.encoded(s)) { NSWorkspace.shared.open(url) }
                return
            }
            // Claude cuts link text off at 14,336 characters, so anything longer goes as a file.
            if s.utf16.count > 14_000 {
                if let file = Temp.write(Data(s.utf8), name: "Shared text.txt") { open([file], in: app, payload: payload) }
            } else if let url = URL(string: "claude://claude.ai/new?surface=chat&q=" + AppDelegate.encoded(s)) {
                open([url], in: app, payload: payload)
            }
        case .files(let urls):
            if let app = app {
                open(urls, in: app, payload: payload)
            } else {
                tell("Sharing files needs the Claude app")
            }
        }
    }

    /// Searches Brave Search in Brave, or in the default browser if Brave is missing. A lone link just opens.
    func searchInBrave(_ payload: Payload) {
        guard case .text(let s) = payload else {
            tell("Brave Search only takes text")
            return
        }
        let words = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let search = URL(string: "https://search.brave.com/search?q=" + AppDelegate.encoded(String(words.prefix(1500))))
        guard let url = Payload.link(in: s) ?? search else { return }
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Target.braveID) {
            open([url], in: app, payload: payload)
        } else {
            popup.hide()
            NSWorkspace.shared.open(url)
        }
    }

    /// WhatsApp opens pictures, videos and audio itself. Other files have to be pasted.
    static func whatsappOpens(_ url: URL) -> Bool {
        guard let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType else { return false }
        if type.conforms(to: .svg) { return false }
        return [UTType.image, .movie, .mp3, .mpeg4Audio].contains { type.conforms(to: $0) }
    }

    func shareToWhatsApp(_ payload: Payload) {
        let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Target.whatsappID)
        switch payload {
        case .text(let s):
            let text = AppDelegate.encoded(s)
            let base = appURL != nil ? "whatsapp://send?text=" : "https://web.whatsapp.com/send?text="
            popup.hide()
            if let url = URL(string: base + text) { NSWorkspace.shared.open(url) }
        case .files(let urls):
            if let app = appURL, urls.allSatisfy(AppDelegate.whatsappOpens) {
                open(urls, in: app, payload: payload)
                return
            }
            putOnClipboard(payload)
            if let url = appURL {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            } else if let url = URL(string: "https://web.whatsapp.com") {
                NSWorkspace.shared.open(url)
            }
            tell("Copied. Pick a chat and press ⌘V.")
        }
    }

    func putOnClipboard(_ payload: Payload) {
        let pb = NSPasteboard.general
        pb.clearContents()
        switch payload {
        case .text(let s): pb.setString(s, forType: .string)
        case .files(let urls):
            // One of our own temporary images: offer the picture as well as the file, so it pastes anywhere.
            if urls.count == 1, Temp.isOurImage(urls[0]), let png = try? Data(contentsOf: urls[0]) {
                let item = NSPasteboardItem()
                item.setData(png, forType: .png)
                item.setString(urls[0].absoluteString, forType: .fileURL)
                pb.writeObjects([item])
            } else {
                pb.writeObjects(urls.map { $0 as NSURL })
            }
        }
    }

    /// A short note where the bar was.
    func tell(_ text: String) {
        popup.showMessage(text, at: anchor)
        hideMessageSoon(text == "Copied" ? 0.8 : 4)
    }

    func hideMessageSoon(_ seconds: Double) {
        let current = generation
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if current == self.generation { self.hide() }
        }
    }

    /// Go back to the app the selection came from, unless the share carries on in another app.
    func finishSharing(failed: Bool = false) {
        activeService = nil
        let handoff = handoffID
        handoffID = nil
        if !failed, let id = handoff, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        } else {
            sourceApp?.activate(options: [])
        }
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        Task { @MainActor in AppDelegate.shared?.finishSharing() }
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        Task { @MainActor in AppDelegate.shared?.finishSharing(failed: true) }
    }

    nonisolated func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker,
                                          didChoose service: NSSharingService?) {
        Task { @MainActor in
            guard let me = AppDelegate.shared else { return }
            me.pickerOpen = false
            me.popup.hide()
        }
    }

    // MARK: Menu bar menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if !AXIsProcessTrusted() {
            menu.addItem(MenuAction("Allow Accessibility access…") {
                MainActor.assumeIsolated { AppDelegate.shared?.askForAccessibility() }
            })
            menu.addItem(.separator())
        }
        menu.addItem(MenuAction("Show when I select something", checked: Prefs.enabled) { Prefs.enabled.toggle() })
        menu.addItem(MenuAction("Show when I right-click", checked: Prefs.rightClick) { Prefs.rightClick.toggle() })
        menu.addItem(MenuAction("Show for files in Finder", checked: Prefs.finder) { Prefs.finder.toggle() })
        if let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier {
            menu.addItem(MenuAction("Pause in \(app.localizedName ?? id)", checked: Prefs.pausedApps.contains(id)) {
                Prefs.pausedApps = Prefs.toggle(id, in: Prefs.pausedApps)
            })
        }

        let buttons = NSMenu()
        for target in Target.allCases {
            let name = target.rawValue
            buttons.addItem(MenuAction(name, checked: !Prefs.hiddenButtons.contains(name)) {
                Prefs.hiddenButtons = Prefs.toggle(name, in: Prefs.hiddenButtons)
            })
        }
        let holder = NSMenuItem(title: "Buttons", action: nil, keyEquivalent: "")
        holder.submenu = buttons
        menu.addItem(holder)

        menu.addItem(.separator())
        let atLogin = SMAppService.mainApp.status == .enabled
        menu.addItem(MenuAction("Open at login", checked: atLogin) {
            if atLogin { try? SMAppService.mainApp.unregister() } else { try? SMAppService.mainApp.register() }
        })
        let hint = NSMenuItem(title: "Shortcut: ⌃⌥S", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit PopShare", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }
}

@main
struct PopShare {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

import AppKit
import ApplicationServices
import UserNotifications

// The rosette mark in a 32×32 box with y pointing down: a scalloped seal
// with a display and its stand cut out, and the display's left-half window
// filled back in.
enum Mark {
    static func seal() -> NSBezierPath {
        let path = NSBezierPath()
        let bumps = 12.0, radius = 12.9, bump = 1.6, steps = 144
        for i in 0...steps {
            let a = 2 * Double.pi * Double(i) / Double(steps)
            let r = radius + bump * abs(cos(bumps * a / 2))
            let point = NSPoint(x: 16 + r * sin(a), y: 16 - r * cos(a))
            i == 0 ? path.move(to: point) : path.line(to: point)
        }
        path.close()
        path.append(NSBezierPath(roundedRect: NSRect(x: 8.8, y: 10.2, width: 14.4, height: 9.6), xRadius: 1.4, yRadius: 1.4))
        path.append(NSBezierPath(roundedRect: NSRect(x: 13.6, y: 21.1, width: 4.8, height: 1.7), xRadius: 0.85, yRadius: 0.85))
        path.windingRule = .evenOdd
        return path
    }

    static func window() -> NSBezierPath {
        NSBezierPath(roundedRect: NSRect(x: 10.6, y: 12, width: 5.4, height: 6), xRadius: 0.5, yRadius: 0.5)
    }

    static func fill(in transform: NSAffineTransform) {
        for path in [seal(), window()] {
            path.transform(using: transform as AffineTransform)
            path.fill()
        }
    }

    // A template image: macOS tints it for the menu bar, so state is drawn
    // as shape only.
    static func statusImage(badge: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current else { return false }
            let scale = NSAffineTransform()
            scale.scale(by: 18.0 / 32.0)
            NSColor.black.setFill()
            fill(in: scale)
            if badge {
                ctx.compositingOperation = .destinationOut
                NSBezierPath(ovalIn: NSRect(x: 11.5, y: -0.5, width: 7, height: 7)).fill()
                ctx.compositingOperation = .sourceOver
                NSBezierPath(ovalIn: NSRect(x: 12.75, y: 0.75, width: 4.5, height: 4.5)).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    // The Graphite app icon at the macOS icon grid: an 824/1024 rounded
    // square centred on the canvas.
    static func appIcon(pixels: Int) -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let canvas = CGFloat(pixels)
        let side = canvas * 824 / 1024
        let origin = (canvas - side) / 2
        let tile = NSBezierPath(roundedRect: NSRect(x: origin, y: origin, width: side, height: side),
                                xRadius: side * 0.225, yRadius: side * 0.225)
        let gradient = NSGradient(starting: NSColor(srgbRed: 0x3a / 255, green: 0x3d / 255, blue: 0x45 / 255, alpha: 1),
                                  ending: NSColor(srgbRed: 0x16 / 255, green: 0x17 / 255, blue: 0x1b / 255, alpha: 1))
        gradient?.draw(in: tile, angle: -70)
        let markSide = side * 0.6875
        let transform = NSAffineTransform()
        transform.translateX(by: (canvas - markSide) / 2, yBy: (canvas + markSide) / 2)
        transform.scaleX(by: markSide / 32, yBy: -markSide / 32)
        NSColor(srgbRed: 0xf2 / 255, green: 0xf1 / 255, blue: 0xee / 255, alpha: 1).setFill()
        fill(in: transform)
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    static func writeIconset(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let suffix = scale == 1 ? "" : "@2x"
                guard let png = appIcon(pixels: points * scale)?.representation(using: .png, properties: [:]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                try png.write(to: directory.appendingPathComponent("icon_\(points)x\(points)\(suffix).png"))
            }
        }
    }
}

struct Profile {
    enum Fit: String { case current, ready, mismatch }
    let name: String
    let displays: Int
    let hasApps: Bool
    let fit: Fit

    // One row of `screenstamp list --long`.
    init?(row: Substring) {
        let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 4, let displays = Int(fields[1]), let fit = Fit(rawValue: String(fields[3])) else { return nil }
        name = String(fields[0])
        self.displays = displays
        hasApps = fields[2] == "yes"
        self.fit = fit
    }
}

struct Result {
    let status: Int32
    let output: String
    let error: String

    var message: String {
        let lines = error.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let last = lines.last ?? "exited with status \(status)"
        return last.hasPrefix("screenstamp: ") ? String(last.dropFirst("screenstamp: ".count)) : last
    }
}

// Runs the installed CLI, so the menu and the terminal share profiles,
// validation and the display-count check.
func screenstamp(_ arguments: [String]) -> Result {
    let process = Process()
    if let command = ProcessInfo.processInfo.environment["SCREENSTAMP_BIN"], !command.isEmpty {
        process.executableURL = URL(fileURLWithPath: command)
        process.arguments = arguments
    } else {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["screenstamp"] + arguments
    }
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    process.standardInput = FileHandle.nullDevice
    do { try process.run() } catch {
        return Result(status: -1, output: "", error: "could not run screenstamp: \(error.localizedDescription)")
    }
    var errorData = Data()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        errorData = err.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }
    let outputData = out.fileHandleForReading.readDataToEndOfFile()
    group.wait()
    process.waitUntilExit()
    return Result(status: process.terminationStatus,
                  output: String(decoding: outputData, as: UTF8.self),
                  error: String(decoding: errorData, as: UTF8.self))
}

let validName = try! NSRegularExpression(pattern: "^[A-Za-z0-9][A-Za-z0-9._-]*$")

func isValidName(_ name: String) -> Bool {
    validName.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
}

@main
final class App: NSObject, NSApplicationDelegate, NSMenuDelegate, NSTextFieldDelegate, UNUserNotificationCenterDelegate {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.count == 3, arguments[1] == "--write-iconset" {
            do {
                try Mark.writeIconset(to: URL(fileURLWithPath: arguments[2]))
                exit(0)
            } catch {
                FileHandle.standardError.write("could not write iconset: \(error)\n".data(using: .utf8)!)
                exit(1)
            }
        }
        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let menu = NSMenu()
    var profiles: [Profile] = []
    var listError: String?
    var running: String?
    var lastError: String?
    var errorUnseen = false
    var pulse: Timer?
    var refreshPending = false

    var saveHint: NSTextField?
    var saveAlert: NSAlert?

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        updateIcon()
        refresh()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert]) { _, _ in }
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screensChanged),
                                                          name: NSWorkspace.didWakeNotification, object: nil)
    }

    // Display changes arrive in bursts while macOS reconfigures; one refresh
    // after they settle is enough.
    @objc func screensChanged() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            self.refreshPending = false
            self.refresh()
        }
    }

    func refresh() {
        DispatchQueue.global().async {
            let result = screenstamp(["list", "--long"])
            DispatchQueue.main.async {
                if result.status == 0 {
                    self.profiles = result.output.split(separator: "\n").compactMap(Profile.init(row:))
                    self.listError = nil
                } else {
                    self.listError = result.message
                }
            }
        }
    }

    func updateIcon() {
        guard let button = statusItem.button else { return }
        button.image = Mark.statusImage(badge: !AXIsProcessTrusted())
        button.setAccessibilityLabel("Screenstamp")
        if running != nil {
            if pulse == nil {
                pulse = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: true) { _ in
                    button.alphaValue = button.alphaValue < 1 ? 1 : 0.35
                }
            }
        } else {
            pulse?.invalidate()
            pulse = nil
            button.alphaValue = errorUnseen ? 0.5 : 1
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        errorUnseen = false
        updateIcon()
        menu.removeAllItems()
        let trusted = AXIsProcessTrusted()
        let busy = running != nil

        if !trusted {
            menu.addItem(item("Allow Accessibility…", #selector(grantAccess)))
            menu.addItem(.separator())
        }
        if let running {
            menu.addItem(disabled(running))
            menu.addItem(.separator())
        } else if let lastError {
            let line = disabled(lastError.count > 70 ? String(lastError.prefix(69)) + "…" : lastError)
            line.toolTip = lastError
            menu.addItem(line)
            menu.addItem(.separator())
        }

        if let listError {
            menu.addItem(disabled(listError))
        } else if profiles.isEmpty {
            menu.addItem(disabled("No layouts"))
        }
        for (index, profile) in profiles.enumerated() {
            let key = index < 9 ? "\(index + 1)" : ""
            let load = item(profile.name, #selector(load(_:)), key: key)
            load.representedObject = profile.name
            load.isEnabled = !busy && profile.fit != .mismatch
            if profile.fit == .mismatch {
                load.attributedTitle = titled(profile.name, note: "\(profile.displays) display\(profile.displays == 1 ? "" : "s")")
            }
            menu.addItem(load)

            // Shown in place of the profile while Option is held.
            let apps = item(profile.name, #selector(loadApps(_:)), key: key)
            apps.attributedTitle = titled(profile.name, note: profile.hasApps ? "apps only" : "no apps")
            apps.representedObject = profile.name
            apps.keyEquivalentModifierMask = [.command, .option]
            apps.isAlternate = true
            apps.isEnabled = !busy && profile.hasApps
            menu.addItem(apps)
        }

        menu.addItem(.separator())
        let save = item("Save Layout…", #selector(save), key: "s")
        save.isEnabled = !busy
        menu.addItem(save)
        menu.addItem(.separator())
        menu.addItem(item("Quit Screenstamp", #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))
    }

    func item(_ title: String, _ action: Selector, key: String = "", target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target ?? self
        return item
    }

    func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    func titled(_ name: String, note: String) -> NSAttributedString {
        let title = NSMutableAttributedString(string: name, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        title.append(NSAttributedString(string: "   " + note, attributes: [
            .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        return title
    }

    @objc func load(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        perform(["load", name], name: name, running: "Loading \(name)…", done: "Loaded")
    }

    @objc func loadApps(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        perform(["load-apps", name], name: name, running: "Placing \(name) apps…", done: "Apps placed")
    }

    @objc func save() {
        let current = profiles.first { $0.fit == .current }?.name ?? ""
        guard let name = promptForName(suggesting: current) else { return }
        perform(["save", name], name: name, running: "Saving \(name)…", done: "Saved")
    }

    func perform(_ arguments: [String], name: String, running description: String, done: String) {
        running = description
        updateIcon()
        DispatchQueue.global().async {
            let result = screenstamp(arguments)
            DispatchQueue.main.async {
                self.running = nil
                if result.status == 0 {
                    self.lastError = nil
                    self.errorUnseen = false
                    self.notify(name, done)
                } else {
                    self.lastError = result.message
                    self.errorUnseen = true
                    self.notify(name, result.message)
                }
                self.updateIcon()
                self.refresh()
            }
        }
    }

    // One notification at a time: each result replaces the previous one.
    func notify(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "result", content: content, trigger: nil))
    }

    // The app has no windows, so macOS would otherwise hold banners back
    // while the save prompt has it frontmost.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    func promptForName(suggesting suggestion: String) -> String? {
        let alert = NSAlert()
        alert.messageText = "Save Layout"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(string: suggestion)
        field.placeholderString = "office"
        field.delegate = self
        let hint = NSTextField(wrappingLabelWithString: "")
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [field, hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.frame = NSRect(x: 0, y: 0, width: 260, height: 58)
        field.widthAnchor.constraint(equalToConstant: 260).isActive = true
        hint.widthAnchor.constraint(equalToConstant: 260).isActive = true
        alert.accessoryView = stack
        alert.window.initialFirstResponder = field

        saveAlert = alert
        saveHint = hint
        describe(name: suggestion)
        defer { saveAlert = nil; saveHint = nil }

        NSApp.activate(ignoringOtherApps: true)
        while alert.runModal() == .alertFirstButtonReturn {
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            if isValidName(name) { return name }
            describe(name: name)
        }
        return nil
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        describe(name: field.stringValue.trimmingCharacters(in: .whitespaces))
    }

    // The button carries the outcome: Replace for an existing name, disabled
    // for a name the CLI would reject.
    func describe(name: String) {
        guard let hint = saveHint, let button = saveAlert?.buttons.first else { return }
        let valid = isValidName(name)
        button.isEnabled = valid
        button.title = profiles.contains(where: { $0.name == name }) ? "Replace" : "Save"
        hint.stringValue = valid || name.isEmpty ? "" : "Letters, numbers, . _ -"
    }

    @objc func grantAccess() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

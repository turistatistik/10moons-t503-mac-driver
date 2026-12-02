// T503 Driver — a userspace macOS driver for the 10moons T503 drawing tablet.
//
// How it works
// - The tablet (USB 08F2:6811, "SZ PING-IT INC.") is a standard HID pen digitizer, so macOS
//   already moves the cursor with it. It never reports the tip as clicking to macOS, though,
//   and by default its axes are rotated 90°.
// - The tablet rotates itself when sent feature report 8: 08 06 00 00… = landscape,
//   08 06 00 01… = portrait (the same command 10moons' own old Mac driver sends).
// - Its pen reports (ID 5) are: [05] [status] [A lo] [A hi] [B lo] [B hi] [pressure lo] [pressure hi]
//   status 0xC0 = hovering, 0xC1 = tip touching, 0x80 = leaving range; pressure 0…2047.
// - So: we let macOS move the cursor, and while the tip touches we post the mouse-down /
//   drag / mouse-up events with pressure at the cursor's position. macOS's own move events
//   are held back during a stroke so apps see one clean drag.
// - Tablet/pen buttons arrive as keyboard reports (ID 2) with built-in shortcuts (Shift, Alt,
//   Space, Tab, Ctrl+Shift+2). We silence those for this tablet only and do whatever action
//   the user assigned in the Buttons menu.

import AppKit
import ApplicationServices
import IOKit.hid
import ServiceManagement

/// Tag put on every event we post, so the filter can tell ours from macOS's.
let ourEventMark: Int64 = 0x7503_7503

func log(_ msg: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/T503Driver.log")
    let line = "\(Date()) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    else { try? line.write(to: url, atomically: true, encoding: .utf8) }
}

// MARK: - Settings

enum Orientation: Int, CaseIterable {
    case landscape = 0, portrait = 1
    var title: String { self == .landscape ? "Landscape (wide)" : "Portrait (tall)" }
}

enum PressureFeel: Int, CaseIterable {
    case soft = 0, normal, firm
    var title: String { ["Soft (light touch = more ink)", "Normal", "Firm (press harder for ink)"][rawValue] }
    var gamma: Double { [0.6, 1.0, 1.6][rawValue] }
}

final class Settings {
    private let d = UserDefaults.standard
    var enabled: Bool { get { d.object(forKey: "enabled") as? Bool ?? true } set { d.set(newValue, forKey: "enabled") } }
    var orientation: Orientation {
        get { Orientation(rawValue: d.object(forKey: "orientation") as? Int ?? 0) ?? .landscape }
        set { d.set(newValue.rawValue, forKey: "orientation") }
    }
    var pressure: PressureFeel {
        get { PressureFeel(rawValue: d.object(forKey: "pressure") as? Int ?? 1) ?? .normal }
        set { d.set(newValue.rawValue, forKey: "pressure") }
    }
}

// MARK: - Pen: clicks and pressure

final class PenOutput {
    static let pressureMax = 2047.0

    let settings: Settings
    private let source = CGEventSource(stateID: .hidSystemState)
    private(set) var tipDown = false
    /// Device ID macOS gives the tablet in its own tablet events; we reuse it so apps see one pen.
    var nativeDeviceID: Int64 = 0
    private var lastDownTime: TimeInterval = 0
    private var lastDownPoint = CGPoint.zero
    private var clickCount = 1

    init(settings: Settings) { self.settings = settings }

    private func curvedPressure(_ raw: Int) -> Double {
        let p = min(max(Double(raw) / Self.pressureMax, 0), 1)
        return max(pow(p, settings.pressure.gamma), 0.01)
    }

    private var cursor: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    /// Where the pen is, from its own coordinates (0…4096 on both axes, already rotated by the
    /// tablet), mapped over the screen the stroke started on.
    private var strokeScreen = CGRect.zero
    private var strokeOffset = CGPoint.zero
    private var dragsThisStroke = 0

    private func mapped(a: Int, b: Int) -> CGPoint {
        CGPoint(x: strokeScreen.minX + Double(a) / 4096 * strokeScreen.width,
                y: strokeScreen.minY + Double(b) / 4096 * strokeScreen.height)
    }

    /// Point for this report during a stroke: our own mapping, shifted so the stroke starts
    /// exactly where the cursor was (no jump), and kept on screen.
    private func strokePoint(a: Int, b: Int) -> CGPoint {
        let m = mapped(a: a, b: b)
        let r = strokeScreen
        return CGPoint(x: min(max(m.x + strokeOffset.x, r.minX), r.maxX - 1),
                       y: min(max(m.y + strokeOffset.y, r.minY), r.maxY - 1))
    }

    private func screen(containing p: CGPoint) -> CGRect {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        var count: UInt32 = 0
        CGGetDisplaysWithPoint(p, 8, &ids, &count)
        return CGDisplayBounds(count > 0 ? ids[0] : CGMainDisplayID())
    }

    func handle(status: UInt8, a: Int, b: Int, rawPressure: Int) {
        let touching = status & 0x01 != 0
        if touching && !tipDown {
            tipDown = true
            let p = cursor
            strokeScreen = screen(containing: p)
            let m = mapped(a: a, b: b)
            strokeOffset = CGPoint(x: p.x - m.x, y: p.y - m.y)
            dragsThisStroke = 0
            let now = ProcessInfo.processInfo.systemUptime
            let near = hypot(p.x - lastDownPoint.x, p.y - lastDownPoint.y) < 6
            clickCount = (now - lastDownTime < NSEvent.doubleClickInterval && near) ? clickCount + 1 : 1
            lastDownTime = now; lastDownPoint = p
            post(.leftMouseDown, at: p, a: a, b: b, pressure: curvedPressure(rawPressure))
            log("stroke start at \(Int(p.x)),\(Int(p.y)) raw \(a),\(b) offset \(Int(strokeOffset.x)),\(Int(strokeOffset.y))")
        } else if touching {
            let p = strokePoint(a: a, b: b)
            dragsThisStroke += 1
            post(.leftMouseDragged, at: p, a: a, b: b, pressure: curvedPressure(rawPressure))
        } else if tipDown {
            tipDown = false
            let p = strokePoint(a: a, b: b)
            post(.leftMouseUp, at: p, a: a, b: b, pressure: 0)
            log("stroke end at \(Int(p.x)),\(Int(p.y)) after \(dragsThisStroke) drag events")
        }
    }

    /// Release the button if it is held (tablet unplugged, driver paused, quitting).
    func reset() {
        if tipDown { tipDown = false; post(.leftMouseUp, at: cursor, a: 0, b: 0, pressure: 0) }
    }

    private func post(_ type: CGEventType, at p: CGPoint, a: Int, b: Int, pressure: Double) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
        e.setIntegerValueField(.mouseEventSubtype, value: Int64(CGEventMouseSubtype.tabletPoint.rawValue))
        e.setDoubleValueField(.mouseEventPressure, value: pressure)
        e.setIntegerValueField(.tabletEventPointX, value: Int64(a))
        e.setIntegerValueField(.tabletEventPointY, value: Int64(b))
        e.setDoubleValueField(.tabletEventPointPressure, value: pressure)
        e.setIntegerValueField(.tabletEventDeviceID, value: nativeDeviceID)
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        e.setIntegerValueField(.eventSourceUserData, value: ourEventMark)
        e.post(tap: .cghidEventTap)
    }
}

// MARK: - Hold back macOS's own pen events during a stroke

/// While the tip is down, macOS keeps sending plain "moved" events for the pen (it never sees
/// the click). Apps would see those mixed into our drag, so we drop them for the duration of
/// the stroke. The cursor itself still moves. Mouse and trackpad events are never touched.
final class NativePenFilter {
    private var tap: CFMachPort?
    private let pen: PenOutput

    init(pen: PenOutput) { self.pen = pen }

    func start() -> Bool {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .tabletPointer, .tabletProximity]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: { _, type, event, ctx in
            Unmanaged<NativePenFilter>.fromOpaque(ctx!).takeUnretainedValue().filter(type, event)
        }, userInfo: ctx) else { return false }
        self.tap = tap
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func filter(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == ourEventMark { return Unmanaged.passUnretained(event) }

        if type == .tabletProximity, event.getIntegerValueField(.tabletProximityEventVendorID) == 0x08F2 {
            pen.nativeDeviceID = event.getIntegerValueField(.tabletProximityEventDeviceID)
        }
        let isTablet = type == .tabletPointer || type == .tabletProximity
            || event.getIntegerValueField(.mouseEventSubtype) == Int64(CGEventMouseSubtype.tabletPoint.rawValue)
        return (isTablet && pen.tipDown) ? nil : Unmanaged.passUnretained(event)
    }
}

// MARK: - Buttons (tablet keys + second pen button)

/// The physical buttons we can reassign. The tablet sends them as keyboard reports (ID 2) with
/// the Windows shortcuts it has built in; the pen's second button may also arrive as the
/// "eraser" bit of the pen report.
enum ButtonID: String, CaseIterable {
    case pen2, tab1, tab2, tab3, tab4
    var title: String {
        switch self {
        case .pen2: return "Pen button (the non-right-click one)"
        case .tab1: return "Tablet button 1"
        case .tab2: return "Tablet button 2"
        case .tab3: return "Tablet button 3"
        case .tab4: return "Tablet button 4"
        }
    }
    var factory: String {
        switch self {
        case .pen2: return "Ctrl+Shift+2"
        case .tab1: return "Shift"
        case .tab2: return "Alt"
        case .tab3: return "Space"
        case .tab4: return "Tab"
        }
    }
}

/// What a button does. Stored as a string in UserDefaults.
struct ButtonAction: Equatable {
    enum Kind: String { case none, right, middle, key, mod }
    var kind: Kind
    var keyCode: CGKeyCode = 0
    var flags: UInt64 = 0
    var name: String

    var encoded: String { "\(kind.rawValue)|\(keyCode)|\(flags)|\(name)" }
    init(kind: Kind, keyCode: CGKeyCode = 0, flags: CGEventFlags = [], name: String) {
        self.kind = kind; self.keyCode = keyCode; self.flags = flags.rawValue; self.name = name
    }
    init?(encoded s: String) {
        let p = s.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard p.count == 4, let k = Kind(rawValue: p[0]), let c = UInt16(p[1]), let f = UInt64(p[2]) else { return nil }
        kind = k; keyCode = c; flags = f; name = p[3]
    }

    static func key(_ code: CGKeyCode, _ flags: CGEventFlags = [], _ name: String) -> ButtonAction { .init(kind: .key, keyCode: code, flags: flags, name: name) }
    static func hold(_ code: CGKeyCode, _ flag: CGEventFlags, _ name: String) -> ButtonAction { .init(kind: .mod, keyCode: code, flags: flag, name: name) }

    static let nothing = ButtonAction(kind: .none, name: "Do nothing")
    static let presets: [ButtonAction] = [
        .nothing,
        .init(kind: .right, name: "Right click"),
        .init(kind: .middle, name: "Middle click"),
        .key(6, .maskCommand, "Undo (⌘Z)"),
        .key(6, [.maskCommand, .maskShift], "Redo (⇧⌘Z)"),
        .key(49, [], "Hold Space (pan canvas)"),
        .hold(56, .maskShift, "Hold ⇧ Shift"),
        .hold(58, .maskAlternate, "Hold ⌥ Option (color picker)"),
        .hold(55, .maskCommand, "Hold ⌘ Command"),
        .key(24, .maskCommand, "Zoom in (⌘+)"),
        .key(27, .maskCommand, "Zoom out (⌘−)"),
        .key(33, [], "Smaller brush ( [ )"),
        .key(30, [], "Bigger brush ( ] )"),
        .key(11, [], "Brush tool (B)"),
        .key(14, [], "Eraser tool (E)"),
        .key(48, [], "Tab"),
        .key(1, .maskCommand, "Save (⌘S)"),
    ]
    /// Krita's default shortcuts (Krita on macOS reads ⌘ where Windows uses Ctrl).
    static let krita: [ButtonAction] = [
        .key(49, .maskShift, "Hold ⇧Space (rotate canvas)"),
        .key(21, [], "Rotate canvas left (4)"),
        .key(22, [], "Rotate canvas right (6)"),
        .key(23, [], "Reset rotation (5)"),
        .key(46, [], "Mirror canvas (M)"),
        .key(18, [], "Zoom to 100% (1)"),
        .key(19, [], "Fit page to window (2)"),
        .key(7, [], "Swap colors (X)"),
        .key(2, [], "Reset to black & white (D)"),
        .key(37, [], "Lighter color (L)"),
        .key(40, [], "Darker color (K)"),
        .key(31, [], "More opacity (O)"),
        .key(34, [], "Less opacity (I)"),
        .key(44, [], "Previous brush preset ( / )"),
        .key(35, [], "Color sampler tool (P)"),
        .key(3, [], "Fill tool (F)"),
        .key(5, [], "Gradient tool (G)"),
        .key(9, [], "Line tool (V)"),
        .key(17, [], "Move tool (T)"),
        .key(17, .maskCommand, "Transform (⌘T)"),
        .key(15, .maskCommand, "Rectangle select (⌘R)"),
        .key(0, .maskCommand, "Select all (⌘A)"),
        .key(0, [.maskCommand, .maskShift], "Deselect (⇧⌘A)"),
        .key(51, .maskShift, "Fill with foreground (⇧⌫)"),
        .key(51, [], "Clear layer (⌫)"),
        .key(38, .maskCommand, "Duplicate layer (⌘J)"),
        .key(14, .maskCommand, "Merge layer down (⌘E)"),
    ]
    static let functionKeys: [ButtonAction] = zip(1...12, [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111] as [CGKeyCode])
        .map { .key($1, [], "F\($0)") }

    static func defaultFor(_ id: ButtonID) -> ButtonAction {
        switch id {
        case .pen2: return presets[3]                 // Undo, like the Windows default
        case .tab1: return presets[6]                 // Hold Shift
        case .tab2: return presets[7]                 // Hold Option (Alt)
        case .tab3: return presets[5]                 // Hold Space
        case .tab4: return presets[15]                // Tab
        }
    }
}

extension Settings {
    func action(for id: ButtonID) -> ButtonAction {
        (UserDefaults.standard.string(forKey: "button.\(id.rawValue)")).flatMap(ButtonAction.init(encoded:)) ?? .defaultFor(id)
    }
    func setAction(_ a: ButtonAction, for id: ButtonID) {
        UserDefaults.standard.set(a.encoded, forKey: "button.\(id.rawValue)")
    }
}

final class ButtonHandler {
    let settings: Settings
    private let source = CGEventSource(stateID: .hidSystemState)
    private var pressed: Set<ButtonID> = []
    private(set) var lastPressed: ButtonID?

    init(settings: Settings) { self.settings = settings }

    /// Keyboard report: [02, modifiers, reserved, key1…key5]
    func handleKeyboard(_ r: [UInt8]) {
        guard r.count >= 4 else { return }
        log("button report: " + r.map { String(format: "%02x", $0) }.joined(separator: " "))
        let mods = r[1]
        let keys = Set(r[3...])
        var now: Set<ButtonID> = []
        if keys.contains(0x1F) { now.insert(.pen2) }   // pen button: Ctrl+Shift+2
        else {
            if mods & 0x22 != 0 { now.insert(.tab1) }   // Shift
            if mods & 0x44 != 0 { now.insert(.tab2) }   // Alt
        }
        if keys.contains(0x2C) { now.insert(.tab3) }    // Space
        if keys.contains(0x2B) { now.insert(.tab4) }    // Tab
        update(keyboardButtons: now)
    }

    private var keyboardHeld: Set<ButtonID> = []
    private var eraserHeld = false

    private func update(keyboardButtons now: Set<ButtonID>) {
        keyboardHeld = now
        apply()
    }

    /// The pen report's eraser bit (0x04) — another way the second pen button can show up.
    func handlePenStatus(_ status: UInt8) {
        let e = status & 0x04 != 0
        if e != eraserHeld { log(String(format: "pen status %02x", status)); eraserHeld = e; apply() }
    }

    private func apply() {
        var now = keyboardHeld
        if eraserHeld { now.insert(.pen2) }
        for id in now.subtracting(pressed) { lastPressed = id; perform(settings.action(for: id), down: true) }
        for id in pressed.subtracting(now) { perform(settings.action(for: id), down: false) }
        pressed = now
    }

    func reset() {
        for id in pressed { perform(settings.action(for: id), down: false) }
        pressed = []; keyboardHeld = []; eraserHeld = false
    }

    private func perform(_ a: ButtonAction, down: Bool) {
        switch a.kind {
        case .none: return
        case .right, .middle:
            let loc = CGEvent(source: nil)?.location ?? .zero
            let type: CGEventType = a.kind == .right ? (down ? .rightMouseDown : .rightMouseUp) : (down ? .otherMouseDown : .otherMouseUp)
            guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: loc,
                                  mouseButton: a.kind == .right ? .right : .center) else { return }
            e.setIntegerValueField(.eventSourceUserData, value: ourEventMark)
            e.post(tap: .cghidEventTap)
        case .key:
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: a.keyCode, keyDown: down) else { return }
            e.flags = CGEventFlags(rawValue: a.flags)
            e.setIntegerValueField(.eventSourceUserData, value: ourEventMark)
            e.post(tap: .cghidEventTap)
        case .mod:
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: a.keyCode, keyDown: down) else { return }
            e.type = .flagsChanged
            e.flags = down ? CGEventFlags(rawValue: a.flags) : []
            e.setIntegerValueField(.eventSourceUserData, value: ourEventMark)
            e.post(tap: .cghidEventTap)
        }
    }

    /// Stop the tablet's built-in keys (Shift, Alt, Ctrl, Space, Tab, 2) from reaching macOS
    /// directly, for this tablet only, so a button does just what it is assigned. Uses hidutil's
    /// per-device key remapping; the raw reports we read are not affected.
    static func silenceTabletKeys(_ on: Bool) {
        let usages: [UInt64] = [0xE0, 0xE1, 0xE2, 0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0x2C, 0x2B, 0x1F]
        let mapping = on
            ? "[" + usages.map { "{\"HIDKeyboardModifierMappingSrc\":\(0x7_0000_0000 | $0),\"HIDKeyboardModifierMappingDst\":\(0x7_0000_0000)}" }.joined(separator: ",") + "]"
            : "[]"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        p.arguments = ["property", "--matching", "{\"VendorID\":2290,\"ProductID\":26641}", "--set", "{\"UserKeyMapping\":\(mapping)}"]
        p.standardOutput = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); log("silence tablet keys \(on): exit \(p.terminationStatus)") }
        catch { log("hidutil failed: \(error)") }
    }
}

/// A small window that records the next key combination the user presses.
final class ShortcutRecorder: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var monitor: Any?
    private var completion: ((ButtonAction?) -> Void)?

    func record(for title: String, completion: @escaping (ButtonAction?) -> Void) {
        self.completion = completion
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 110), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Set shortcut"
        w.isReleasedWhenClosed = false
        w.delegate = self
        let label = NSTextField(wrappingLabelWithString: "Press the key or shortcut for “\(title)” now.\n(Esc to cancel)")
        label.alignment = .center
        label.frame = NSRect(x: 20, y: 25, width: 320, height: 60)
        w.contentView?.addSubview(label)
        w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard let self else { return ev }
            if ev.keyCode == 53 && ev.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty { self.finish(nil); return nil }
            var flags = CGEventFlags()
            var name = ""
            let m = ev.modifierFlags
            if m.contains(.control) { flags.insert(.maskControl); name += "⌃" }
            if m.contains(.option) { flags.insert(.maskAlternate); name += "⌥" }
            if m.contains(.shift) { flags.insert(.maskShift); name += "⇧" }
            if m.contains(.command) { flags.insert(.maskCommand); name += "⌘" }
            let fKeys: [UInt16: String] = [122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
                                           101: "F9", 109: "F10", 103: "F11", 111: "F12", 49: "Space", 48: "Tab", 36: "Return",
                                           51: "Delete", 123: "←", 124: "→", 125: "↓", 126: "↑"]
            name += fKeys[ev.keyCode] ?? (ev.charactersIgnoringModifiers ?? "?").uppercased()
            self.finish(.key(ev.keyCode, flags, name))
            return nil
        }
    }

    private func finish(_ a: ButtonAction?) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        let c = completion; completion = nil
        window?.orderOut(nil); window = nil
        c?(a)
    }

    func windowWillClose(_ notification: Notification) { if completion != nil { finish(nil) } }
}

// MARK: - HID input

final class TabletReader {
    var onStatusChange: ((String) -> Void)?
    private(set) var status = "Looking for tablet…" { didSet { onStatusChange?(status) } }

    private let pen: PenOutput
    private let keys: ButtonHandler
    private let settings: Settings
    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private var buffers: [IOHIDDevice: UnsafeMutablePointer<UInt8>] = [:]

    init(settings: Settings, pen: PenOutput, keys: ButtonHandler) {
        self.settings = settings; self.pen = pen; self.keys = keys
    }

    func start() {
        // Only the pen interface: it is the one with 8-byte input reports.
        let match: [String: Any] = [kIOHIDVendorIDKey: 0x08F2, kIOHIDProductIDKey: 0x6811, kIOHIDMaxInputReportSizeKey: 8]
        IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, device in
            Unmanaged<TabletReader>.fromOpaque(ctx!).takeUnretainedValue().attach(device)
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, device in
            Unmanaged<TabletReader>.fromOpaque(ctx!).takeUnretainedValue().detach(device)
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }
        openManager()
    }

    /// Opening fails until Input Monitoring is allowed; retry every 2 s so granting it just works.
    private func openManager() {
        let r = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if r == kIOReturnSuccess {
            log("HID access ok")
            for d in (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>) ?? [] { attach(d) }
            return
        }
        status = "Waiting for Input Monitoring permission…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            IOHIDManagerClose(self.manager, IOOptionBits(kIOHIDOptionsTypeNone))
            self.openManager()
        }
    }

    private func attach(_ device: IOHIDDevice) {
        guard buffers[device] == nil else { return }
        guard IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            status = "Waiting for Input Monitoring permission…"
            return
        }
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
        buffers[device] = buf
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, buf, 64, { ctx, _, _, _, _, report, length in
            let me = Unmanaged<TabletReader>.fromOpaque(ctx!).takeUnretainedValue()
            me.handle(Array(UnsafeBufferPointer(start: report, count: length)))
        }, ctx)
        applyOrientation()
        ButtonHandler.silenceTabletKeys(settings.enabled)
        status = "T503 connected"
    }

    /// Tell the tablet which way it is held. It remembers this only until it is unplugged.
    func applyOrientation() {
        var cmd: [UInt8] = [0x08, 0x06, 0x00, UInt8(settings.orientation.rawValue), 0, 0, 0, 0]
        for d in buffers.keys {
            let r = IOHIDDeviceSetReport(d, kIOHIDReportTypeFeature, 8, &cmd, cmd.count)
            log(String(format: "orientation %@ -> 0x%08x", settings.orientation.title, r))
        }
    }

    private func detach(_ device: IOHIDDevice) {
        if let buf = buffers.removeValue(forKey: device) { buf.deallocate() }
        pen.reset(); keys.reset()
        status = "Looking for tablet…"
    }

    private func handle(_ r: [UInt8]) {
        guard settings.enabled, r.count >= 8 else { return }
        switch r[0] {
        case 1, 5:   // pen data (the tablet uses either report number, same layout)
            keys.handlePenStatus(r[1])
            pen.handle(status: r[1],
                       a: Int(r[2]) | Int(r[3]) << 8,
                       b: Int(r[4]) | Int(r[5]) << 8,
                       rawPressure: Int(r[6]) | Int(r[7]) << 8)
        case 2:
            keys.handleKeyboard(r)
        default:
            break
        }
    }

    func pause() { pen.reset(); keys.reset() }
}

// MARK: - Menu bar app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let settings = Settings()
    lazy var pen = PenOutput(settings: settings)
    lazy var keys = ButtonHandler(settings: settings)
    let recorder = ShortcutRecorder()
    lazy var reader = TabletReader(settings: settings, pen: pen, keys: keys)
    lazy var filter = NativePenFilter(pen: pen)
    var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "pencil.tip", accessibilityDescription: "T503 Driver")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        reader.onStatusChange = { [weak self] _ in self?.updateIcon() }
        reader.start()
        updateIcon()

        // Posting clicks needs Accessibility permission.
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        startFilter()

        // The tablet may reset itself across sleep; re-send the orientation on wake.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.reader.applyOrientation() }
        }
    }

    /// The filter needs Accessibility permission; keep retrying until it is granted.
    func startFilter() {
        if filter.start() { log("event filter running"); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.startFilter() }
    }

    func updateIcon() {
        statusItem.button?.appearsDisabled = !(reader.status == "T503 connected" && settings.enabled)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(withTitle: reader.status, action: nil, keyEquivalent: "")
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
            let item = menu.addItem(withTitle: "⚠︎ Allow in Input Monitoring settings…", action: #selector(openInputMonitoring), keyEquivalent: "")
            item.target = self
        }
        if !AXIsProcessTrusted() {
            let item = menu.addItem(withTitle: "⚠︎ Allow in Accessibility settings…", action: #selector(openAccessibility), keyEquivalent: "")
            item.target = self
        }
        menu.addItem(.separator())

        let enabled = menu.addItem(withTitle: "Pen Clicks, Pressure & Buttons", action: #selector(toggleEnabled), keyEquivalent: "")
        enabled.target = self
        enabled.state = settings.enabled ? .on : .off

        let orient = NSMenuItem(title: "Tablet Orientation", action: nil, keyEquivalent: "")
        let orientMenu = NSMenu()
        for o in Orientation.allCases {
            let i = orientMenu.addItem(withTitle: o.title, action: #selector(setOrientation(_:)), keyEquivalent: "")
            i.target = self; i.tag = o.rawValue
            i.state = settings.orientation == o ? .on : .off
        }
        orient.submenu = orientMenu
        menu.addItem(orient)

        let pr = NSMenuItem(title: "Pressure", action: nil, keyEquivalent: "")
        let prMenu = NSMenu()
        for f in PressureFeel.allCases {
            let i = prMenu.addItem(withTitle: f.title, action: #selector(setPressure(_:)), keyEquivalent: "")
            i.target = self; i.tag = f.rawValue
            i.state = settings.pressure == f ? .on : .off
        }
        pr.submenu = prMenu
        menu.addItem(pr)

        let buttons = NSMenuItem(title: "Buttons", action: nil, keyEquivalent: "")
        let bMenu = NSMenu()
        if let last = keys.lastPressed {
            bMenu.addItem(withTitle: "Last pressed: \(last.title)", action: nil, keyEquivalent: "")
            bMenu.addItem(.separator())
        }
        for id in ButtonID.allCases {
            let current = settings.action(for: id)
            let item = NSMenuItem(title: "\(id.title): \(current.name)", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            func add(_ a: ButtonAction, to m: NSMenu) {
                let i = m.addItem(withTitle: a.name, action: #selector(setButtonAction(_:)), keyEquivalent: "")
                i.target = self
                i.representedObject = [id.rawValue, a.encoded]
                i.state = a == current ? .on : .off
            }
            for a in ButtonAction.presets { add(a, to: sub) }
            let kItem = NSMenuItem(title: "Krita", action: nil, keyEquivalent: "")
            let kMenu = NSMenu()
            for a in ButtonAction.krita { add(a, to: kMenu) }
            kItem.submenu = kMenu
            kItem.state = ButtonAction.krita.contains(current) ? .on : .off
            sub.addItem(kItem)
            let fItem = NSMenuItem(title: "Function key (F1–F12)", action: nil, keyEquivalent: "")
            let fMenu = NSMenu()
            for a in ButtonAction.functionKeys { add(a, to: fMenu) }
            fItem.submenu = fMenu
            sub.addItem(fItem)
            sub.addItem(.separator())
            let custom = sub.addItem(withTitle: "Custom shortcut…", action: #selector(recordShortcut(_:)), keyEquivalent: "")
            custom.target = self
            custom.representedObject = id.rawValue
            if !ButtonAction.presets.contains(current) && !ButtonAction.functionKeys.contains(current) && !ButtonAction.krita.contains(current) {
                custom.title = "Custom shortcut… (now \(current.name))"
                custom.state = .on
            }
            sub.addItem(.separator())
            sub.addItem(withTitle: "Tablet sends: \(id.factory)", action: nil, keyEquivalent: "")
            item.submenu = sub
            bMenu.addItem(item)
        }
        buttons.submenu = bMenu
        menu.addItem(buttons)

        let login = menu.addItem(withTitle: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off

        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Quit T503 Driver", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
    }

    @objc func toggleEnabled() {
        settings.enabled.toggle()
        if !settings.enabled { reader.pause() }
        ButtonHandler.silenceTabletKeys(settings.enabled)
        updateIcon()
    }
    @objc func setOrientation(_ sender: NSMenuItem) {
        settings.orientation = Orientation(rawValue: sender.tag) ?? .landscape
        reader.applyOrientation()
    }
    @objc func setPressure(_ sender: NSMenuItem) { settings.pressure = PressureFeel(rawValue: sender.tag) ?? .normal }
    @objc func setButtonAction(_ sender: NSMenuItem) {
        guard let v = sender.representedObject as? [String], v.count == 2,
              let id = ButtonID(rawValue: v[0]), let a = ButtonAction(encoded: v[1]) else { return }
        keys.reset()
        settings.setAction(a, for: id)
    }
    @objc func recordShortcut(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = ButtonID(rawValue: raw) else { return }
        recorder.record(for: id.title) { [weak self] a in
            guard let self, let a else { return }
            self.keys.reset()
            self.settings.setAction(a, for: id)
        }
    }
    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let a = NSAlert()
            a.messageText = "Couldn't change Open at Login"
            a.informativeText = "Move T503 Driver into your Applications folder and try again.\n\n\(error.localizedDescription)"
            a.runModal()
        }
    }
    @objc func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    @objc func openInputMonitoring() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
    }
    @objc func quit() { reader.pause(); ButtonHandler.silenceTabletKeys(false); NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

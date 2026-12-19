// AudioSyncer - one volume control for a Multi-Output Device made of
// MacBook speakers (CoreAudio) + an external monitor (DDC/CI over the cable).
import AppKit
import Carbon
import CoreAudio
import IOKit

func logLine(_ msg: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/AudioSyncer.log")
    let line = "\(Date()) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    else { try? line.write(to: url, atomically: true, encoding: .utf8) }
}

// MARK: - Settings

final class Settings {
    private let d = UserDefaults.standard
    init() {
        d.register(defaults: ["master": 0.5, "macRatio": 1.0, "monitorRatio": 0.3, "muted": false])
    }
    var master: Double { get { d.double(forKey: "master") } set { d.set(newValue, forKey: "master") } }
    var macRatio: Double { get { d.double(forKey: "macRatio") } set { d.set(newValue, forKey: "macRatio") } }
    var monitorRatio: Double { get { d.double(forKey: "monitorRatio") } set { d.set(newValue, forKey: "monitorRatio") } }
    var muted: Bool { get { d.bool(forKey: "muted") } set { d.set(newValue, forKey: "muted") } }
}

// MARK: - CoreAudio (MacBook speakers)

enum CA {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func addr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func devices() -> [AudioObjectID] {
        var a = addr(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size)
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids)
        return ids
    }

    static func uid(_ id: AudioObjectID) -> String {
        var a = addr(kAudioDevicePropertyDeviceUID)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var v: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr, let s = v?.takeRetainedValue() else { return "" }
        return s as String
    }

    static func device(uid: String) -> AudioObjectID? { devices().first { self.uid($0) == uid } }

    static func defaultOutput() -> AudioObjectID {
        var a = addr(kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(system, &a, 0, nil, &size, &id)
        return id
    }

    static func transport(_ id: AudioObjectID) -> UInt32 {
        var a = addr(kAudioDevicePropertyTransportType)
        var v: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v)
        return v
    }

    static func volume(_ id: AudioObjectID) -> Float? {
        var a = addr(kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput)
        var v: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
    }

    static func setVolume(_ id: AudioObjectID, _ v: Float) {
        var a = addr(kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput)
        var x = Float32(max(0, min(1, v)))
        AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &x)
    }

    static func isMuted(_ id: AudioObjectID) -> Bool {
        var a = addr(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        var v: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr && v != 0
    }

    static func setMute(_ id: AudioObjectID, _ m: Bool) {
        var a = addr(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        var x: UInt32 = m ? 1 : 0
        AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &x)
    }
}

// MARK: - DDC/CI (external monitor, Apple Silicon)

typealias IOAVService = CFTypeRef
@_silgen_name("IOAVServiceCreateWithService")
func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<IOAVService>?
@_silgen_name("IOAVServiceReadI2C")
func IOAVServiceReadI2C(_ s: IOAVService, _ chip: UInt32, _ offset: UInt32, _ buf: UnsafeMutableRawPointer, _ len: UInt32) -> IOReturn
@_silgen_name("IOAVServiceWriteI2C")
func IOAVServiceWriteI2C(_ s: IOAVService, _ chip: UInt32, _ addr: UInt32, _ buf: UnsafeMutableRawPointer, _ len: UInt32) -> IOReturn

final class DDC {
    private static let volumeCode: UInt8 = 0x62
    private let queue = DispatchQueue(label: "ddc")
    private var service: IOAVService?
    private var pending: Int?
    private var lastSent: Int?

    init() { queue.sync { service = Self.findService() } }

    private static func findService() -> IOAVService? {
        var iter = io_iterator_t()
        IORegistryEntryCreateIterator(IORegistryGetRootEntry(kIOMainPortDefault), kIOServicePlane,
                                      IOOptionBits(kIORegistryIterateRecursively), &iter)
        defer { IOObjectRelease(iter) }
        while case let e = IOIteratorNext(iter), e != 0 {
            defer { IOObjectRelease(e) }
            var name = [CChar](repeating: 0, count: 128)
            IORegistryEntryGetName(e, &name)
            guard String(cString: name) == "DCPAVServiceProxy" else { continue }
            let loc = IORegistryEntryCreateCFProperty(e, "Location" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            if loc == "External", let s = IOAVServiceCreateWithService(kCFAllocatorDefault, e)?.takeRetainedValue() {
                return s
            }
        }
        return nil
    }

    var available: Bool { queue.sync { service != nil } }

    func rescan() { queue.async { self.service = Self.findService(); self.lastSent = nil } }

    /// Read current volume 0...100 (blocking, a few hundred ms at worst).
    func readVolume() -> Int? {
        queue.sync {
            guard let s = service else { return nil }
            var req: [UInt8] = [0x82, 0x01, Self.volumeCode, 0]
            req[3] = 0x6E ^ 0x51 ^ req[0] ^ req[1] ^ req[2]
            for _ in 0..<4 {
                _ = IOAVServiceWriteI2C(s, 0x37, 0x51, &req, UInt32(req.count))
                usleep(40_000)
                var r = [UInt8](repeating: 0, count: 12)
                if IOAVServiceReadI2C(s, 0x37, 0x51, &r, 12) == kIOReturnSuccess, r[2] == 0x02, r[4] == Self.volumeCode {
                    return Int(r[8]) << 8 | Int(r[9])
                }
                usleep(40_000)
            }
            return nil
        }
    }

    /// Set volume 0...100. Coalesced: rapid calls only send the latest value.
    func setVolume(_ value: Int) {
        let v = max(0, min(100, value))
        queue.async {
            let idle = self.pending == nil
            self.pending = v
            if idle { self.flush() }
        }
    }

    private func flush() {
        guard let v = pending else { return }
        pending = nil
        if v != lastSent, let s = service {
            var cmd: [UInt8] = [0x84, 0x03, Self.volumeCode, UInt8(v >> 8), UInt8(v & 0xFF), 0]
            cmd[5] = cmd[0..<5].reduce(0x6E ^ 0x51) { $0 ^ $1 }
            // Send twice: some monitors drop the first write after idle.
            for _ in 0..<2 {
                _ = IOAVServiceWriteI2C(s, 0x37, 0x51, &cmd, UInt32(cmd.count))
                usleep(20_000)
            }
            lastSent = v
        }
        if pending != nil { queue.asyncAfter(deadline: .now() + 0.03) { self.flush() } }
    }
}

// MARK: - Volume controller

final class Controller {
    let settings = Settings()
    let ddc = DDC()
    var onChange: (() -> Void)?
    static let speakerUID = "BuiltInSpeakerDevice"

    var master: Double { settings.master }
    var muted: Bool { settings.muted }

    /// True when the default output is an aggregate / multi-output device; only then do we take over the keys.
    var isActive: Bool {
        let t = CA.transport(CA.defaultOutput())
        return t == kAudioDeviceTransportTypeAggregate || t == kAudioDeviceTransportTypeAutoAggregate
    }

    /// Pick up current levels on launch so nothing jumps.
    func syncFromHardware() {
        if let id = CA.device(uid: Self.speakerUID), let v = CA.volume(id), settings.macRatio > 0 {
            settings.master = min(1, Double(v) / settings.macRatio)
        }
        apply()
    }

    func setMaster(_ v: Double) {
        settings.master = max(0, min(1, v))
        if settings.muted && v > 0 { settings.muted = false }
        apply()
    }

    func step(_ delta: Double) { setMaster(settings.master + delta) }

    func toggleMute() { setMuted(!settings.muted) }

    /// For custom shortcuts / URL commands: control the synced pair when on the multi-output
    /// device, otherwise behave like normal volume keys on whatever output is selected.
    /// Returns the level and mute state to show in the HUD.
    @discardableResult
    func command(_ cmd: String, value: Double? = nil) -> (Double, Bool) {
        if isActive {
            switch cmd {
            case "up": step(value ?? 1.0 / 16)
            case "down": step(-(value ?? 1.0 / 16))
            case "mute": toggleMute()
            case "set": if let value { setMaster(value) }
            default: break
            }
            return (master, muted)
        }
        let dev = CA.defaultOutput()
        var v = Double(CA.volume(dev) ?? 0)
        var m = CA.isMuted(dev)
        switch cmd {
        case "up": v += value ?? 1.0 / 16; m = false
        case "down": v -= value ?? 1.0 / 16
        case "mute": m.toggle()
        case "set": v = value ?? v; m = false
        default: break
        }
        v = max(0, min(1, v))
        if cmd != "mute" { CA.setVolume(dev, Float(v)) }
        CA.setMute(dev, m)
        return (v, m)
    }

    func setMuted(_ m: Bool) { settings.muted = m; apply() }

    func setRatio(mac: Double? = nil, monitor: Double? = nil) {
        if let mac { settings.macRatio = mac }
        if let monitor { settings.monitorRatio = monitor }
        apply()
    }

    func apply() {
        let m = settings.master
        let mute = settings.muted || m == 0
        if let id = CA.device(uid: Self.speakerUID) {
            CA.setVolume(id, Float(m * settings.macRatio))
            CA.setMute(id, mute)
        }
        ddc.setVolume(mute ? 0 : Int((m * settings.monitorRatio * 100).rounded()))
        onChange?()
    }
}

// MARK: - Media key interception

let NX_KEYTYPE_SOUND_UP: Int = 0
let NX_KEYTYPE_SOUND_DOWN: Int = 1
let NX_KEYTYPE_MUTE: Int = 7

final class KeyTap {
    private var tap: CFMachPort?
    private let controller: Controller
    var onKey: (() -> Void)?

    init(controller: Controller) { self.controller = controller }

    private var source: CFRunLoopSource?

    /// Re-create the tap so it is first in line again (another app's newer HID tap would get keys first).
    func restart() {
        guard tap != nil else { return }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
        _ = start()
    }

    func start() -> Bool {
        let mask = CGEventMask(1 << 14) // NSEventTypeSystemDefined
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: { _, type, event, ctx in
            let me = Unmanaged<KeyTap>.fromOpaque(ctx!).takeUnretainedValue()
            return me.handle(type: type, event: event)
        }, userInfo: ctx) else { return false }
        self.tap = tap
        let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
        source = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type.rawValue == 14, let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else {
            return Unmanaged.passUnretained(event)
        }
        let key = (ns.data1 & 0xFFFF0000) >> 16
        let down = ((ns.data1 & 0xFF00) >> 8) == 0xA
        guard [NX_KEYTYPE_SOUND_UP, NX_KEYTYPE_SOUND_DOWN, NX_KEYTYPE_MUTE].contains(key), controller.isActive else {
            return Unmanaged.passUnretained(event)
        }
        if down {
            // Option+Shift = fine steps (1/64), like macOS.
            let fine = ns.modifierFlags.contains([.option, .shift])
            let s = fine ? 1.0 / 64 : 1.0 / 16
            switch key {
            case NX_KEYTYPE_SOUND_UP: controller.step(s)
            case NX_KEYTYPE_SOUND_DOWN: controller.step(-s)
            default: controller.toggleMute()
            }
            onKey?()
        }
        return nil // swallow so macOS doesn't show its "not available" HUD
    }
}

// MARK: - Custom global shortcuts (Carbon hotkeys: no Accessibility permission needed)

struct Shortcut: Codable, Equatable {
    var keyCode: UInt32
    var mods: UInt   // NSEvent.ModifierFlags raw value (device-independent part)
    var label: String

    var carbonMods: UInt32 {
        let f = NSEvent.ModifierFlags(rawValue: mods)
        var c: UInt32 = 0
        if f.contains(.command) { c |= UInt32(cmdKey) }
        if f.contains(.option) { c |= UInt32(optionKey) }
        if f.contains(.control) { c |= UInt32(controlKey) }
        if f.contains(.shift) { c |= UInt32(shiftKey) }
        return c
    }

    static func from(_ e: NSEvent) -> Shortcut {
        let f = e.modifierFlags.intersection([.command, .option, .control, .shift])
        var s = ""
        if f.contains(.control) { s += "Ctrl+" }
        if f.contains(.option) { s += "Opt+" }
        if f.contains(.shift) { s += "Shift+" }
        if f.contains(.command) { s += "Cmd+" }
        return Shortcut(keyCode: UInt32(e.keyCode), mods: f.rawValue, label: s + keyName(e))
    }

    private static func keyName(_ e: NSEvent) -> String {
        let special: [UInt16: String] = [
            126: "Up", 125: "Down", 123: "Left", 124: "Right", 49: "Space", 36: "Return", 48: "Tab",
            51: "Delete", 117: "Fwd Delete", 115: "Home", 119: "End", 116: "Page Up", 121: "Page Down",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
            101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
            106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
        ]
        if let n = special[e.keyCode] { return n }
        return (e.charactersIgnoringModifiers ?? "?").uppercased()
    }
}

enum Action: String, CaseIterable {
    case up, down, mute
    var title: String { ["up": "Volume Up", "down": "Volume Down", "mute": "Mute"][rawValue]! }
    // No extra shortcuts by default: the Mac's own volume keys are caught by KeyTap.
    var defaultShortcut: Shortcut? { nil }
}

final class Hotkeys {
    private var refs: [EventHotKeyRef] = []
    private var repeatTimer: Timer?
    var onAction: ((Action) -> Void)?

    init() {
        var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, ctx in
            let me = Unmanaged<Hotkeys>.fromOpaque(ctx!).takeUnretainedValue()
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            me.handle(index: Int(id.id), pressed: GetEventKind(event) == UInt32(kEventHotKeyPressed))
            return noErr
        }, 2, &specs, Unmanaged.passUnretained(self).toOpaque(), nil)
    }

    static func shortcut(for a: Action) -> Shortcut? {
        let d = UserDefaults.standard
        if d.bool(forKey: "hk.\(a.rawValue).cleared") { return nil }
        if let data = d.data(forKey: "hk.\(a.rawValue)"), let s = try? JSONDecoder().decode(Shortcut.self, from: data) { return s }
        return a.defaultShortcut
    }

    static func save(_ s: Shortcut?, for a: Action) {
        let d = UserDefaults.standard
        d.set(s == nil, forKey: "hk.\(a.rawValue).cleared")
        if let s, let data = try? JSONEncoder().encode(s) { d.set(data, forKey: "hk.\(a.rawValue)") }
    }

    /// (Re)register all shortcuts. Returns the actions whose shortcut is taken by another app.
    @discardableResult
    func register() -> [Action] {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
        var failed: [Action] = []
        for (i, a) in Action.allCases.enumerated() {
            guard let s = Self.shortcut(for: a) else { continue }
            var ref: EventHotKeyRef?
            let st = RegisterEventHotKey(s.keyCode, s.carbonMods, EventHotKeyID(signature: OSType(0x41535943), id: UInt32(i)),
                                         GetApplicationEventTarget(), 0, &ref)
            if st == noErr, let ref { refs.append(ref) } else { failed.append(a) }
        }
        return failed
    }

    func unregisterAll() { refs.forEach { UnregisterEventHotKey($0) }; refs.removeAll() }

    private func handle(index: Int, pressed: Bool) {
        repeatTimer?.invalidate()
        guard pressed, Action.allCases.indices.contains(index) else { return }
        let a = Action.allCases[index]
        onAction?(a)
        guard a != .mute else { return }
        // Holding the shortcut repeats, like the real volume keys.
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { _ in self?.onAction?(a) }
        }
    }
}

/// Small window that waits for a key combo.
final class ShortcutRecorder: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var monitor: Any?
    private var done: ((Shortcut?, Bool) -> Void)?   // (shortcut, cancelled)

    func record(for a: Action, done: @escaping (Shortcut?, Bool) -> Void) {
        finish(nil, cancelled: true)
        self.done = done
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 110), styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = "Shortcut for \(a.title)"
        w.isReleasedWhenClosed = false
        w.delegate = self
        let t = NSTextField(wrappingLabelWithString: "Press the new key combo now.\n(Use at least one of Ctrl/Opt/Cmd, or an F-key.)\nEsc = cancel, Delete = remove shortcut")
        t.alignment = .center
        t.frame = NSRect(x: 20, y: 20, width: 300, height: 70)
        w.contentView?.addSubview(t)
        w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            let mods = e.modifierFlags.intersection([.command, .option, .control])
            let isFKey = (96...122).contains(Int(e.keyCode)) || [64, 79, 80, 90].contains(Int(e.keyCode))
            if e.keyCode == 53 && mods.isEmpty { self.finish(nil, cancelled: true) }          // Esc
            else if e.keyCode == 51 && mods.isEmpty { self.finish(nil, cancelled: false) }    // Delete = clear
            else if !mods.isEmpty || isFKey { self.finish(.from(e), cancelled: false) }
            else { NSSound.beep() }
            return nil
        }
    }

    func windowWillClose(_ n: Notification) { finish(nil, cancelled: true) }

    private func finish(_ s: Shortcut?, cancelled: Bool) {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        let cb = done
        done = nil
        if let w = window { window = nil; w.delegate = nil; w.close() }
        cb?(s, cancelled)
    }
}

// MARK: - Native macOS volume popup (via the system's OSDUIHelper service)

@objc protocol OSDUIHelperProtocol {
    @objc func showImage(_ img: Int64, onDisplayID: CGDirectDisplayID, priority: CUnsignedInt, msecUntilFade: CUnsignedInt,
                         filledChiclets: CUnsignedInt, totalChiclets: CUnsignedInt, locked: CBool)
}

final class HUD {
    private var conn: NSXPCConnection?

    private func proxy() -> OSDUIHelperProtocol? {
        if conn == nil {
            let c = NSXPCConnection(machServiceName: "com.apple.OSDUIHelper", options: [])
            c.remoteObjectInterface = NSXPCInterface(with: OSDUIHelperProtocol.self)
            c.invalidationHandler = { [weak self] in DispatchQueue.main.async { self?.conn = nil } }
            c.interruptionHandler = { [weak self] in DispatchQueue.main.async { self?.conn = nil } }
            c.resume()
            conn = c
        }
        return conn?.remoteObjectProxyWithErrorHandler { _ in } as? OSDUIHelperProtocol
    }

    func show(level: Double, muted: Bool) {
        let off = muted || level == 0
        // 3 = speaker, 4 = speaker muted. 16 chiclets like the stock volume HUD.
        let display = CGMainDisplayID()
        proxy()?.showImage(off ? 4 : 3, onDisplayID: display, priority: 0x1F4, msecUntilFade: 1000,
                           filledChiclets: off ? 0 : UInt32((level * 16).rounded()), totalChiclets: 16, locked: false)
    }
}

// MARK: - Menu bar UI

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let controller = Controller()
    lazy var keyTap = KeyTap(controller: controller)
    let hud = HUD()
    var statusItem: NSStatusItem!
    let masterSlider = NSSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
    let macSlider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    let monSlider = NSSlider(value: 0.3, minValue: 0, maxValue: 1, target: nil, action: nil)
    let masterLabel = NSTextField(labelWithString: "")
    let macLabel = NSTextField(labelWithString: "")
    let monLabel = NSTextField(labelWithString: "")
    let muteItem = NSMenuItem(title: "Mute", action: #selector(toggleMute), keyEquivalent: "")
    let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let hotkeys = Hotkeys()
    let recorder = ShortcutRecorder()
    let shortcutsMenu = NSMenu()
    var takenShortcuts: [Action] = []

    func applicationWillFinishLaunching(_ n: Notification) {
        // audiosyncer://up | down | mute | set?v=0.4  (for Raycast, Shortcuts, BetterTouchTool, scripts...)
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:with:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @objc func handleURL(_ event: NSAppleEventDescriptor, with reply: NSAppleEventDescriptor) {
        guard let str = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URLComponents(string: str), let cmd = url.host?.lowercased() else { return }
        let q = url.queryItems ?? []
        let v = (q.first { $0.name == "v" || $0.name == "step" }?.value).flatMap(Double.init).map { $0 > 1 ? $0 / 100 : $0 }
        run(cmd, value: v)
    }

    func run(_ cmd: String, value: Double? = nil) {
        let (level, muted) = controller.command(cmd, value: value)
        hud.show(level: level, muted: muted)
        refresh()
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        hotkeys.onAction = { [weak self] a in self?.run(a.rawValue) }
        takenShortcuts = hotkeys.register()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        buildMenu()
        controller.onChange = { [weak self] in self?.refresh() }
        controller.syncFromHardware()

        let tapOK = keyTap.start()
        logLine("trusted=\(AXIsProcessTrusted()) mediaKeyTap=\(tapOK)")
        if !tapOK {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            AXIsProcessTrustedWithOptions(opts)
            // Poll until the user grants Accessibility, then start the tap.
            Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
                guard let self, AXIsProcessTrusted(), self.keyTap.start() else { return }
                t.invalidate()
                logLine("Accessibility granted, mediaKeyTap started")
                self.refresh()
            }
        }
        keyTap.onKey = { [weak self] in
            guard let self else { return }
            self.hud.show(level: self.controller.master, muted: self.controller.muted)
        }
        // Monitor plugged in / out.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.controller.ddc.rescan()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.controller.apply() }
        }
        // Other apps (notch/HUD apps, etc.) may also grab the volume keys; when any app launches, move our tap back to the front.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.keyTap.restart() }
        }
        // After sleep the monitor may forget its level; reapply.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.controller.ddc.rescan(); self?.controller.apply() }
        }
        refresh()
    }

    private func sliderRow(_ title: String, _ slider: NSSlider, _ value: NSTextField, _ action: Selector) -> NSMenuItem {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 46))
        let t = NSTextField(labelWithString: title)
        t.font = .systemFont(ofSize: 12, weight: .semibold)
        t.frame = NSRect(x: 18, y: 26, width: 170, height: 16)
        value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        value.alignment = .right
        value.frame = NSRect(x: 190, y: 26, width: 54, height: 16)
        slider.frame = NSRect(x: 16, y: 4, width: 230, height: 20)
        slider.target = self
        slider.action = action
        slider.isContinuous = true
        [t, value, slider].forEach(v.addSubview)
        let item = NSMenuItem()
        item.view = v
        return item
    }

    func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(sliderRow("Volume", masterSlider, masterLabel, #selector(masterChanged)))
        menu.addItem(muteItem)
        muteItem.target = self
        menu.addItem(.separator())
        let hdr = NSMenuItem(title: "Level at 100% volume", action: nil, keyEquivalent: "")
        hdr.isEnabled = false
        menu.addItem(hdr)
        menu.addItem(sliderRow("MacBook speakers", macSlider, macLabel, #selector(ratioChanged)))
        menu.addItem(sliderRow("Monitor (DDC)", monSlider, monLabel, #selector(ratioChanged)))
        menu.addItem(.separator())
        let sc = NSMenuItem(title: "Keyboard Shortcuts", action: nil, keyEquivalent: "")
        sc.submenu = shortcutsMenu
        menu.addItem(sc)
        rebuildShortcutsMenu()
        menu.addItem(.separator())
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(NSMenuItem(title: "Quit AudioSyncer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) { refresh() }

    func rebuildShortcutsMenu() {
        shortcutsMenu.removeAllItems()
        for a in Action.allCases {
            let s = Hotkeys.shortcut(for: a)
            var title = "\(a.title):  \(s?.label ?? "none")"
            if takenShortcuts.contains(a) { title += "  (taken by another app)" }
            let item = NSMenuItem(title: title, action: #selector(changeShortcut(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = a.rawValue
            shortcutsMenu.addItem(item)
        }
        shortcutsMenu.addItem(.separator())
        let reset = NSMenuItem(title: "Reset to Defaults", action: #selector(resetShortcuts), keyEquivalent: "")
        reset.target = self
        shortcutsMenu.addItem(reset)
        let hint = NSMenuItem(title: "Optional extra shortcuts. Click one to set it.", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        shortcutsMenu.addItem(hint)
    }

    @objc func changeShortcut(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let a = Action(rawValue: raw) else { return }
        hotkeys.unregisterAll()   // so pressing the current combo gets recorded instead of firing
        recorder.record(for: a) { [weak self] s, cancelled in
            guard let self else { return }
            if !cancelled {
                // Same combo on another action? Take it from that one.
                if let s { for o in Action.allCases where o != a && Hotkeys.shortcut(for: o).map({ $0.keyCode == s.keyCode && $0.mods == s.mods }) == true { Hotkeys.save(nil, for: o) } }
                Hotkeys.save(s, for: a)
            }
            self.takenShortcuts = self.hotkeys.register()
            self.rebuildShortcutsMenu()
        }
    }

    @objc func resetShortcuts() {
        Action.allCases.forEach { UserDefaults.standard.removeObject(forKey: "hk.\($0.rawValue)"); UserDefaults.standard.removeObject(forKey: "hk.\($0.rawValue).cleared") }
        takenShortcuts = hotkeys.register()
        rebuildShortcutsMenu()
    }

    @objc func masterChanged() { controller.setMaster(masterSlider.doubleValue) }
    @objc func ratioChanged() { controller.setRatio(mac: macSlider.doubleValue, monitor: monSlider.doubleValue) }
    @objc func toggleMute() { controller.toggleMute() }

    func refresh() {
        let s = controller.settings
        masterSlider.doubleValue = s.master
        macSlider.doubleValue = s.macRatio
        monSlider.doubleValue = s.monitorRatio
        masterLabel.stringValue = s.muted ? "muted" : "\(Int((s.master * 100).rounded()))%"
        macLabel.stringValue = "\(Int((s.macRatio * 100).rounded()))%"
        monLabel.stringValue = "\(Int((s.monitorRatio * 100).rounded()))%"
        muteItem.state = s.muted ? .on : .off
        let muted = s.muted || s.master == 0
        let sym = muted ? "speaker.slash.fill" : s.master < 0.34 ? "speaker.wave.1.fill" : s.master < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
        statusItem.button?.image = NSImage(systemSymbolName: sym, accessibilityDescription: "AudioSyncer")
        var notes: [String] = []
        notes.append(AXIsProcessTrusted() ? "Keys: captured" : "Keys: need Accessibility permission")
        if !controller.isActive { notes.append("inactive (output is not multi-output)") }
        if !controller.ddc.available { notes.append("monitor not found") }
        statusLine.title = notes.joined(separator: " - ")
    }
}

// MARK: - CLI helpers (for testing): AudioSyncer --set 0.5 | --read

let args = CommandLine.arguments
if args.count > 1 {
    let c = Controller()
    switch args[1] {
    case "--read":
        let mac = CA.device(uid: Controller.speakerUID).flatMap(CA.volume)
        print("mac:", mac.map { String(format: "%.3f", $0) } ?? "n/a", "monitor:", c.ddc.readVolume().map(String.init) ?? "n/a",
              "active:", c.isActive, "master:", c.master)
    case "--set" where args.count > 2:
        c.setMaster(Double(args[2]) ?? c.master)
        Thread.sleep(forTimeInterval: 0.3)
    default:
        print("usage: AudioSyncer [--read | --set 0..1]")
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

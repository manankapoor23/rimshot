// Rimshot: the Touch Bar, back on your trackpad.
// Entire app: multitouch bindings, gestures, media keys, menu.

import AppKit
import ApplicationServices
import AudioToolbox
import CoreAudio
import ServiceManagement

// MARK: - Tuning constants (normalized trackpad units, 0...1)

let EDGE_WIDTH: Float = 0.06        // width of each edge zone
let TOP_STEP: Float = 0.022         // horizontal travel per slider step on the top edge
let SWIPE_MIN: Float = 0.15         // horizontal travel needed to skip a track
let TAP_MAX_TIME: Double = 0.25     // longest touch that still counts as a tap
let TAP_MAX_MOVE: Float = 0.02      // farthest a finger can wander and still count as a tap
let BAR_DWELL: Double = 0.15        // how long a finger rests on the top edge before the Touch Bar appears
let BAR_HOLD: Double = 0.70         // hold a button this long to fire it (or start adjusting a slider)
// Points in the hold (fractions of BAR_HOLD) where a charge-up haptic fires; they get closer together.
let BAR_CHARGE_TICKS: [Double] = [0.25, 0.45, 0.60, 0.71, 0.80, 0.87, 0.93, 0.97]
let BAR_HOLD_MOVE: Float = 0.015    // farthest a finger can drift and still count as holding
let BAR_CANCEL_DEPTH: Float = 0.30  // slide this far down from the top to cancel the Touch Bar
let CLICK_GRACE: Double = 0.35      // how long after a lift a tap-to-click still gets swallowed

let DEBUG = ProcessInfo.processInfo.environment["RIMSHOT_DEBUG"] != nil

// MARK: - MultitouchSupport (private, loaded with dlopen)

struct MTPoint { var x: Float; var y: Float }
struct MTReadout { var pos: MTPoint; var vel: MTPoint }

// Must match the C layout exactly: 96 bytes per touch.
struct MTTouch {
    var frame: Int32            // 0
    var timestamp: Double       // 8
    var identifier: Int32       // 16
    var state: Int32            // 20  (4 = make touch, 5 = touching)
    var fingerID: Int32         // 24
    var handID: Int32           // 28
    var normalized: MTReadout   // 32  x: 0 left → 1 right, y: 0 bottom → 1 top
    var size: Float             // 48
    var zero1: Int32            // 52
    var angle: Float            // 56
    var majorAxis: Float        // 60
    var minorAxis: Float        // 64
    var mm: MTReadout           // 68
    var zero2: (Int32, Int32)   // 84
    var unknown: Float          // 92
}

typealias MTDeviceRef = UnsafeMutableRawPointer
typealias MTContactCallback = @convention(c) (MTDeviceRef?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
typealias MTDeviceCreateListFn = @convention(c) () -> UnsafeMutableRawPointer?
typealias MTRegisterContactFrameCallbackFn = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
typealias MTDeviceStartFn = @convention(c) (MTDeviceRef, Int32) -> Int32
typealias MTDeviceGetSensorSurfaceDimensionsFn = @convention(c) (MTDeviceRef, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32

// The device list has to stay alive, or the callbacks stop.
var mtDevices: CFArray?
// Physical size of the first trackpad in hundredths of a millimetre (0 if unknown).
var trackpadSize = (width: Int32(0), height: Int32(0))

let contactCallback: MTContactCallback = { device, touches, count, _, _ in
    gestures.handle(device: device, touches: touches, count: Int(count))
    return 0
}

func startMultitouch() -> Int {
    let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
    guard let handle = dlopen(path, RTLD_NOW),
          let pCreateList = dlsym(handle, "MTDeviceCreateList"),
          let pRegister = dlsym(handle, "MTRegisterContactFrameCallback"),
          let pStart = dlsym(handle, "MTDeviceStart") else {
        NSLog("Rimshot: failed to load MultitouchSupport: %@", String(cString: dlerror()))
        return 0
    }
    let createList = unsafeBitCast(pCreateList, to: MTDeviceCreateListFn.self)
    let register = unsafeBitCast(pRegister, to: MTRegisterContactFrameCallbackFn.self)
    let start = unsafeBitCast(pStart, to: MTDeviceStartFn.self)
    let dimensions = dlsym(handle, "MTDeviceGetSensorSurfaceDimensions")
        .map { unsafeBitCast($0, to: MTDeviceGetSensorSurfaceDimensionsFn.self) }

    guard let raw = createList() else { return 0 }
    let list = Unmanaged<CFArray>.fromOpaque(raw).takeRetainedValue()
    mtDevices = list
    let count = CFArrayGetCount(list)
    for i in 0..<count {
        guard let device = CFArrayGetValueAtIndex(list, i) else { continue }
        let ref = UnsafeMutableRawPointer(mutating: device)
        register(ref, contactCallback)
        _ = start(ref, 0)
        if let dimensions, trackpadSize.width == 0 {
            var w: Int32 = 0, h: Int32 = 0
            _ = dimensions(ref, &w, &h)
            trackpadSize = (w, h)
            NSLog("Rimshot: trackpad surface %.1f × %.1f mm", Double(w) / 100, Double(h) / 100)
        }
    }
    NSLog("Rimshot: listening to %d multitouch device(s)", count)
    return count
}

// MARK: - Media keys (synthetic NX_KEYTYPE_* events)

let KEY_SOUND_UP: Int32 = 0
let KEY_SOUND_DOWN: Int32 = 1
let KEY_BRIGHTNESS_UP: Int32 = 2
let KEY_BRIGHTNESS_DOWN: Int32 = 3
let KEY_MUTE: Int32 = 7
let KEY_PLAY: Int32 = 16
let KEY_NEXT: Int32 = 17
let KEY_PREVIOUS: Int32 = 18
let KEY_ILLUMINATION_UP: Int32 = 21
let KEY_ILLUMINATION_DOWN: Int32 = 22

enum MediaKeys {
    static func press(_ key: Int32, fine: Bool = false) {
        let mods: NSEvent.ModifierFlags = fine ? [.shift, .option] : []
        post(key, down: true, mods)
        post(key, down: false, mods)
    }

    private static func post(_ key: Int32, down: Bool, _ mods: NSEvent.ModifierFlags) {
        let state = down ? 0xA : 0xB
        let flags = NSEvent.ModifierFlags(rawValue: UInt(state << 8)).union(mods)
        let event = NSEvent.otherEvent(
            with: .systemDefined, location: .zero, modifierFlags: flags,
            timestamp: 0, windowNumber: 0, context: nil,
            subtype: 8, data1: (Int(key) << 16) | (state << 8), data2: -1)
        event?.cgEvent?.post(tap: .cghidEventTap)
    }
}

// MARK: - Current levels (so sliders stop at 0% and 100%)

enum Levels {
    // The current level, 0...1, for the slider whose "up" key is given, or nil if it can't be read.
    static func read(upKey: Int32) -> Float? {
        switch upKey {
        case KEY_SOUND_UP: return volume()
        case KEY_BRIGHTNESS_UP: return displayBrightness()
        case KEY_ILLUMINATION_UP: return keyboardBrightness()
        default: return nil
        }
    }

    // CoreAudio: the default output device's main volume.
    private static func volume() -> Float? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return nil }
        address = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                             mScope: kAudioDevicePropertyScopeOutput,
                                             mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value = Float32(0)
        size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    // DisplayServices (private): the built-in display's brightness.
    private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private static let getBrightness: GetBrightnessFn? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW),
              let symbol = dlsym(handle, "DisplayServicesGetBrightness") else { return nil }
        return unsafeBitCast(symbol, to: GetBrightnessFn.self)
    }()

    private static func displayBrightness() -> Float? {
        guard let getBrightness else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        var display = CGMainDisplayID()
        for id in ids.prefix(Int(count)) where CGDisplayIsBuiltin(id) != 0 { display = id; break }
        var value: Float = 0
        return getBrightness(display, &value) == 0 ? value : nil
    }

    // CoreBrightness (private): KeyboardBrightnessClient's level for the first backlit keyboard.
    private typealias KeyboardLevelFn = @convention(c) (AnyObject, Selector, UInt64) -> Float
    private static let keyboard: (client: NSObject, id: UInt64, level: KeyboardLevelFn)? = {
        guard dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW) != nil,
              let type = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type else { return nil }
        let client = type.init()
        let idsSelector = NSSelectorFromString("copyKeyboardBacklightIDs")
        let levelSelector = NSSelectorFromString("brightnessForKeyboard:")
        guard client.responds(to: idsSelector), client.responds(to: levelSelector),
              let ids = client.perform(idsSelector)?.takeRetainedValue() as? [NSNumber],
              let first = ids.first else { return nil }
        return (client, first.uint64Value, unsafeBitCast(client.method(for: levelSelector), to: KeyboardLevelFn.self))
    }()

    private static func keyboardBrightness() -> Float? {
        guard let keyboard else { return nil }
        return keyboard.level(keyboard.client, NSSelectorFromString("brightnessForKeyboard:"), keyboard.id)
    }
}

// Where a slider sits in its range. Volume, brightness and keyboard light all move in 16 steps
// (64 with ⇧⌥), so stepping snaps to that grid and stops at either end.
struct SliderLimit {
    private(set) var level: Float?   // 0...1 when the real level could be read
    private(set) var units = 0       // otherwise, net movement in quarter steps, kept within ±64

    init(level: Float? = nil) {
        self.level = level.map { min(1, max(0, $0)) }
    }

    // Records one step and returns true, or returns false at the end of the range.
    mutating func advance(up: Bool, fine: Bool, reread: () -> Float?) -> Bool {
        let size: Float = fine ? 1.0 / 64 : 1.0 / 16
        if var current = level {
            if up ? current >= 0.999 : current <= 0.001 {
                // The estimate says we're at the end; check the real level in case it drifted.
                guard let real = reread(), up ? real < 0.999 : real > 0.001 else { return false }
                current = real
            }
            let position = current / size
            let next = up ? (position + 0.01).rounded(.down) + 1 : (position - 0.01).rounded(.up) - 1
            level = min(1, max(0, next * size))
            return true
        }
        let delta = fine ? 1 : 4
        if up ? units + delta > 64 : units - delta < -64 { return false }
        units += up ? delta : -delta
        return true
    }

    // The level as a whole percentage, or -1 when it isn't known.
    var percent: Int { level.map { Int(($0 * 100).rounded()) } ?? -1 }
}

// MARK: - Haptics and cursor (main thread only)

enum Haptics {
    static func tick() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    // One tick of a hold charging up: lighter patterns early, firmer ones near the end.
    static func charge(_ step: Int, of total: Int) {
        let pattern: NSHapticFeedbackManager.FeedbackPattern =
            step * 3 <= total ? .alignment : (step * 3 <= total * 2 ? .generic : .levelChange)
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }

    // A slider hit 0% or 100%.
    static func edge() {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }

    // The hold is complete: a firm double bump.
    static func thump() {
        let performer = NSHapticFeedbackManager.defaultPerformer
        performer.perform(.levelChange, performanceTime: .now)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            performer.perform(.levelChange, performanceTime: .now)
        }
    }
}

enum Cursor {
    private static var saved: CGPoint?
    private(set) static var frozen = false

    // Called on touch-down, so the pointer can snap back to where the slide started.
    static func remember() {
        saved = CGEvent(source: nil)?.location
    }

    static func freeze() {
        guard !frozen else { return }
        if let saved { CGWarpMouseCursorPosition(saved) }
        CGAssociateMouseAndMouseCursorPosition(0)
        frozen = true
    }

    static func release() {
        guard frozen else { return }
        CGAssociateMouseAndMouseCursorPosition(1)
        frozen = false
    }
}

// MARK: - Settings

struct Settings {
    var haptics: Bool
    var mediaStrip: Bool
    var tapToPlay: Bool
    var topEdge: Bool
    var touchBar: Bool

    static let defaults: [String: Any] = [
        "haptics": true, "mediaStrip": false, "tapToPlay": false, "topEdge": true, "touchBar": true,
    ]

    static func load() -> Settings {
        let d = UserDefaults.standard
        return Settings(
            haptics: d.bool(forKey: "haptics"),
            mediaStrip: d.bool(forKey: "mediaStrip"),
            tapToPlay: d.bool(forKey: "tapToPlay"),
            topEdge: d.bool(forKey: "topEdge"),
            touchBar: d.bool(forKey: "touchBar"))
    }
}

// MARK: - Touch Bar buttons

enum BarAction {
    case key(CGKeyCode, CGEventFlags)
    case media(Int32)
    case open(String)
    case command(String, [String])
    case lowPower
    case slider(up: Int32, down: Int32)
}

struct BarItem {
    let id: String          // stable, saved in the layout
    let title: String
    let short: String
    let symbol: String?
    let action: BarAction

    var isSlider: Bool {
        if case .slider = action { return true }
        return false
    }

    // Toggles show their current state: Low Power Mode turns into a yellow, low battery.
    var isOn: Bool {
        if case .lowPower = action { return LowPowerMode.isOn }
        return false
    }

    var currentSymbol: String? { isOn ? "battery.25percent" : symbol }
}

// Every button the bar can show. The saved layout is a list of these IDs, so never rename one.
let BAR_CATALOG: [BarItem] = [
    BarItem(id: "esc", title: "esc", short: "esc", symbol: nil, action: .key(53, [])),
    BarItem(id: "brightness", title: "Brightness", short: "Bright", symbol: "sun.max.fill",
            action: .slider(up: KEY_BRIGHTNESS_UP, down: KEY_BRIGHTNESS_DOWN)),
    BarItem(id: "keyboardLight", title: "Keyboard Light", short: "Kbd", symbol: "light.max",
            action: .slider(up: KEY_ILLUMINATION_UP, down: KEY_ILLUMINATION_DOWN)),
    BarItem(id: "missionControl", title: "Mission Control", short: "Mission", symbol: "rectangle.3.group",
            action: .open("/System/Applications/Mission Control.app")),
    BarItem(id: "screenshot", title: "Screenshot", short: "Shot", symbol: "camera.viewfinder",
            action: .open("/System/Applications/Utilities/Screenshot.app")),
    BarItem(id: "playPause", title: "Play / Pause", short: "Play", symbol: "playpause.fill", action: .media(KEY_PLAY)),
    BarItem(id: "volume", title: "Volume", short: "Vol", symbol: "speaker.wave.2.fill",
            action: .slider(up: KEY_SOUND_UP, down: KEY_SOUND_DOWN)),
    BarItem(id: "mute", title: "Mute", short: "Mute", symbol: "speaker.slash.fill", action: .media(KEY_MUTE)),
    BarItem(id: "lowPower", title: "Low Power Mode", short: "LowPwr", symbol: "battery.100percent", action: .lowPower),
    BarItem(id: "previous", title: "Previous Track", short: "Prev", symbol: "backward.fill", action: .media(KEY_PREVIOUS)),
    BarItem(id: "next", title: "Next Track", short: "Next", symbol: "forward.fill", action: .media(KEY_NEXT)),
    BarItem(id: "spotlight", title: "Spotlight", short: "Search", symbol: "magnifyingglass",
            action: .key(49, .maskCommand)),
    BarItem(id: "emoji", title: "Emoji & Symbols", short: "Emoji", symbol: "face.smiling",
            action: .key(49, [.maskCommand, .maskControl])),
    BarItem(id: "lock", title: "Lock Screen", short: "Lock", symbol: "lock.fill",
            action: .key(12, [.maskCommand, .maskControl])),
    BarItem(id: "displaySleep", title: "Sleep Display", short: "Sleep", symbol: "moon.zzz.fill",
            action: .command("/usr/bin/pmset", ["displaysleepnow"])),
]

// The user's button order, saved as catalog IDs.
enum TouchBarLayout {
    static let key = "barLayout"
    static let defaultIDs = ["esc", "brightness", "keyboardLight", "missionControl",
                             "screenshot", "playPause", "volume", "mute"]
    static let minCount = 3
    static let maxCount = 12

    static func item(_ id: String) -> BarItem? { BAR_CATALOG.first { $0.id == id } }

    static func ids() -> [String] {
        let saved = (UserDefaults.standard.stringArray(forKey: key) ?? defaultIDs).filter { item($0) != nil }
        return saved.count >= minCount ? Array(saved.prefix(maxCount)) : defaultIDs
    }

    static func items() -> [BarItem] { ids().compactMap(item) }

    static func save(_ ids: [String]) {
        if ids == defaultIDs {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(ids, forKey: key)
        }
    }
}

// esc and F1–F12 while Fn (Globe) is held, like the Touch Bar.
let FN_KEY_CODES: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
let FN_ITEMS: [BarItem] = [TouchBarLayout.item("esc")!]
    + FN_KEY_CODES.enumerated().map { i, code in
        BarItem(id: "f\(i + 1)", title: "F\(i + 1)", short: "F\(i + 1)", symbol: nil, action: .key(code, .maskSecondaryFn))
    }

enum Keys {
    static func press(_ key: CGKeyCode, flags: CGEventFlags) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }
}

// Main thread only.
func perform(_ item: BarItem) {
    switch item.action {
    case let .key(key, flags): Keys.press(key, flags: flags)
    case let .media(key): MediaKeys.press(key)
    case let .open(path): NSWorkspace.shared.open(URL(fileURLWithPath: path))
    case let .command(path, args): _ = try? Process.run(URL(fileURLWithPath: path), arguments: args)
    case .lowPower: LowPowerMode.toggle()
    case .slider: break
    }
}

// Apple's own Low Power Mode switch is a private API that rejects ordinary apps, and pmset needs
// an admin password. Shortcuts can toggle it with no password, so Rimshot runs a shortcut the
// user makes once, and falls back to pmset with the admin password dialog until it exists.
enum LowPowerMode {
    static let shortcutName = "Rimshot Low Power"

    static var isOn: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }

    static func toggle() {
        let value = isOn ? 0 : 1
        DispatchQueue.global(qos: .userInitiated).async {
            let run = Process()
            run.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            run.arguments = ["run", shortcutName]
            run.standardOutput = FileHandle.nullDevice
            run.standardError = FileHandle.nullDevice
            if (try? run.run()) != nil {
                run.waitUntilExit()
                if run.terminationStatus == 0 { return }
            }
            DispatchQueue.main.async { offerSetup(value) }
        }
    }

    private static func offerSetup(_ value: Int) {
        let alert = NSAlert()
        alert.messageText = "Switch Low Power Mode without a password"
        alert.informativeText = """
            macOS only lets Shortcuts or an administrator change Low Power Mode. Make this shortcut once \
            and Rimshot will use it from then on:

            1. In Shortcuts, click + to make a new shortcut.
            2. Add the action “Set Low Power Mode” and change “Turn” to “Toggle”.
            3. Name the shortcut “\(shortcutName)” (it's copied to your clipboard).
            """
        alert.addButton(withTitle: "Open Shortcuts")
        alert.addButton(withTitle: "Use Password This Time")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(shortcutName, forType: .string)
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Shortcuts.app"))
        case .alertSecondButtonReturn:
            setWithPassword(value)
        default:
            break
        }
    }

    private static func setWithPassword(_ value: Int) {
        let script = "do shell script \"/usr/bin/pmset -a lowpowermode \(value)\" "
            + "with prompt \"Rimshot wants to turn Low Power Mode \(value == 1 ? "on" : "off").\" "
            + "with administrator privileges"
        // A separate process, so the password dialog never blocks the click tap on the main thread.
        do {
            try Process.run(URL(fileURLWithPath: "/usr/bin/osascript"), arguments: ["-e", script])
        } catch {
            NSLog("Rimshot: Low Power Mode failed: %@", error.localizedDescription)
        }
    }
}

// What the on-screen bar should show.
struct BarState: Equatable {
    var visible = false
    var fn = false
    var index = -1
    var slider = false
    var cancelling = false
    var level = -1          // the slider's real level in percent, or -1 if it can't be read
    var steps = 0           // otherwise, quarter steps moved since the slider started
    var charge = 0          // 0...20, how far a hold has charged
    var pressed = false     // the button already fired during this touch
}

// MARK: - Gesture state machine

// Runs on the multitouch callback thread. Tracks exactly one finger; a second
// finger cancels the gesture until every finger lifts.
final class Gestures {
    enum Zone { case none, top, bottom }
    private enum Phase { case idle, ignoring, tracking }

    private let lock = NSLock()
    private var phase = Phase.idle
    private var device: UnsafeMutableRawPointer?
    private var fingerID: Int32 = 0
    private var zone = Zone.none
    private var settings = Settings.load()
    private var bar = TouchBarLayout.items()
    private var startPos = MTPoint(x: 0, y: 0)
    private var lastPos = MTPoint(x: 0, y: 0)
    private var anchorX: Float = 0
    private var startTime: Double = 0
    private var maxMove: Float = 0
    private var stepped = false
    private var observing = false   // true while the trackpad viewer is open

    // Touch Bar
    private var barShown = false
    private var barFn = false
    private var barIndex = -1
    private var barHoldStart: Double = 0
    private var barHoldX: Float = 0
    private var barHoldTicks = 0
    private var barCharge = 0
    private var barSliderItem: BarItem?
    private var limit = SliderLimit()
    private var limitReady = false
    private var atLimit = false
    private var barCancelling = false
    private var barFired = false
    private var barState = BarState()

    // Click swallowing (see shouldSwallow)
    private var swallowClicksUntil: Double = 0
    private var swallowedDown = false

    func setObserving(_ on: Bool) {
        lock.lock()
        observing = on
        lock.unlock()
    }

    func handle(device: UnsafeMutableRawPointer?, touches: UnsafeMutableRawPointer?, count: Int) {
        lock.lock()
        defer { lock.unlock() }
        defer { if observing { publish(touches, count) } }

        // While a gesture is in progress, ignore other trackpads.
        if phase != .idle, self.device != device { return }

        var contacts = 0
        var contact: MTTouch?
        if let touches, count > 0 {
            let buffer = touches.assumingMemoryBound(to: MTTouch.self)
            for i in 0..<count where buffer[i].state == 4 || buffer[i].state == 5 {
                contacts += 1
                contact = buffer[i]
            }
        }
        let now = ProcessInfo.processInfo.systemUptime

        switch (phase, contacts) {
        case (.idle, 0):
            break
        case (_, 0):
            if phase == .tracking { lift(now) }
            phase = .idle
            self.device = nil
        case (_, 2...):
            if phase == .tracking { cancel(); report("Cancelled: second finger") }
            phase = .ignoring
            self.device = device
        case (.idle, 1):
            begin(contact!, device: device, now: now)
        case (.tracking, 1):
            move(contact!, now: now)
        default:
            break
        }
    }

    private func zoneFor(_ p: MTPoint) -> Zone {
        if settings.topEdge && p.y >= 1 - EDGE_WIDTH { return .top }
        if settings.mediaStrip && p.y <= EDGE_WIDTH { return .bottom }
        return .none
    }

    private func begin(_ touch: MTTouch, device: UnsafeMutableRawPointer?, now: Double) {
        self.device = device
        settings = Settings.load()
        bar = TouchBarLayout.items()
        let p = touch.normalized.pos
        zone = zoneFor(p)
        if DEBUG { NSLog("Rimshot: down at (%.3f, %.3f) zone=%@", p.x, p.y, "\(zone)") }
        guard zone != .none else {
            phase = .ignoring
            return
        }
        phase = .tracking
        fingerID = touch.identifier
        startPos = p
        lastPos = p
        anchorX = p.x
        startTime = now
        maxMove = 0
        stepped = false
        barShown = false
        barIndex = -1
        barSliderItem = nil
        limitReady = false
        atLimit = false
        barCancelling = false
        barFired = false
        barHoldTicks = 0
        barCharge = 0
        if zone != .bottom { DispatchQueue.main.async { Cursor.remember() } }
    }

    private func move(_ touch: MTTouch, now: Double) {
        guard touch.identifier == fingerID else {
            cancel()
            phase = .ignoring
            return
        }
        let p = touch.normalized.pos
        lastPos = p
        maxMove = max(maxMove, hypot(p.x - startPos.x, p.y - startPos.y))

        if zone == .top {
            if settings.touchBar { moveBar(p, now) } else { slideTop(p) }
        }
    }

    // Top edge without Touch Bar mode: a horizontal keyboard light slider, right is up.
    private func slideTop(_ p: MTPoint) {
        if !stepped && abs(p.y - startPos.y) > 2 * EDGE_WIDTH {
            if DEBUG { NSLog("Rimshot: finger left the top edge, ignoring") }
            report("Ignored: moved down (cursor move)")
            phase = .ignoring
            return
        }
        var dx = p.x - anchorX
        while dx >= TOP_STEP { step(up: true); anchorX += TOP_STEP; dx -= TOP_STEP }
        while dx <= -TOP_STEP { step(up: false); anchorX -= TOP_STEP; dx += TOP_STEP }
    }

    // Top edge in Touch Bar mode: rest to show the bar, slide to pick, lift to press,
    // hold a slider button to adjust it.
    private func moveBar(_ p: MTPoint, _ now: Double) {
        if !barShown {
            if abs(p.y - startPos.y) > 2 * EDGE_WIDTH {
                if DEBUG { NSLog("Rimshot: finger left the top edge before the bar appeared, ignoring") }
                report("Ignored: moved down (cursor move)")
                phase = .ignoring
                return
            }
            guard now - startTime >= BAR_DWELL else { return }
            barShown = true
            if DEBUG { NSLog("Rimshot: touch bar shown") }
            DispatchQueue.main.async { Cursor.freeze() }
        }

        if let item = barSliderItem, case let .slider(upKey, downKey) = item.action {
            var dx = p.x - anchorX
            while dx >= TOP_STEP {
                step(up: true, keys: (upKey, downKey, item.title))
                anchorX += TOP_STEP; dx -= TOP_STEP
            }
            while dx <= -TOP_STEP {
                step(up: false, keys: (upKey, downKey, item.title))
                anchorX -= TOP_STEP; dx += TOP_STEP
            }
            updateBar()
            return
        }

        let fn = CGEventSource.flagsState(.combinedSessionState).contains(.maskSecondaryFn)
        let items = fn ? FN_ITEMS : bar
        let index = min(items.count - 1, max(0, Int(p.x * Float(items.count))))
        barCancelling = p.y < 1 - BAR_CANCEL_DEPTH

        if barCancelling {
            resetHold(now, p.x)
        } else if index != barIndex || fn != barFn {
            barIndex = index
            barFn = fn
            resetHold(now, p.x)
            if settings.haptics { DispatchQueue.main.async { Haptics.tick() } }
        } else if abs(p.x - barHoldX) >= BAR_HOLD_MOVE {
            resetHold(now, p.x)
        } else if !barFired {
            charge(items[index], now: now, x: p.x)
        }
        updateBar()
    }

    private func resetHold(_ now: Double, _ x: Float) {
        barHoldStart = now
        barHoldX = x
        barHoldTicks = 0
        barCharge = 0
    }

    // Holding still on a button charges it up with quickening haptics, then fires it.
    private func charge(_ item: BarItem, now: Double, x: Float) {
        let progress = (now - barHoldStart) / BAR_HOLD
        let due = BAR_CHARGE_TICKS.filter { progress >= $0 }.count
        if due > barHoldTicks {
            barHoldTicks = due
            if settings.haptics {
                DispatchQueue.main.async { Haptics.charge(due, of: BAR_CHARGE_TICKS.count) }
            }
        }
        barCharge = progress < BAR_CHARGE_TICKS[0] ? 0 : min(20, Int(progress * 20))
        guard progress >= 1 else { return }

        if settings.haptics { DispatchQueue.main.async { Haptics.thump() } }
        barCharge = 0
        if item.isSlider {
            barSliderItem = item
            anchorX = x
            if case let .slider(upKey, _) = item.action { startLimit(upKey: upKey) }
            report("Touch Bar: adjusting \(item.title)\(limit.percent >= 0 ? " (\(limit.percent)%)" : "")")
        } else {
            barFired = true
            fire(item)
        }
    }

    private func fire(_ item: BarItem) {
        if item.isSlider {
            report("Touch Bar: hold \(item.title) to adjust")
            return
        }
        if DEBUG { NSLog("Rimshot: touch bar %@", item.title) }
        report("Touch Bar: \(item.title)")
        DispatchQueue.main.async { perform(item) }
    }

    private func updateBar() {
        let state = BarState(visible: barShown, fn: barFn, index: barIndex, slider: barSliderItem != nil,
                             cancelling: barCancelling, level: limit.percent, steps: limit.units,
                             charge: barCharge, pressed: barFired)
        guard state != barState else { return }
        barState = state
        DispatchQueue.main.async { touchBarHUD?.update(state) }
    }

    private func hideBar() {
        barShown = false
        barSliderItem = nil
        updateBar()
    }

    private func startLimit(upKey: Int32) {
        limit = SliderLimit(level: Levels.read(upKey: upKey))
        limitReady = true
        atLimit = false
    }

    private func step(up: Bool, keys: (up: Int32, down: Int32, name: String)? = nil) {
        let first = !stepped
        stepped = true
        let upKey = keys?.up ?? KEY_ILLUMINATION_UP
        let key = up ? upKey : (keys?.down ?? KEY_ILLUMINATION_DOWN)
        let name = keys?.name ?? "Keyboard light"
        let fine = CGEventSource.flagsState(.combinedSessionState).isSuperset(of: [.maskShift, .maskAlternate])
        let haptics = settings.haptics
        if !limitReady { startLimit(upKey: upKey) }

        // At 0% or 100%: no more key presses or ticks, just one bump when the edge is reached.
        guard limit.advance(up: up, fine: fine, reread: { Levels.read(upKey: upKey) }) else {
            if !atLimit {
                atLimit = true
                report("\(name) at \(up ? "maximum" : "minimum")")
                DispatchQueue.main.async { if haptics { Haptics.edge() } }
            }
            if first { DispatchQueue.main.async { Cursor.freeze() } }
            return
        }
        atLimit = false
        if DEBUG { NSLog("Rimshot: step %@ %@%@", name, up ? "up" : "down", fine ? " (fine)" : "") }
        report("\(name) \(up ? "▲" : "▼")\(fine ? "  (fine ¼ step)" : "")")
        DispatchQueue.main.async {
            if first { Cursor.freeze() }
            MediaKeys.press(key, fine: fine)
            if haptics { Haptics.tick() }
        }
    }

    private func lift(_ now: Double) {
        let isTap = now - startTime <= TAP_MAX_TIME && maxMove <= TAP_MAX_MOVE
        switch zone {
        case .top where settings.touchBar:
            guard barShown else { break }
            swallowClicksUntil = now + CLICK_GRACE
            if barCancelling {
                report("Touch Bar: cancelled")
            } else if barSliderItem == nil && !barFired && barIndex >= 0 {
                fire((barFn ? FN_ITEMS : bar)[barIndex])
            }
            hideBar()
            DispatchQueue.main.async { Cursor.release() }
        case .top:
            if stepped { DispatchQueue.main.async { Cursor.release() } }
        case .bottom:
            let dx = lastPos.x - startPos.x
            let dy = lastPos.y - startPos.y
            if abs(dx) >= SWIPE_MIN && abs(dx) > 2 * abs(dy) {
                let key = dx > 0 ? KEY_NEXT : KEY_PREVIOUS
                if DEBUG { NSLog("Rimshot: %@ track", dx > 0 ? "next" : "previous") }
                report(dx > 0 ? "Next track ▶▶" : "◀◀ Previous track")
                DispatchQueue.main.async { MediaKeys.press(key) }
            } else if isTap && settings.tapToPlay {
                if DEBUG { NSLog("Rimshot: play/pause") }
                report("Play / Pause")
                DispatchQueue.main.async { MediaKeys.press(KEY_PLAY) }
            }
        case .none:
            break
        }
    }

    private func cancel() {
        if stepped || barShown { DispatchQueue.main.async { Cursor.release() } }
        stepped = false
        if barShown { hideBar() }
    }

    // MARK: Click swallowing

    // Called by the click event tap on the main thread. Returns true to drop the click,
    // so tapping or pressing on the bar doesn't also click whatever is under the cursor.
    func shouldSwallow(_ type: CGEventType) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        switch type {
        case .leftMouseDown:
            swallowedDown = swallowDown(ProcessInfo.processInfo.systemUptime)
            return swallowedDown
        case .leftMouseDragged:
            return swallowedDown
        case .leftMouseUp:
            defer { swallowedDown = false }
            return swallowedDown
        default:
            return false
        }
    }

    private func swallowDown(_ now: Double) -> Bool {
        if phase == .tracking && zone == .top && settings.touchBar {
            guard barShown else {
                // A real click before the bar appears is just a click.
                phase = .ignoring
                return false
            }
            // Clicking while the bar is up presses the highlighted button.
            if barSliderItem == nil && !barCancelling && !barFired && barIndex >= 0 {
                barFired = true
                fire((barFn ? FN_ITEMS : bar)[barIndex])
            }
            return true
        }
        return now < swallowClicksUntil
    }

    // MARK: Viewer feed (only while the viewer is open)

    private func report(_ text: String) {
        guard observing else { return }
        DispatchQueue.main.async { viewer?.log(text) }
    }

    private func publish(_ touches: UnsafeMutableRawPointer?, _ count: Int) {
        var dots: [TouchDot] = []
        if let touches, count > 0 {
            let buffer = touches.assumingMemoryBound(to: MTTouch.self)
            for i in 0..<count where (1...7).contains(buffer[i].state) {
                let t = buffer[i]
                dots.append(TouchDot(id: t.identifier, pos: t.normalized.pos, size: t.size,
                                     contact: t.state == 4 || t.state == 5))
            }
        }
        let snapshot = TouchSnapshot(
            dots: dots, zone: phase == .tracking ? zone : .none, ignoring: phase == .ignoring,
            trackedID: fingerID, startPos: startPos, stepped: stepped, barShown: barShown)
        DispatchQueue.main.async { viewer?.update(snapshot) }
    }
}

let gestures = Gestures()

// MARK: - Click event tap

var clickTap: CFMachPort?

let clickTapCallback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let clickTap { CGEvent.tapEnable(tap: clickTap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    return gestures.shouldSwallow(type) ? nil : Unmanaged.passUnretained(event)
}

// Needs Accessibility permission; returns false until it's granted.
func startClickTap() -> Bool {
    let mask = (1 << CGEventType.leftMouseDown.rawValue)
        | (1 << CGEventType.leftMouseUp.rawValue)
        | (1 << CGEventType.leftMouseDragged.rawValue)
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                      eventsOfInterest: CGEventMask(mask), callback: clickTapCallback,
                                      userInfo: nil) else {
        NSLog("Rimshot: couldn't create the click event tap (Accessibility not granted?)")
        return false
    }
    clickTap = tap
    let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    NSLog("Rimshot: click event tap installed")
    return true
}

// MARK: - Touch Bar overlay

var touchBarHUD: TouchBarHUD?

// A slim floating bar at the bottom of the screen, shown while a finger rests on the top edge.
final class TouchBarHUD {
    private let panel: NSPanel
    private let barView = TouchBarView()
    private var shown = false
    private var generation = 0

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 860, height: 60),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let blur = NSVisualEffectView(frame: panel.contentRect(forFrameRect: panel.frame))
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 16
        blur.layer?.masksToBounds = true
        barView.frame = blur.bounds
        barView.autoresizingMask = [.width, .height]
        blur.addSubview(barView)
        panel.contentView = blur
    }

    func update(_ state: BarState) {
        barView.state = state
        barView.needsDisplay = true
        if state.visible != shown {
            shown = state.visible
            if shown { show() } else { hide() }
        }
    }

    private func show() {
        generation += 1
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let width = min(860, area.width - 80)
        panel.setFrame(NSRect(x: area.midX - width / 2, y: area.minY + 20, width: width, height: 60), display: true)
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            panel.animator().alphaValue = 1
        }
    }

    private func hide() {
        generation += 1
        let current = generation
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.15
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.generation == current else { return }
            self.panel.orderOut(nil)
        })
    }
}

final class TouchBarView: NSView {
    var state = BarState()

    override func draw(_ dirtyRect: NSRect) {
        let items = state.fn ? FN_ITEMS : TouchBarLayout.items()
        let inner = bounds.insetBy(dx: 8, dy: 8)
        if state.slider, items.indices.contains(state.index) {
            drawSlider(items[state.index], in: inner)
            return
        }

        let width = inner.width / CGFloat(items.count)
        for (i, item) in items.enumerated() {
            let r = NSRect(x: inner.minX + CGFloat(i) * width, y: inner.minY, width: width, height: inner.height)
                .insetBy(dx: 3, dy: 0)
            let selected = i == state.index && !state.cancelling
            let shape = NSBezierPath(roundedRect: r, xRadius: 9, yRadius: 9)
            (selected ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.08)).setFill()
            shape.fill()
            if selected && state.charge > 0 {
                // As the hold charges, a glow grows from the middle of the button out to its edges.
                let f = CGFloat(state.charge) / 20
                let glow = NSRect(x: r.midX - r.width * f / 2, y: r.midY - r.height * f / 2,
                                  width: r.width * f, height: r.height * f)
                NSColor.white.withAlphaComponent(0.18 + 0.17 * f).setFill()
                NSBezierPath(roundedRect: glow, xRadius: 9 * f, yRadius: 9 * f).fill()
            }
            let idle = item.isOn ? NSColor.systemYellow : NSColor.labelColor
            let color: NSColor = selected ? .white : idle.withAlphaComponent(state.cancelling ? 0.3 : 0.85)
            let caption: String? = !selected ? nil
                : state.pressed ? "✓ done" : (item.isSlider ? "hold to adjust" : (state.charge > 0 ? "hold…" : nil))
            drawContent(item, in: r, color: color, caption: caption)
        }

        if state.cancelling {
            text("Release to cancel", at: NSPoint(x: bounds.midX, y: bounds.midY), size: 15,
                 weight: .bold, color: .labelColor)
        }
    }

    private func drawSlider(_ item: BarItem, in r: NSRect) {
        NSColor.controlAccentColor.withAlphaComponent(0.25).setFill()
        NSBezierPath(roundedRect: r, xRadius: 9, yRadius: 9).fill()

        let left = NSRect(x: r.minX + 8, y: r.minY, width: 170, height: r.height)
        if let symbol = item.symbol, let image = symbolImage(symbol, color: .labelColor) {
            image.draw(in: NSRect(x: left.minX + 6, y: r.midY - image.size.height / 2,
                                  width: image.size.width, height: image.size.height))
        }
        text(item.title, at: NSPoint(x: left.minX + 40, y: r.midY), size: 14, weight: .semibold,
             color: .labelColor, alignLeft: true)

        let track = NSRect(x: r.minX + 190, y: r.midY - 2, width: r.width - 290, height: 4)
        text("◀", at: NSPoint(x: track.minX - 12, y: r.midY), size: 12, weight: .regular, color: .secondaryLabelColor)
        text("▶", at: NSPoint(x: track.maxX + 12, y: r.midY), size: 12, weight: .regular, color: .secondaryLabelColor)
        NSColor.labelColor.withAlphaComponent(0.25).setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        // The knob shows the real level. If it couldn't be read, it shows how far the slider has
        // moved from where it started, within one full range either way.
        let fraction: CGFloat
        let label: String
        if state.level >= 0 {
            fraction = CGFloat(state.level) / 100
            label = "\(state.level)%"
        } else {
            fraction = 0.5 + CGFloat(state.steps) / 128
            let steps = Double(state.steps) / 4
            label = state.steps == 0 ? "0" : String(format: steps == steps.rounded() ? "%+.0f" : "%+.2f", steps)
        }
        let knobX = track.minX + fraction * track.width
        NSColor.controlAccentColor.setFill()
        if state.level >= 0 {
            NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: knobX - track.minX, height: track.height),
                         xRadius: 2, yRadius: 2).fill()
        }
        NSBezierPath(ovalIn: NSRect(x: knobX - 8, y: r.midY - 8, width: 16, height: 16)).fill()

        text(label, at: NSPoint(x: r.maxX - 40, y: r.midY), size: 14, weight: .semibold, color: .labelColor)
    }

    private func drawContent(_ item: BarItem, in r: NSRect, color: NSColor, caption: String?) {
        let lift: CGFloat = caption == nil ? 0 : 6
        if let symbol = item.currentSymbol, let image = symbolImage(symbol, color: color) {
            image.draw(in: NSRect(x: r.midX - image.size.width / 2, y: r.midY - image.size.height / 2 + lift,
                                  width: image.size.width, height: image.size.height))
        } else {
            text(item.title, at: NSPoint(x: r.midX, y: r.midY + lift), size: 14, weight: .semibold, color: color)
        }
        if let caption {
            text(caption, at: NSPoint(x: r.midX, y: r.minY + 8), size: 9, weight: .medium, color: color)
        }
    }

    private func symbolImage(_ name: String, color: NSColor) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }

    private func text(_ string: String, at point: NSPoint, size: CGFloat, weight: NSFont.Weight,
                      color: NSColor, alignLeft: Bool = false) {
        let str = NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color,
        ])
        let sz = str.size()
        str.draw(at: NSPoint(x: alignLeft ? point.x : point.x - sz.width / 2, y: point.y - sz.height / 2))
    }
}

// MARK: - Customize Touch Bar

var customizer: CustomizeController?

extension NSPasteboard.PasteboardType {
    static let barItem = NSPasteboard.PasteboardType("dev.rimshot.baritem")
}

// How a button looks in the editor and the palette.
enum ButtonArt {
    static func draw(_ item: BarItem, in r: NSRect, fill: NSColor, ink: NSColor, label: String?) {
        fill.setFill()
        NSBezierPath(roundedRect: r, xRadius: 9, yRadius: 9).fill()
        let lift: CGFloat = label == nil ? 0 : 7
        let config = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [ink]))
        if let name = item.currentSymbol,
           let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) {
            image.draw(in: NSRect(x: r.midX - image.size.width / 2, y: r.midY - image.size.height / 2 + lift,
                                  width: image.size.width, height: image.size.height))
        } else {
            text(item.title, at: NSPoint(x: r.midX, y: r.midY + lift), size: 14, weight: .semibold, color: ink)
        }
        if let label {
            text(label, at: NSPoint(x: r.midX, y: r.minY + 10), size: 10, weight: .medium,
                 color: ink.withAlphaComponent(0.7))
        }
    }

    static func image(_ item: BarItem, size: NSSize, label: String?) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            draw(item, in: rect, fill: .controlAccentColor, ink: .white, label: label)
            return true
        }
    }

    private static func text(_ string: String, at point: NSPoint, size: CGFloat, weight: NSFont.Weight, color: NSColor) {
        let str = NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color,
        ])
        let sz = str.size()
        str.draw(at: NSPoint(x: point.x - sz.width / 2, y: point.y - sz.height / 2))
    }
}

// The bar being edited. Drag a button sideways to move it, or off the bar to remove it.
final class BarEditorView: NSView, NSDraggingSource {
    var ids: [String] = [] { didSet { needsDisplay = true } }
    var onChange: (([String]) -> Void)?

    private var dragIndex: Int?     // the bar button being dragged
    private var dropIndex: Int?     // where the dragged button would land
    private var downPoint: NSPoint?
    private var downIndex: Int?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.barItem])
    }

    required init?(coder: NSCoder) { fatalError() }

    private var inner: NSRect { bounds.insetBy(dx: 8, dy: 8) }

    // The dragged button is lifted out, and a gap opens where it would land.
    private var shown: [String?] {
        var list: [String?] = ids
        if let dragIndex { list.remove(at: dragIndex) }
        if let dropIndex { list.insert(nil, at: min(dropIndex, list.count)) }
        return list
    }

    private func slot(_ i: Int, of n: Int) -> NSRect {
        let width = inner.width / CGFloat(max(n, 1))
        return NSRect(x: inner.minX + CGFloat(i) * width, y: inner.minY, width: width, height: inner.height)
            .insetBy(dx: 3, dy: 0)
    }

    private func label(_ item: BarItem) -> String? { item.symbol == nil ? nil : item.short }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 16, yRadius: 16).fill()
        let list = shown
        for (i, id) in list.enumerated() {
            let r = slot(i, of: list.count)
            if let id, let item = TouchBarLayout.item(id) {
                ButtonArt.draw(item, in: r, fill: NSColor(white: 1, alpha: 0.13),
                               ink: item.isOn ? .systemYellow : .white, label: label(item))
            } else {
                NSColor.controlAccentColor.withAlphaComponent(0.4).setFill()
                NSBezierPath(roundedRect: r, xRadius: 9, yRadius: 9).fill()
            }
        }
    }

    private func index(at p: NSPoint) -> Int? {
        guard inner.contains(p), !ids.isEmpty else { return nil }
        return min(ids.count - 1, Int((p.x - inner.minX) / (inner.width / CGFloat(ids.count))))
    }

    private func commit(_ list: [String]) {
        ids = list
        onChange?(list)
    }

    func remove(at i: Int) {
        guard ids.count > TouchBarLayout.minCount else { NSSound.beep(); return }
        var list = ids
        list.remove(at: i)
        commit(list)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        downPoint = p
        downIndex = index(at: p)
        if event.clickCount == 2, let i = downIndex {
            downPoint = nil
            remove(at: i)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = downPoint, let i = downIndex, let item = TouchBarLayout.item(ids[i]) else { return }
        let p = convert(event.locationInWindow, from: nil)
        guard hypot(p.x - start.x, p.y - start.y) > 3 else { return }
        downPoint = nil

        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(item.id, forType: .barItem)
        let dragItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
        let r = slot(i, of: ids.count)
        dragItem.setDraggingFrame(r, contents: ButtonArt.image(item, size: r.size, label: label(item)))
        dragIndex = i
        dropIndex = i
        let session = beginDraggingSession(with: [dragItem], event: event, source: self)
        // A button dragged off the bar is removed, so don't animate it back, unless the bar is at its minimum.
        session.animatesToStartingPositionsOnCancelOrFail = ids.count <= TouchBarLayout.minCount
        needsDisplay = true
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        // Still set means it was dropped somewhere other than the bar: take it off.
        let removed = dragIndex
        dragIndex = nil
        dropIndex = nil
        if let removed { remove(at: removed) }
        needsDisplay = true
    }

    override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation { draggingUpdated(info) }

    override func draggingUpdated(_ info: NSDraggingInfo) -> NSDragOperation {
        guard let id = info.draggingPasteboard.string(forType: .barItem) else { return [] }
        let fromBar = dragIndex != nil
        if !fromBar && (ids.contains(id) || ids.count >= TouchBarLayout.maxCount) {
            if dropIndex != nil { dropIndex = nil; needsDisplay = true }
            return []
        }
        let p = convert(info.draggingLocation, from: nil)
        let slots = ids.count + (fromBar ? 0 : 1)
        let i = max(0, min(slots - 1, Int((p.x - inner.minX) / (inner.width / CGFloat(slots)))))
        if dropIndex != i { dropIndex = i; needsDisplay = true }
        return .move
    }

    override func draggingExited(_ info: NSDraggingInfo?) {
        dropIndex = nil
        needsDisplay = true
    }

    override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
        guard let id = info.draggingPasteboard.string(forType: .barItem), let at = dropIndex else { return false }
        var list = ids
        if let from = dragIndex {
            list.remove(at: from)
            dragIndex = nil
        }
        list.insert(id, at: min(at, list.count))
        dropIndex = nil
        commit(list)
        return true
    }
}

// Every button there is. Drag one onto the bar, or double-click it to add it to the end.
final class PaletteView: NSView, NSDraggingSource {
    static let cell = NSSize(width: 104, height: 64)
    static let gap: CGFloat = 8
    static let columns = 6
    static var size: NSSize {
        let rows = (BAR_CATALOG.count + columns - 1) / columns
        return NSSize(width: CGFloat(columns) * (cell.width + gap) - gap, height: CGFloat(rows) * (cell.height + gap) - gap)
    }

    var used: Set<String> = [] { didSet { needsDisplay = true } }
    var full = false { didSet { needsDisplay = true } }
    var onAdd: ((String) -> Void)?

    private var downPoint: NSPoint?
    private var downIndex: Int?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.barItem])
    }

    required init?(coder: NSCoder) { fatalError() }

    private func frame(of i: Int) -> NSRect {
        let col = i % Self.columns, row = i / Self.columns
        return NSRect(x: CGFloat(col) * (Self.cell.width + Self.gap),
                      y: bounds.height - CGFloat(row + 1) * Self.cell.height - CGFloat(row) * Self.gap,
                      width: Self.cell.width, height: Self.cell.height)
    }

    private func available(_ item: BarItem) -> Bool { !used.contains(item.id) && !full }

    override func draw(_ dirtyRect: NSRect) {
        for (i, item) in BAR_CATALOG.enumerated() {
            let free = available(item)
            let ink: NSColor = !free ? .tertiaryLabelColor : (item.isOn ? .systemYellow : .labelColor)
            ButtonArt.draw(item, in: frame(of: i), fill: NSColor.labelColor.withAlphaComponent(free ? 0.08 : 0.03),
                           ink: ink, label: item.symbol == nil ? nil : item.title)
        }
    }

    private func index(at p: NSPoint) -> Int? {
        BAR_CATALOG.indices.first { frame(of: $0).contains(p) }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        downPoint = p
        downIndex = index(at: p)
        if event.clickCount == 2, let i = downIndex {
            downPoint = nil
            onAdd?(BAR_CATALOG[i].id)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = downPoint, let i = downIndex, available(BAR_CATALOG[i]) else { return }
        let p = convert(event.locationInWindow, from: nil)
        guard hypot(p.x - start.x, p.y - start.y) > 3 else { return }
        downPoint = nil

        let item = BAR_CATALOG[i]
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(item.id, forType: .barItem)
        let dragItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
        let r = frame(of: i)
        dragItem.setDraggingFrame(r, contents: ButtonArt.image(item, size: r.size,
                                                               label: item.symbol == nil ? nil : item.title))
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    // Bar buttons dropped back here are removed (the bar does the removing when its drag ends).
    override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation {
        guard let id = info.draggingPasteboard.string(forType: .barItem), used.contains(id) else { return [] }
        return .move
    }

    override func performDragOperation(_ info: NSDraggingInfo) -> Bool { true }
}

final class CustomizeController: NSObject {
    private let window: NSWindow
    private let editor = BarEditorView()
    private let palette = PaletteView()
    private let status = NSTextField(labelWithString: "")

    override init() {
        let paletteSize = PaletteView.size
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: paletteSize.width + 56, height: 420),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Customize Touch Bar"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        let intro = NSTextField(wrappingLabelWithString:
            "Drag buttons onto the Touch Bar. Drag them sideways to reorder, or off the bar to remove them. "
            + "Double-clicking also adds or removes a button.")
        intro.textColor = .secondaryLabelColor
        let heading = NSTextField(labelWithString: "Available buttons")
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: 12)
        let reset = NSButton(title: "Restore Default Set", target: self, action: #selector(restoreDefaults))
        let done = NSButton(title: "Done", target: self, action: #selector(close))
        done.keyEquivalent = "\r"

        let content = NSView()
        for view in [intro, editor, heading, palette, status, reset, done] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            intro.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            intro.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            intro.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
            editor.topAnchor.constraint(equalTo: intro.bottomAnchor, constant: 16),
            editor.leadingAnchor.constraint(equalTo: intro.leadingAnchor),
            editor.trailingAnchor.constraint(equalTo: intro.trailingAnchor),
            editor.heightAnchor.constraint(equalToConstant: 64),
            heading.topAnchor.constraint(equalTo: editor.bottomAnchor, constant: 24),
            heading.leadingAnchor.constraint(equalTo: intro.leadingAnchor),
            palette.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 10),
            palette.leadingAnchor.constraint(equalTo: intro.leadingAnchor),
            palette.widthAnchor.constraint(equalToConstant: paletteSize.width),
            palette.heightAnchor.constraint(equalToConstant: paletteSize.height),
            reset.topAnchor.constraint(equalTo: palette.bottomAnchor, constant: 20),
            reset.leadingAnchor.constraint(equalTo: intro.leadingAnchor, constant: -6),
            reset.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
            status.centerYAnchor.constraint(equalTo: reset.centerYAnchor),
            status.leadingAnchor.constraint(equalTo: reset.trailingAnchor, constant: 12),
            done.centerYAnchor.constraint(equalTo: reset.centerYAnchor),
            done.trailingAnchor.constraint(equalTo: intro.trailingAnchor, constant: 6),
            done.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
        ])
        window.contentView = content

        editor.onChange = { [weak self] ids in
            TouchBarLayout.save(ids)
            self?.reload()
        }
        palette.onAdd = { [weak self] id in self?.add(id) }
        NotificationCenter.default.addObserver(self, selector: #selector(powerChanged),
                                               name: .NSProcessInfoPowerStateDidChange, object: nil)
        reload()
        window.center()
    }

    func show() {
        reload()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func reload() {
        let ids = TouchBarLayout.ids()
        editor.ids = ids
        palette.used = Set(ids)
        palette.full = ids.count >= TouchBarLayout.maxCount
        status.stringValue = "\(ids.count) of \(TouchBarLayout.maxCount) buttons. Hold fn for F1–F12."
    }

    private func add(_ id: String) {
        var ids = TouchBarLayout.ids()
        guard !ids.contains(id), ids.count < TouchBarLayout.maxCount else { NSSound.beep(); return }
        ids.append(id)
        TouchBarLayout.save(ids)
        reload()
    }

    @objc private func restoreDefaults() {
        TouchBarLayout.save(TouchBarLayout.defaultIDs)
        reload()
    }

    @objc private func close() { window.close() }

    @objc private func powerChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.editor.needsDisplay = true
            self?.palette.needsDisplay = true
        }
    }
}

// MARK: - Trackpad viewer (testing aid)

struct TouchDot {
    var id: Int32
    var pos: MTPoint
    var size: Float
    var contact: Bool
}

struct TouchSnapshot {
    var dots: [TouchDot] = []
    var zone = Gestures.Zone.none
    var ignoring = false
    var trackedID: Int32 = 0
    var startPos = MTPoint(x: 0, y: 0)
    var stepped = false
    var barShown = false
}

var viewer: ViewerController?

// Draws the trackpad to scale with every zone, live fingers and an action log.
final class TrackpadView: NSView {
    var snapshot = TouchSnapshot()
    var events: [(time: Date, text: String)] = []
    var accessibilityGranted = AXIsProcessTrusted()

    private let mediaColor = NSColor.systemPurple
    private let keyboardColor = NSColor.systemGreen
    private let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.S"
        return f
    }()

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        let s = Settings.load()
        let snap = snapshot

        // Fit the pad to its real aspect ratio above the status area.
        let aspect: CGFloat = trackpadSize.height > 0
            ? CGFloat(trackpadSize.width) / CGFloat(trackpadSize.height) : 1.6
        let statusHeight: CGFloat = 150
        let area = bounds.insetBy(dx: 24, dy: 16)
        let padArea = NSRect(x: area.minX, y: area.minY + statusHeight,
                             width: area.width, height: max(area.height - statusHeight, 50))
        var w = padArea.width, h = w / aspect
        if h > padArea.height { h = padArea.height; w = h * aspect }
        let pad = NSRect(x: padArea.midX - w / 2, y: padArea.midY - h / 2, width: w, height: h)

        func rect(_ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float) -> NSRect {
            NSRect(x: pad.minX + CGFloat(x0) * w, y: pad.minY + CGFloat(y0) * h,
                   width: CGFloat(x1 - x0) * w, height: CGFloat(y1 - y0) * h)
        }
        func point(_ p: MTPoint) -> NSPoint {
            NSPoint(x: pad.minX + CGFloat(p.x) * w, y: pad.minY + CGFloat(p.y) * h)
        }

        // Pad surface.
        let padPath = NSBezierPath(roundedRect: pad, xRadius: 16, yRadius: 16)
        NSColor.controlBackgroundColor.setFill()
        padPath.fill()
        NSGraphicsContext.saveGraphicsState()
        padPath.addClip()

        text("normal trackpad", at: NSPoint(x: pad.midX, y: pad.midY), size: 13,
             color: .tertiaryLabelColor, weight: .regular)

        // Bottom media strip.
        let strip = rect(0, 0, 1, EDGE_WIDTH)
        if s.mediaStrip {
            fill(strip, mediaColor, alpha: snap.zone == .bottom ? 0.45 : 0.22)
            let label = "◀◀ PREV   ·   swipe   ·   NEXT ▶▶" + (s.tapToPlay ? "      tap: ▶︎❙❙" : "")
            text(label, at: NSPoint(x: strip.midX, y: strip.midY), size: 10, color: mediaColor)
        } else {
            dashedRect(strip, color: .tertiaryLabelColor)
            text("media strip off", at: NSPoint(x: strip.midX, y: strip.midY), size: 10,
                 color: .tertiaryLabelColor, weight: .regular)
        }

        // Top strip: Touch Bar or keyboard light slider.
        let top = rect(0, 1 - EDGE_WIDTH, 1, 1)
        if s.topEdge && s.touchBar {
            fill(top, keyboardColor, alpha: snap.zone == .top ? 0.45 : 0.22)
            text("TOUCH BAR  ·  rest, slide, lift", at: NSPoint(x: top.midX, y: top.midY),
                 size: 10, color: keyboardColor)
            // Where each button sits once the bar is up (it spans the full width).
            let items = TouchBarLayout.items()
            let n = items.count
            let labelY = 1 - EDGE_WIDTH - 0.035
            for (i, item) in items.enumerated() {
                let x = (Float(i) + 0.5) / Float(n)
                text(item.short, at: point(MTPoint(x: x, y: labelY)), size: 9,
                     color: keyboardColor.withAlphaComponent(0.8), weight: .medium)
                if i > 0 {
                    let bx = Float(i) / Float(n)
                    let divider = NSBezierPath()
                    divider.move(to: point(MTPoint(x: bx, y: labelY - 0.025)))
                    divider.line(to: point(MTPoint(x: bx, y: 1 - EDGE_WIDTH)))
                    keyboardColor.withAlphaComponent(0.35).setStroke()
                    divider.stroke()
                }
            }
        } else if s.topEdge {
            fill(top, keyboardColor, alpha: snap.zone == .top ? 0.45 : 0.22)
            text("◀ dimmer   ·   KEYBOARD LIGHT   ·   brighter ▶", at: NSPoint(x: top.midX, y: top.midY),
                 size: 10, color: keyboardColor)
        } else {
            dashedRect(top, color: .tertiaryLabelColor)
            text("keyboard light off", at: NSPoint(x: top.midX, y: top.midY), size: 10,
                 color: .tertiaryLabelColor, weight: .regular)
        }

        if snap.zone == .top && s.touchBar {
            let limit = snap.barShown ? 1 - BAR_CANCEL_DEPTH : snap.startPos.y - 2 * EDGE_WIDTH
            dashedLine(from: point(MTPoint(x: 0, y: limit)), to: point(MTPoint(x: 1, y: limit)),
                       color: .systemRed)
        } else if snap.zone == .top {
            var k: Float = -60
            while k <= 60 {
                let x = snap.startPos.x + k * TOP_STEP
                if x >= 0 && x <= 1 {
                    let a = point(MTPoint(x: x, y: 1 - EDGE_WIDTH)), b = point(MTPoint(x: x, y: 1))
                    let tick = NSBezierPath()
                    tick.move(to: a); tick.line(to: b)
                    tick.lineWidth = k == 0 ? 2 : 1
                    NSColor.labelColor.withAlphaComponent(k == 0 ? 0.8 : 0.35).setStroke()
                    tick.stroke()
                }
                k += 1
            }
            if !snap.stepped {
                let limit = snap.startPos.y - 2 * EDGE_WIDTH
                dashedLine(from: point(MTPoint(x: 0, y: limit)), to: point(MTPoint(x: 1, y: limit)),
                           color: .systemRed)
            }
        }

        // Fingers.
        for dot in snap.dots {
            let c = point(dot.pos)
            let r = 9 + CGFloat(min(max(dot.size, 0), 3)) * 5
            let circle = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            let tracked = snap.zone != .none && dot.id == snap.trackedID
            let color: NSColor = tracked ? zoneColor(snap.zone, s) : (snap.ignoring ? .systemGray : .labelColor)
            if dot.contact {
                color.withAlphaComponent(0.75).setFill()
                circle.fill()
            }
            color.setStroke()
            circle.lineWidth = 2
            circle.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor.separatorColor.setStroke()
        padPath.lineWidth = 1.5
        padPath.stroke()

        drawStatus(in: NSRect(x: area.minX, y: area.minY, width: area.width, height: statusHeight - 12), snap, s)
    }

    private func drawStatus(in r: NSRect, _ snap: TouchSnapshot, _ s: Settings) {
        let contacts = snap.dots.filter(\.contact).count
        let state: String
        if snap.ignoring { state = "ignoring until all fingers lift" }
        else if snap.zone == .none { state = contacts == 0 ? "idle" : "—" }
        else { state = snap.stepped ? "sliding" : "tracking" }
        let fine = CGEventSource.flagsState(.combinedSessionState).isSuperset(of: [.maskShift, .maskAlternate])
        let size = trackpadSize.width > 0
            ? String(format: "%.0f × %.0f mm", Double(trackpadSize.width) / 100, Double(trackpadSize.height) / 100)
            : "size unknown"

        var lines: [(String, NSColor)] = [
            ("Fingers \(contacts)    Zone \(zoneName(snap.zone, s))    State \(state)    Cursor \(Cursor.frozen ? "frozen" : "free")    ⇧⌥ fine \(fine ? "held" : "off")",
             .labelColor),
            ("Accessibility \(accessibilityGranted ? "granted ✓" : "NOT granted ✗ (keys won't reach macOS)")    Trackpad \(size)",
             accessibilityGranted ? .secondaryLabelColor : .systemRed),
        ]
        if events.isEmpty {
            lines.append(("Actions appear here as they fire.", .tertiaryLabelColor))
        }
        for (i, e) in events.enumerated() {
            lines.append(("\(clock.string(from: e.time))   \(e.text)",
                          NSColor.labelColor.withAlphaComponent(i == 0 ? 1 : max(0.25, 0.8 - CGFloat(i) * 0.12))))
        }

        var y = r.maxY
        for (i, (line, color)) in lines.enumerated() {
            let font = i < 2 ? NSFont.systemFont(ofSize: 12, weight: i == 0 ? .medium : .regular)
                             : NSFont.monospacedSystemFont(ofSize: 12, weight: i == 2 ? .semibold : .regular)
            let str = NSAttributedString(string: line, attributes: [.font: font, .foregroundColor: color])
            y -= str.size().height + (i == 2 ? 8 : 2)
            if y < r.minY { break }
            str.draw(at: NSPoint(x: r.minX, y: y))
        }
    }

    private func zoneColor(_ zone: Gestures.Zone, _ s: Settings) -> NSColor {
        switch zone {
        case .bottom: return mediaColor
        case .top: return keyboardColor
        case .none: return .labelColor
        }
    }

    private func zoneName(_ zone: Gestures.Zone, _ s: Settings) -> String {
        switch zone {
        case .bottom: return "bottom (media)"
        case .top: return s.touchBar ? "top (touch bar)" : "top (keyboard light)"
        case .none: return "none"
        }
    }

    private func fill(_ r: NSRect, _ color: NSColor, alpha: CGFloat) {
        color.withAlphaComponent(alpha).setFill()
        r.fill(using: .sourceOver)
    }

    private func dashedLine(from a: NSPoint, to b: NSPoint, color: NSColor) {
        let path = NSBezierPath()
        path.move(to: a)
        path.line(to: b)
        path.setLineDash([5, 4], count: 2, phase: 0)
        path.lineWidth = 1
        color.setStroke()
        path.stroke()
    }

    private func dashedRect(_ r: NSRect, color: NSColor) {
        let path = NSBezierPath(rect: r.insetBy(dx: 1, dy: 1))
        path.setLineDash([5, 4], count: 2, phase: 0)
        color.setStroke()
        path.stroke()
    }

    private func text(_ string: String, at center: NSPoint, size: CGFloat, color: NSColor,
                      weight: NSFont.Weight = .semibold, rotated: Bool = false) {
        let str = NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color,
        ])
        let sz = str.size()
        NSGraphicsContext.saveGraphicsState()
        let t = NSAffineTransform()
        t.translateX(by: center.x, yBy: center.y)
        if rotated { t.rotate(byDegrees: 90) }
        t.concat()
        str.draw(at: NSPoint(x: -sz.width / 2, y: -sz.height / 2))
        NSGraphicsContext.restoreGraphicsState()
    }
}

final class ViewerController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let padView = TrackpadView()
    private var boxes: [String: NSButton] = [:]
    private var lastAXCheck = Date.distantPast

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 640),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Rimshot Trackpad View"
        window.isReleasedWhenClosed = false
        window.level = .floating
        // Follow the user to every Space, including full-screen apps, so it never hides behind one.
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.minSize = NSSize(width: 760, height: 480)
        window.delegate = self

        let toggles: [(String, String)] = [
            ("Haptics", "haptics"), ("Top Edge", "topEdge"), ("Touch Bar", "touchBar"),
            ("Media Strip", "mediaStrip"), ("Tap to Play", "tapToPlay"),
        ]
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 14
        for (title, key) in toggles {
            let box = NSButton(checkboxWithTitle: title, target: self, action: #selector(flip(_:)))
            box.identifier = NSUserInterfaceItemIdentifier(key)
            boxes[key] = box
            row.addArrangedSubview(box)
        }

        let content = NSView()
        padView.translatesAutoresizingMaskIntoConstraints = false
        row.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(padView)
        content.addSubview(row)
        NSLayoutConstraint.activate([
            padView.topAnchor.constraint(equalTo: content.topAnchor),
            padView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            padView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            row.topAnchor.constraint(equalTo: padView.bottomAnchor, constant: 4),
            row.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            row.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        window.contentView = content
        window.center()
        window.setFrameAutosaveName("RimshotTrackpadView")

        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged),
                                               name: UserDefaults.didChangeNotification, object: nil)
        settingsChanged()
    }

    func show() {
        gestures.setObserving(true)
        padView.accessibilityGranted = AXIsProcessTrusted()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        gestures.setObserving(false)
    }

    func update(_ snapshot: TouchSnapshot) {
        padView.snapshot = snapshot
        if Date().timeIntervalSince(lastAXCheck) > 2 {
            lastAXCheck = Date()
            padView.accessibilityGranted = AXIsProcessTrusted()
        }
        padView.needsDisplay = true
    }

    func log(_ text: String) {
        padView.events.insert((Date(), text), at: 0)
        if padView.events.count > 6 { padView.events.removeLast() }
        padView.needsDisplay = true
    }

    @objc private func flip(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        UserDefaults.standard.set(sender.state == .on, forKey: key)
    }

    @objc private func settingsChanged() {
        let d = UserDefaults.standard
        for (key, box) in boxes { box.state = d.bool(forKey: key) ? .on : .off }
        boxes["tapToPlay"]?.isEnabled = d.bool(forKey: "mediaStrip")
        boxes["touchBar"]?.isEnabled = d.bool(forKey: "topEdge")
        padView.needsDisplay = true
    }
}

// MARK: - Menu bar app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var deviceCount = 0
    private var layoutOK = true

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: Settings.defaults)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = menuBarIcon()
        menu.delegate = self
        statusItem.menu = menu

        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        NSLog("Rimshot: accessibility trusted = %@", trusted ? "yes" : "no")

        let stride = MemoryLayout<MTTouch>.stride
        NSLog("Rimshot: MTTouch stride = %d", stride)
        if stride != 96 {
            layoutOK = false
            NSLog("Rimshot: MTTouch stride is %d, expected 96; not starting multitouch", stride)
        } else {
            deviceCount = startMultitouch()
        }
        touchBarHUD = TouchBarHUD()
        _ = startClickTap()
        if CommandLine.arguments.contains("--viewer") { showViewer() }
        if CommandLine.arguments.contains("--customize") { showCustomize() }
    }

    // The pixel-rim mark from the app icon as a template image: an 8x8 pixel square outline whose
    // top edge (the trackpad's rim) is solid and whose other sides are faded.
    private func menuBarIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            let unit: CGFloat = 2, origin: CGFloat = 1
            func cells(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, alpha: CGFloat) {
                NSColor.black.withAlphaComponent(alpha).setFill()
                NSRect(x: origin + x * unit, y: origin + y * unit, width: w * unit, height: h * unit).fill()
            }
            cells(1, 0, 6, 1, alpha: 1)
            cells(0, 1, 1, 6, alpha: 0.5)
            cells(7, 1, 1, 6, alpha: 0.5)
            cells(1, 7, 6, 1, alpha: 0.5)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Rimshot"
        return image
    }

    func applicationWillTerminate(_ notification: Notification) {
        Cursor.release()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if !layoutOK {
            menu.addItem(disabled("Touch data layout mismatch, see log"))
            menu.addItem(.separator())
        } else if deviceCount == 0 {
            menu.addItem(disabled("No trackpad found"))
            menu.addItem(.separator())
        }
        if clickTap == nil && AXIsProcessTrusted() { _ = startClickTap() }
        if !AXIsProcessTrusted() {
            menu.addItem(item("Grant Accessibility Access…", #selector(openAccessibility)))
            menu.addItem(.separator())
        }

        menu.addItem(item("Customize Touch Bar…", #selector(showCustomize)))
        menu.addItem(item("Show Trackpad View", #selector(showViewer)))
        menu.addItem(.separator())

        let d = UserDefaults.standard
        menu.addItem(toggle("Haptic Feedback", key: "haptics"))
        menu.addItem(toggle("Top Edge", key: "topEdge"))
        let bar = toggle("Touch Bar (off: keyboard light slider)", key: "touchBar")
        bar.indentationLevel = 1
        bar.isEnabled = d.bool(forKey: "topEdge")
        menu.addItem(bar)
        menu.addItem(toggle("Media Strip", key: "mediaStrip"))
        let tap = toggle("Tap to Play", key: "tapToPlay")
        tap.indentationLevel = 1
        tap.isEnabled = d.bool(forKey: "mediaStrip")
        menu.addItem(tap)
        menu.addItem(.separator())

        let login = item("Open at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: "Quit Rimshot", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func toggle(_ title: String, key: String) -> NSMenuItem {
        let item = item(title, #selector(flip(_:)))
        item.representedObject = key
        item.state = UserDefaults.standard.bool(forKey: key) ? .on : .off
        return item
    }

    @objc private func flip(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        let d = UserDefaults.standard
        d.set(!d.bool(forKey: key), forKey: key)
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            NSLog("Rimshot: Open at Login failed: %@", error.localizedDescription)
        }
    }

    @objc private func showCustomize() {
        if customizer == nil { customizer = CustomizeController() }
        customizer?.show()
    }

    @objc private func showViewer() {
        if viewer == nil { viewer = ViewerController() }
        viewer?.show()
    }

    @objc private func openAccessibility() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

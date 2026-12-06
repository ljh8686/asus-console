import SwiftUI
import AppKit
import IOKit
import IOKit.hid
import IOKit.ps
import Combine
import CoreGraphics
import QuartzCore
import Carbon

// =====================================================================
//  ASUS 控制台（原生 macOS）
//  · 单控制源：合并原 MHelper 的全部受支持能力，卸载 MHelper GUI
//  · 状态栏常驻：每种性能模式一个独立图标 + 名称
//  · 控制项：性能/风扇模式 · 亮度/护眼 · 音量 · 键盘背光 · Fn Lock ·
//            充电上限 · 静默开机自启 · 系统状态
//  硬件通道：MHelper 内核驱动 org.franciumos.mhelper.driver（AsusWMIControl）
// =====================================================================

// MARK: - 覆盖层窗口（软件调光，用于和面板/主窗口区分层级）
final class OverlayWindow: NSWindow {}

// MARK: - 屏幕亮度：全屏覆盖层软件调光（物理可见、免重启）
final class OverlayDimmer {
    static let shared = OverlayDimmer()
    private var dimWin: NSWindow?
    private var warmWin: NSWindow?
    // 高层级：覆盖菜单栏 / 输入法候选窗等高阶浮层（鼠标光标由系统绘制在最上层，见 CursorAutoHide 的空闲隐藏处理）
    private var dimLevel: Int { NSWindow.Level.screenSaver.rawValue }
    private var warmLevel: Int { NSWindow.Level.screenSaver.rawValue + 1 }
    private func frame() -> NSRect { NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080) }
    private func make(_ lvl: Int) -> NSWindow {
        let w = OverlayWindow(contentRect: frame(), styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.level = NSWindow.Level(rawValue: lvl)
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        return w
    }
    private var anyActive = false
    func apply(level L: Float, warm W: Float) {
        let aDim = CGFloat(max(0, 1.0 - L))
        if aDim < 0.01 { dimWin?.orderOut(nil) }
        else {
            if dimWin == nil { dimWin = make(dimLevel) }
            dimWin?.backgroundColor = NSColor.black.withAlphaComponent(aDim)
            dimWin?.setFrame(frame(), display: true)
            dimWin?.orderFrontRegardless()
        }
        // 暖色：压缩跨度、降低强度、色相更柔和（避免夜间过黄）
        let aWarm = CGFloat(W) * 0.35 * CGFloat(max(0.2, L))
        if aWarm < 0.01 { warmWin?.orderOut(nil) }
        else {
            if warmWin == nil { warmWin = make(warmLevel) }
            warmWin?.backgroundColor = NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.46, alpha: aWarm)
            warmWin?.setFrame(frame(), display: true)
            warmWin?.orderFrontRegardless()
        }
        let active = aDim >= 0.01 || aWarm >= 0.01
        if active != anyActive { anyActive = active; CursorAutoHide.shared.setOverlayActive(active) }
    }
    func reset() { dimWin?.orderOut(nil); warmWin?.orderOut(nil); anyActive = false; CursorAutoHide.shared.reset() }
}

// MARK: - 光标空闲隐藏（系统光标永远绘制在最上层，无法被覆盖，改为空闲时自动隐藏）
final class CursorAutoHide {
    static let shared = CursorAutoHide()
    private var active = false
    private var hidden = false
    private var timer: Timer?
    private var lastLoc: NSPoint = .zero
    private var lastMove = Date()
    func setOverlayActive(_ a: Bool) {
        active = a
        if a { lastLoc = NSEvent.mouseLocation; lastMove = Date(); start() }
        else { stop(); show() }
    }
    private func start() { stop(); timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.tick() } }
    private func tick() {
        guard active else { return }
        let loc = NSEvent.mouseLocation
        if loc != lastLoc { lastLoc = loc; lastMove = Date(); if hidden { show() } }
        else if !hidden && Date().timeIntervalSince(lastMove) > 1.2 { hide() }
    }
    private func hide() { guard active, !hidden else { return }; CGDisplayHideCursor(CGMainDisplayID()); hidden = true }
    private func show() { if hidden { CGDisplayShowCursor(CGMainDisplayID()); hidden = false } }
    private func stop() { timer?.invalidate(); timer = nil }
    func wake() { if active { lastMove = Date(); show() } }
    func reset() { active = false; stop(); show() }
}

// MARK: - 日志
func appendLog(_ path: String, _ s: String) {
    let line = "\(s) \(Date())\n"
    if let h = FileHandle(forWritingAtPath: path) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile()
    } else { try? line.write(toFile: path, atomically: true, encoding: .utf8) }
}
func hotLog(_ s: String) { appendLog("/tmp/asus_keys.log", s) }
func hidLog(_ s: String) { appendLog("/tmp/asus_hid.log", s) }

// MARK: - 通知
extension Notification.Name {
    static let asusBrightUp = Notification.Name("asusBrightUp")
    static let asusBrightDown = Notification.Name("asusBrightDown")
    static let asusFanUp = Notification.Name("asusFanUp")
    static let asusFanDown = Notification.Name("asusFanDown")
    static let asusShowMain = Notification.Name("asusShowMain")
    static let asusVolumeUp = Notification.Name("asusVolumeUp")
    static let asusVolumeDown = Notification.Name("asusVolumeDown")
    static let asusClipboard = Notification.Name("asusClipboard")
    static let asusModeCycle = Notification.Name("asusModeCycle")
}

// MARK: - 全局热键（Fn 键被 EC/ATKD 层消费，故用可达的 ⌃⌥ 组合）
func hotkeyCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type.rawValue == 14 {
        if let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 {
            let kc = Int(ns.data1) >> 16
            if kc == 3 { DispatchQueue.main.async { NotificationCenter.default.post(name: .asusBrightUp, object: nil) }; hotLog("SYSDEF up (kc3)") }
            else if kc == 2 { DispatchQueue.main.async { NotificationCenter.default.post(name: .asusBrightDown, object: nil) }; hotLog("SYSDEF down (kc2)") }
            else { hotLog("SYSDEF kc=\(kc)") }
        }
    } else if type == .keyDown {
        let f = event.flags
        let ctrl = f.contains(.maskControl)
        let opt = f.contains(.maskAlternate)
        let fn = f.contains(.maskSecondaryFn)
        let kc = Int(event.getIntegerValueField(.keyboardEventKeycode))
        // 诊断：记录功能键/组合键实际键码，便于确认 F4 / F5 的真实 keyCode
        if [118, 96, 122, 120, 123, 124, 125, 126].contains(kc) || (ctrl && opt) {
            hotLog("KEYDOWN kc=\(kc) ctrl=\(ctrl) opt=\(opt) fn=\(fn)")
        }
        // F4 = 降低亮度，F5 = 增加亮度；⌃⌥↑↓←→ 为组合键。
        // 全局快捷键实际由 CarbonHotkeys（RegisterEventHotKey）处理，无需辅助功能/输入监控权限。
        // 此处仅保留诊断日志（见上），不再重复触发动作，避免双触发。
    }
    return Unmanaged.passUnretained(event)
}

final class HotkeyTap {
    static let shared = HotkeyTap()
    private var tap: CFMachPort?
    func start() {
        let mask = (1 << 14) | (1 << CGEventType.keyDown.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: CGEventMask(mask), callback: hotkeyCallback, userInfo: nil) else {
            hotLog("HOTKEY_TAP_FAIL"); return
        }
        tap = t
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        hotLog("HOTKEY_TAP_OK")
    }
}

// MARK: - Carbon 全局热键（RegisterEventHotKey，无需辅助功能/输入监控权限）
// F4 = 降低亮度，F5 = 增加亮度；⌃⌥↑↓ 亮度，⌃⌥←→ 性能模式
final class CarbonHotkeys {
    static let shared = CarbonHotkeys()
    private var refs: [EventHotKeyRef?] = []
    private struct Action { let name: String; let note: Notification.Name }
    private var actions: [UInt32: Action] = [:]
    private var modeRef: EventHotKeyRef?

    func start() {
        var idx: UInt32 = 1
        func reg(_ code: UInt32, _ mods: UInt32, _ name: String, _ note: Notification.Name) {
            let gid = EventHotKeyID(signature: OSType(0x41535553), id: idx)
            var r: EventHotKeyRef?
            let st = RegisterEventHotKey(code, mods, gid, GetApplicationEventTarget(), 0, &r)
            hotLog("CARBON reg \(name) code=\(code) mods=\(mods) id=\(idx) status=\(st)")
            if st == noErr { refs.append(r); actions[idx] = Action(name: name, note: note) }
            idx += 1
        }
        reg(118, 0, "F4 bright-", .asusBrightDown)
        reg(96, 0, "F5 bright+", .asusBrightUp)
        reg(126, UInt32(controlKey | optionKey), "ctrl+opt+up bright+", .asusBrightUp)
        reg(125, UInt32(controlKey | optionKey), "ctrl+opt+down bright-", .asusBrightDown)
        reg(124, UInt32(controlKey | optionKey), "ctrl+opt+right mode+", .asusFanUp)
        reg(123, UInt32(controlKey | optionKey), "ctrl+opt+left mode-", .asusFanDown)
        reg(9, UInt32(controlKey | optionKey), "ctrl+opt+V clipboard", .asusClipboard)
        registerModeHotkey()

        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { (_, event, _) -> OSStatus in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            CarbonHotkeys.shared.fire(id: hk.id)
            return noErr
        }, 1, &spec, nil, nil)
        hotLog("CARBON_READY")
    }

    /// 注册/重注册「切换性能模式」快捷键（可在界面自定义，存 UserDefaults）
    func registerModeHotkey() {
        if let r = modeRef { UnregisterEventHotKey(r); modeRef = nil }
        let code = UInt32(HotkeyStore.keyCode)
        let mods = UInt32(HotkeyStore.mods)
        let gid = EventHotKeyID(signature: OSType(0x41535553), id: 100)
        var r: EventHotKeyRef?
        let st = RegisterEventHotKey(code, mods, gid, GetApplicationEventTarget(), 0, &r)
        hotLog("CARBON reg mode-cycle code=\(code) mods=\(mods) status=\(st)")
        if st == noErr { modeRef = r; actions[100] = Action(name: "mode cycle", note: .asusModeCycle) }
    }

    func fire(id: UInt32) {
        guard let a = actions[id] else { return }
        hotLog("CARBON FIRE \(a.name)")
        DispatchQueue.main.async { NotificationCenter.default.post(name: a.note, object: nil) }
    }
}

// MARK: - HID 消费者页监听（捕获 MHelper 虚拟键盘的亮度/媒体键作为 Fn 补充通道）
final class HIDConsumerTap {
    static let shared = HIDConsumerTap()
    private var mgr: IOHIDManager?
    func start() {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [
            kIOHIDDeviceUsagePageKey as String: 0x0C,
            kIOHIDDeviceUsageKey as String: 0x01
        ]
        IOHIDManagerSetDeviceMatching(m, match as CFDictionary)
        let ctx = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerRegisterInputValueCallback(m, { _, _, _, value in
            let el = IOHIDValueGetElement(value)
            let page = IOHIDElementGetUsagePage(el)
            let usage = IOHIDElementGetUsage(el)
            let v = IOHIDValueGetIntegerValue(value)
            hidLog("CONSUMER page=\(page) usage=\(usage) val=\(v)")
            guard v != 0 else { return }
            switch usage {
            case 0x6F: DispatchQueue.main.async { NotificationCenter.default.post(name: .asusBrightUp, object: nil) }
            case 0x70: DispatchQueue.main.async { NotificationCenter.default.post(name: .asusBrightDown, object: nil) }
            default: break
            }
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        hidLog("HID_CONSUMER_OPEN ret=\(r)")
        mgr = m
    }
}

// MARK: - ASUS WMI 用户客户端（kext: org.franciumos.mhelper.driver）
final class AsusWMI {
    static let shared = AsusWMI()
    private var conn: io_connect_t = 0
    private var opened = false
    func open() {
        guard !opened else { return }
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AsusWMIControl"))
        guard svc != 0 else { return }
        defer { IOObjectRelease(svc) }
        var c: io_connect_t = 0
        if IOServiceOpen(svc, mach_task_self_, 0, &c) == KERN_SUCCESS { conn = c; opened = true }
    }
    var isOpen: Bool { open(); return opened }

    // sGetInfo(sel0, 92B):
    //  off0 version, off4 features(0x2099), off8 kbdLevel, off12 thermalPolicy(0..2),
    //  off16 chargeLimit(20..100), off68 fnLock(0/1, 未设置为 -1)
    func info() -> (mode: Int, kbd: Int, chargeLimit: Int, fnLock: Int, features: UInt32)? {
        open(); guard opened else { return nil }
        var out = [UInt8](repeating: 0, count: 92); var sz = 92
        let kr = IOConnectCallStructMethod(conn, 0, nil, 0, &out, &sz)
        if kr != 0 { return nil }
        return out.withUnsafeBytes { p in
            let feats = p.load(fromByteOffset: 4, as: UInt32.self)
            let kbd = Int(p.load(fromByteOffset: 8, as: UInt32.self))
            let thermal = Int(p.load(fromByteOffset: 12, as: UInt32.self))
            let charge = Int(p.load(fromByteOffset: 16, as: UInt32.self))
            let fn = Int(Int32(bitPattern: p.load(fromByteOffset: 68, as: UInt32.self)))
            return (thermal, kbd, charge, fn, feats)
        }
    }
    @discardableResult private func set(_ sel: UInt32, _ v: Int) -> Bool {
        open(); guard opened else { return false }
        var val = [UInt64(UInt32(max(0, v)))]
        return IOConnectCallScalarMethod(conn, sel, &val, 1, nil, nil) == KERN_SUCCESS
    }
    func setThermal(_ v: Int) -> Bool { set(4, v) }        // 0..2
    func setKbd(_ v: Int) -> Bool { set(1, v) }             // 0..3
    func setCharge(_ v: Int) -> Bool { set(5, v) }          // 20..100
    func setFnLock(_ v: Int) -> Bool { set(10, v) }         // 0/1
    func setDGPU(_ v: Int) -> Bool { set(7, v) }            // 独显 Eco（本机型未开放）
    func setPanelOD(_ v: Int) -> Bool { set(6, v) }
    func setBootSound(_ v: Int) -> Bool { set(11, v) }
}

// MARK: - 驱动能力（features 位，由 kext 回报，用于优雅隐藏不支持的高级项）
struct AsusCaps {
    var features: UInt32 = 0
    var thermal = true
    var kbd = true
    var charge = true
    var fnLock = true
    var rgb = false
    var dgpu = false
    var fanCurve = false
    init(features f: UInt32) {
        features = f
        thermal = (f & 0x8) != 0
        kbd     = (f & 0x1) != 0
        charge  = (f & 0x80) != 0
        fnLock  = (f & 0x2000) != 0
        rgb     = (f & 0x2) != 0
        dgpu    = (f & 0x4) != 0
        fanCurve = (f & 0x100) != 0
    }
    var featuresHex: String { String(format: "0x%04X", features) }
}

// MARK: - 系统音量（本机音频为 SimpleHDA 虚拟设备，CoreAudio 标量不可用，走 AppleScript）
enum AudioVolume {
    @discardableResult
    static func script(_ src: String) -> String? {
        var err: NSDictionary?
        guard let s = NSAppleScript(source: src) else { return nil }
        let r = s.executeAndReturnError(&err)
        return err == nil ? r.stringValue : nil
    }
    static func get() -> (volume: Double, muted: Bool) {
        let v = script("output volume of (get volume settings)") ?? "50"
        let m = script("output muted of (get volume settings)") ?? "false"
        return (Double(Int(v) ?? 50) / 100.0, m == "true")
    }
    static func set(percent: Int) {
        let p = max(0, min(100, percent))
        DispatchQueue.main.async { _ = script("set volume output volume \(p)") }
    }
    static func setMuted(_ m: Bool) {
        DispatchQueue.main.async { _ = script("set volume output muted \(m)") }
    }
}

// MARK: - 静默开机自启（LaunchAgent，登录后台启动、无窗口无 Dock）
enum LoginItem {
    static let label = "com.local.asusconsole.autostart"
    static var dir: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true) }
    static var plistURL: URL { dir.appendingPathComponent(label + ".plist") }
    static var isEnabled: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    private static func run(_ bin: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
    }

    static func enable() {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["/usr/bin/open", "-a", "/Applications/ASUS控制台.app"],
            "RunAtLoad": true,
            "KeepAlive": false,
            "ProcessType": "Interactive"
        ]
        if let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) {
            try? data.write(to: plistURL)
        }
        bootout()
        if run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plistURL.path]) != 0 {
            _ = run("/bin/launchctl", ["load", "-w", plistURL.path])
        }
    }

    static func disable() {
        bootout()
        try? FileManager.default.removeItem(at: plistURL)
    }

    private static func bootout() {
        _ = run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
        _ = run("/bin/launchctl", ["unload", "-w", plistURL.path])
    }
}

// MARK: - 与 MHelper 偏好兼容（MHelper 已停用；写回防止其残留值作乱）
enum ModeMap {
    // ASUS WMI thermal policy: 0 = Balanced, 1 = Turbo(overboost), 2 = Silent
    static func fw(_ ui: Int) -> Int { [2, 0, 1][min(2, max(0, ui))] }
    static func ui(_ fw: Int) -> Int { [1, 2, 0][min(2, max(0, fw))] }
}

enum MHelperPrefs {
    static let d = UserDefaults(suiteName: "org.franciumos.mhelper.app")
    static func sync(mode: Int? = nil, kbd: Int? = nil, charge: Int? = nil, fn: Int? = nil) {
        guard let d = d else { return }
        if let m = mode { d.set(m, forKey: "policy") }
        if let k = kbd { d.set(k, forKey: "kbdLevel") }
        if let c = charge { d.set(c, forKey: "chargeLimit") }
        if let f = fn { d.set(f, forKey: "fnLock") }
        d.synchronize()
    }
}

// MARK: - MHelper 接管（本 App 为唯一控制源）
enum MHelperGuard {
    static let bundleID = "org.franciumos.mhelper.app"
    static let agentLabel = "org.franciumos.mhelper.app"
    static var agentPlist: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist") }
    static var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty }
    static func terminate() {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).forEach { $0.terminate() }
    }
    private static func run(_ bin: String, _ args: [String]) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: bin); p.arguments = args
        try? p.run(); p.waitUntilExit()
    }
    /// 退役 MHelper GUI 的登录自启（保留其内核驱动 kext 不动）：卸载 LaunchAgent 并把 plist 改名为 .disabled（可逆）
    static func retireAutostart() {
        run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(agentLabel)"])
        run("/bin/launchctl", ["unload", "-w", agentPlist.path])
        if FileManager.default.fileExists(atPath: agentPlist.path) {
            let disabled = agentPlist.deletingPathExtension().appendingPathExtension("plist.disabled")
            try? FileManager.default.removeItem(at: disabled)
            try? FileManager.default.moveItem(at: agentPlist, to: disabled)
        }
    }
}

func asusDbg(_ s: String) {
    guard ProcessInfo.processInfo.environment["ASUS_DEBUG"] != nil else { return }
    let url = URL(fileURLWithPath: "/tmp/asus_mode.log")
    let line = "\(Date().timeIntervalSince1970) [\(getpid())] \(s)\n"
    if let fh = try? FileHandle(forWritingTo: url) {
        fh.seekToEndOfFile(); fh.write(line.data(using: .utf8)!); try? fh.close()
    } else { try? line.write(to: url, atomically: true, encoding: .utf8) }
}

// MARK: - 监控 + 设置状态（持久化 + 策略守护）
final class Monitor: ObservableObject {
    static let shared = Monitor()
    let wmi = AsusWMI.shared
    private let ud = UserDefaults.standard

    @Published var cpu: Double = 0
    @Published var memUsedGB: Double = 0
    @Published var memTotalGB: Double = 0
    @Published var battery: Int = 0
    @Published var charging = false

    // 性能 / 键盘 / 充电 / Fn
    @Published var mode: Int = 1
    @Published var kbd: Int = 3
    @Published var charge: Int = 100
    @Published var fnLock: Bool = false

    // 亮度 / 护眼
    @Published var level: Double = 1.0
    @Published var warm: Double = 0.0

    // 音量
    @Published var volume: Double = 0.44
    @Published var muted: Bool = false

    // 开机自启
    @Published var autostart: Bool = false

    // 驱动能力 / 只读回显
    @Published var caps = AsusCaps(features: 0x2099)
    @Published var driverMode: Int = -1
    @Published var driverKbd: Int = -1
    @Published var mhelperRunning: Bool = false
    @Published var takeover: Bool = true { didSet { ud.set(takeover, forKey: "takeover") } }

    private var timer: Timer?
    private var last: (u: Double, s: Double, i: Double)? = nil
    private var volWork: DispatchWorkItem?

    init() {
        if let i = wmi.info() {
            caps = AsusCaps(features: i.features)
            driverMode = ModeMap.ui(i.mode); driverKbd = i.kbd
            mode = (ud.object(forKey: "mode") as? Int) ?? ModeMap.ui(i.mode)
            kbd = (ud.object(forKey: "kbd") as? Int) ?? max(0, min(3, i.kbd))
            if let c = ud.object(forKey: "charge") as? Int { charge = c }
            else { charge = (i.chargeLimit >= 20 && i.chargeLimit <= 100) ? i.chargeLimit : 100 }
            fnLock = (ud.object(forKey: "fnLock") as? Bool) ?? (i.fnLock == 1)
            if ud.object(forKey: "mode") == nil { ud.set(mode, forKey: "mode") }
            if ud.object(forKey: "kbd") == nil { ud.set(kbd, forKey: "kbd") }
            if ud.object(forKey: "charge") == nil { ud.set(charge, forKey: "charge") }
            if ud.object(forKey: "fnLock") == nil, i.fnLock == 0 || i.fnLock == 1 { ud.set(fnLock, forKey: "fnLock") }
        }
        asusDbg("INIT mode=\(mode) udMode=\(String(describing: ud.object(forKey: "mode"))) driverMode=\(driverMode) infoMode=\(wmi.info()?.mode ?? -9) features=\(String(format: "0x%llx", wmi.info()?.features ?? 0))")
        // 亮度（兼容早期偶发的字符串存储）
        level = readDouble("level", 1.0)
        warm = readDouble("warm", 0.0)
        takeover = (ud.object(forKey: "takeover") as? Bool) ?? true
        // 音量
        refreshVolume()
        // 开机自启：首次默认开启静默自启
        if ud.object(forKey: "autostartInitialized") == nil {
            LoginItem.enable()
            ud.set(true, forKey: "autostartInitialized")
        }
        autostart = LoginItem.isEnabled
        MHelperPrefs.sync(mode: ModeMap.fw(mode), kbd: kbd, charge: charge, fn: fnLock ? 1 : 0)
        sample()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.sample() }
    }

    private func readDouble(_ key: String, _ def: Double) -> Double {
        if let d = ud.object(forKey: key) as? Double { return d }
        if let s = ud.object(forKey: key) as? String, let d = Double(s) { return d }
        return def
    }

    // ---- 性能 / 键盘 / 充电 / Fn ----
    func setMode(_ v: Int) {
        let c = min(2, max(0, v))
        mode = c; ud.set(c, forKey: "mode")
        let ok = wmi.setThermal(ModeMap.fw(c)); asusDbg("SETMODE ui=\(v)->fw\(ModeMap.fw(c)) ok=\(ok)"); MHelperPrefs.sync(mode: ModeMap.fw(c)); driverMode = c
        ModeHUDController.shared.show(mode: c)
    }
    func cycleMode() { setMode((min(2, max(0, mode)) + 1) % 3) }
    func setKbd(_ v: Int) {
        let c = min(3, max(0, v))
        kbd = c; ud.set(c, forKey: "kbd")
        _ = wmi.setKbd(c); MHelperPrefs.sync(kbd: c)
    }
    func setCharge(_ v: Int) {
        charge = v; ud.set(v, forKey: "charge")
        _ = wmi.setCharge(v); MHelperPrefs.sync(charge: v)
    }
    func setFnLock(_ on: Bool) {
        fnLock = on; ud.set(on, forKey: "fnLock")
        _ = wmi.setFnLock(on ? 1 : 0); MHelperPrefs.sync(fn: on ? 1 : 0)
    }

    // ---- 亮度 ----
    func setBrightness(level L: Double, warm W: Double) {
        level = min(1.0, max(0.2, L)); warm = min(1.0, max(0.0, W))
        ud.set(level, forKey: "level"); ud.set(warm, forKey: "warm")
        OverlayDimmer.shared.apply(level: Float(level), warm: Float(warm))
    }
    func nudgeBrightness(_ d: Double) { setBrightness(level: level + d, warm: warm) }
    func applyPreset(_ idx: Int) {
        switch idx {
        case 0: setBrightness(level: 1.0, warm: 0.0)
        case 1: setBrightness(level: 0.88, warm: 0.05)
        default: setBrightness(level: 0.7, warm: 0.20)
        }
    }

    // ---- 音量 ----
    func refreshVolume() {
        let (v, m) = AudioVolume.get()
        volume = v; muted = m
    }
    func setVolume(_ v: Double) {
        let c = min(1.0, max(0.0, v))
        volume = c
        if muted && c > 0 { muted = false; AudioVolume.setMuted(false) }
        volWork?.cancel()
        let pct = Int((c * 100).rounded())
        let w = DispatchWorkItem { AudioVolume.set(percent: pct) }
        volWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: w)
    }
    func setMuted(_ m: Bool) {
        muted = m
        AudioVolume.setMuted(m)
    }

    // ---- 开机自启 ----
    func setAutostart(_ on: Bool) {
        autostart = on
        if on { LoginItem.enable() } else { LoginItem.disable() }
    }

    // ---- 高级（MHelper 合并项）----
    func setDGPUDisabled(_ disabled: Bool) { _ = wmi.setDGPU(disabled ? 1 : 0) }

    func applySavedOnLaunch() {
        if ud.object(forKey: "mode") != nil { let ok = wmi.setThermal(ModeMap.fw(mode)); asusDbg("APPLY ui=\(mode)->fw\(ModeMap.fw(mode)) ok=\(ok)"); driverMode = mode }
        if ud.object(forKey: "kbd") != nil { _ = wmi.setKbd(kbd) }
        if ud.object(forKey: "charge") != nil { _ = wmi.setCharge(charge) }
        if ud.object(forKey: "fnLock") != nil { _ = wmi.setFnLock(fnLock ? 1 : 0) }
        OverlayDimmer.shared.apply(level: Float(level), warm: Float(warm))
    }

    func enforceTakeover() {
        mhelperRunning = MHelperGuard.isRunning
        if takeover && mhelperRunning { MHelperGuard.terminate() }
    }

    func sample() {
        enforceTakeover()
        if let i = wmi.info() {
            driverMode = ModeMap.ui(i.mode); driverKbd = i.kbd
            caps = AsusCaps(features: i.features)
            let want = ModeMap.fw(mode); asusDbg("SAMPLE fw=\(i.mode) ui=\(ModeMap.ui(i.mode)) mode=\(mode)"); if i.mode != want { let ok = wmi.setThermal(want); asusDbg("SAMPLE RESET fw->\(want) ok=\(ok)"); MHelperPrefs.sync(mode: want); driverMode = mode }
        }
        var size = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        var cl = host_cpu_load_info_data_t()
        _ = withUnsafeMutablePointer(to: &cl) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &size) } }
        let u = Double(cl.cpu_ticks.0), s = Double(cl.cpu_ticks.1), i = Double(cl.cpu_ticks.2)
        if let l = last { let du = u - l.u, ds = s - l.s, di = i - l.i, t = du + ds + di; if t > 0 { cpu = (du + ds) / t * 100 } }
        last = (u, s, i)
        var vm = vm_statistics64()
        var cnt = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &vm) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(cnt)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &cnt) } }
        let page = Double(vm_kernel_page_size)
        let used = (Double(vm.active_count) + Double(vm.inactive_count) + Double(vm.wire_count) + Double(vm.compressor_page_count)) * page
        memUsedGB = used / 1_073_741_824
        memTotalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        if let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(snap)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                if let d = IOPSGetPowerSourceDescription(snap, ps)?.takeUnretainedValue() as? [String: Any] {
                    if let cap = d[kIOPSCurrentCapacityKey] as? Int { battery = cap }
                    charging = (d[kIOPSIsChargingKey] as? Bool) ?? false
                }
            }
        }
    }
}

// MARK: - 自定义模式图标（单色模板，贴合系统菜单栏；按用户指定形状绘制）
func modeGlyph(_ index: Int, size: CGFloat = 18, color: NSColor = .black, template: Bool = true) -> NSImage {
    let img = NSImage(size: NSSize(width: size, height: size))
    img.lockFocus()
    color.setStroke(); color.setFill()
    let w = size, h = size
    switch index {
    case 0: // 静音：三条横线
        let p = NSBezierPath(); p.lineWidth = 1.7; p.lineCapStyle = .round
        for f in [0.30, 0.50, 0.70] as [CGFloat] {
            p.move(to: NSPoint(x: 4, y: h * f)); p.line(to: NSPoint(x: w - 4, y: h * f))
        }
        p.stroke()
    case 1: // 均衡：一个圆圈，中间一个圆点
        let r = w * 0.34
        let ring = NSBezierPath(ovalIn: NSRect(x: w/2 - r, y: h/2 - r, width: r*2, height: r*2))
        ring.lineWidth = 1.7; ring.stroke()
        let d = w * 0.12
        NSBezierPath(ovalIn: NSRect(x: w/2 - d, y: h/2 - d, width: d*2, height: d*2)).fill()
    default: // 性能：镂空三角，中间一个小三角
        let outer = NSBezierPath()
        outer.move(to: NSPoint(x: w/2, y: h - 3.5))
        outer.line(to: NSPoint(x: w - 3, y: 4))
        outer.line(to: NSPoint(x: 3, y: 4))
        outer.close()
        outer.lineWidth = 1.7; outer.lineJoinStyle = .round; outer.stroke()
        let inner = NSBezierPath()
        inner.move(to: NSPoint(x: w/2, y: h * 0.55))
        inner.line(to: NSPoint(x: w * 0.63, y: h * 0.30))
        inner.line(to: NSPoint(x: w * 0.37, y: h * 0.30))
        inner.close(); inner.fill()
    }
    img.unlockFocus()
    img.isTemplate = template
    return img
}

// MARK: - 模式元数据
enum M {
    static let names = ["静音", "均衡", "性能"]
    static let short = ["静音", "均衡", "性能"]
    // 状态栏图标由 modeGlyph() 自定义绘制：三条横线 / 圆圈+圆点 / 镂空三角+小三角
    static let detail = ["低功耗 · 风扇最安静", "日常均衡 · 风扇自适应", "满血性能 · 风扇最激进"]
    static let kbdNames = ["关", "低", "中", "高"]
}

// MARK: - 性能模式快捷键（可自定义）
enum HotkeyStore {
    static let defKeyCode = 35   // P
    static let defMods = Int(controlKey | optionKey)
    static var keyCode: Int { (UserDefaults.standard.object(forKey: "modeHotkeyKeyCode") as? Int) ?? defKeyCode }
    static var mods: Int { (UserDefaults.standard.object(forKey: "modeHotkeyMods") as? Int) ?? defMods }
    static var display: String { UserDefaults.standard.string(forKey: "modeHotkeyDisplay") ?? "⌃⌥P" }
    static func save(keyCode: Int, mods: Int, display: String) {
        let d = UserDefaults.standard
        d.set(keyCode, forKey: "modeHotkeyKeyCode"); d.set(mods, forKey: "modeHotkeyMods"); d.set(display, forKey: "modeHotkeyDisplay")
    }
    static func carbonMods(from f: NSEvent.ModifierFlags) -> Int {
        var m = 0
        if f.contains(.control) { m |= Int(controlKey) }
        if f.contains(.option) { m |= Int(optionKey) }
        if f.contains(.shift) { m |= Int(shiftKey) }
        if f.contains(.command) { m |= Int(cmdKey) }
        return m
    }
}

// MARK: - 前端状态 HUD（切换性能模式时在屏幕最前显示）
struct ModeHUDView: View {
    let mode: Int
    var body: some View {
        VStack(spacing: 10) {
            Image(nsImage: modeGlyph(mode, size: 44, color: .white, template: false))
                .frame(width: 44, height: 44)
            Text(M.names[min(2, max(0, mode))] + "模式")
                .font(.system(size: 22, weight: .semibold)).foregroundStyle(.white)
            Text(M.detail[min(2, max(0, mode))])
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.78))
        }
        .padding(.horizontal, 30).padding(.vertical, 22)
        .frame(width: 260, height: 150)
        .background(RoundedRectangle(cornerRadius: 22).fill(Color(red: 0.11, green: 0.11, blue: 0.12)))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(Color.white.opacity(0.14), lineWidth: 1))
    }
}

final class ModeHUDController {
    static let shared = ModeHUDController()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    func show(mode: Int) { DispatchQueue.main.async { self.present(mode) } }
    private func present(_ mode: Int) {
        let host = NSHostingView(rootView: ModeHUDView(mode: mode))
        let size = NSSize(width: 260, height: 150)
        host.frame = NSRect(origin: .zero, size: size)
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .screenSaver
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            p.ignoresMouseEvents = true
            p.hidesOnDeactivate = false
            p.animationBehavior = .none
            panel = p
        }
        guard let p = panel else { return }
        p.contentView = host
        p.setContentSize(size)
        let mouse = NSEvent.mouseLocation
        let scr = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
        let f = scr.frame
        p.setFrameOrigin(NSPoint(x: f.midX - size.width/2, y: f.midY - size.height/2))
        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.15; p.animator().alphaValue = 1 }
        hideWork?.cancel()
        let w = DispatchWorkItem {
            NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = 0.3; p.animator().alphaValue = 0 }, completionHandler: { p.orderOut(nil) })
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: w)
    }
}

// MARK: - 快捷键录制控件
struct ShortcutRecorder: View {
    @State private var recording = false
    @State private var monitor: Any?
    @State private var display = HotkeyStore.display
    var body: some View {
        HStack(spacing: 10) {
            Text(recording ? "请按下快捷键…" : display)
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(recording ? Color.secondary : Color.primary)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(.quaternary))
            Button(recording ? "取消" : "录制") { recording ? stop() : start() }
                .buttonStyle(.bordered).controlSize(.small)
        }
        .onDisappear { stop() }
    }
    private func start() {
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { e in
            if e.keyCode == 53 { stop(); return nil }
            let f = e.modifierFlags.intersection([.control, .option, .command, .shift])
            guard f.contains(.control) || f.contains(.option) || f.contains(.command) else {
                NSSound.beep(); return nil
            }
            var s = ""
            if f.contains(.control) { s += "⌃" }
            if f.contains(.option) { s += "⌥" }
            if f.contains(.shift) { s += "⇧" }
            if f.contains(.command) { s += "⌘" }
            let chars = (e.charactersIgnoringModifiers ?? "").uppercased()
            s += chars.isEmpty ? "?" : chars
            HotkeyStore.save(keyCode: Int(e.keyCode), mods: HotkeyStore.carbonMods(from: f), display: s)
            display = s
            CarbonHotkeys.shared.registerModeHotkey()
            stop()
            return nil
        }
    }
    private func stop() {
        recording = false
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
    }
}

// MARK: - 复用的小组件
struct SoftPill: View {
    var text: String
    var system: String
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: system).font(.system(size: 10, weight: .semibold))
            Text(text).font(.system(size: 11, weight: .medium)).monospacedDigit()
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Capsule().fill(.quaternary))
        .foregroundStyle(.secondary)
    }
}

// MARK: - 滑条滚轮调节（鼠标悬停时用滚轮增减）
final class HoverBox: ObservableObject { var hovering = false }

struct ScrollAdjust: ViewModifier {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double
    @StateObject private var box = HoverBox()
    @State private var monitor: Any?
    func body(content: Content) -> some View {
        content
            .onHover { box.hovering = $0 }
            .onAppear {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
                    guard box.hovering else { return e }
                    let dy = e.scrollingDeltaY != 0 ? e.scrollingDeltaY : e.scrollingDeltaX
                    guard abs(dy) > 0.01 else { return e }
                    let nv = min(range.upperBound, max(range.lowerBound, value + (dy > 0 ? step : -step)))
                    if nv != value { DispatchQueue.main.async { value = nv } }
                    return nil
                }
            }
            .onDisappear { if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil }
    }
}
extension View {
    func scrollAdjust(_ value: Binding<Double>, range: ClosedRange<Double>, step: Double) -> some View {
        modifier(ScrollAdjust(value: value, range: range, step: step))
    }
}

// MARK: - 主界面（原生 System Settings 风格）
struct ContentView: View {
    @ObservedObject private var mon = Monitor.shared
    @State private var toast = ""
    @State private var toastWork: DispatchWorkItem?

    private var modeBinding: Binding<Int> { Binding(get: { mon.mode }, set: { mon.setMode($0) }) }
    private var kbdBinding: Binding<Int> { Binding(get: { mon.kbd }, set: { mon.setKbd($0) }) }
    private var chargeBinding: Binding<Int> { Binding(get: { mon.charge }, set: { mon.setCharge($0) }) }
    private var fnBinding: Binding<Bool> { Binding(get: { mon.fnLock }, set: { mon.setFnLock($0); flash($0 ? "Fn Lock 已开" : "Fn Lock 已关") }) }
    private var volBinding: Binding<Double> { Binding(get: { mon.volume }, set: { mon.setVolume($0) }) }
    private var muteBinding: Binding<Bool> { Binding(get: { mon.muted }, set: { mon.setMuted($0) }) }
    private var autoBinding: Binding<Bool> { Binding(get: { mon.autostart }, set: { mon.setAutostart($0); flash($0 ? "已开启静默开机自启" : "已关闭开机自启") }) }
    private var brightBinding: Binding<Double> { Binding(get: { mon.level }, set: { mon.setBrightness(level: $0, warm: mon.warm) }) }

    var body: some View {
        Form {
            hero
            performanceSection
            shortcutSection
            displaySection
            soundSection
            keyboardSection
            ClipboardSettingsSection()
            batterySection
            systemSection
            startupSection
            advancedSection
            aboutSection
        }
        .formStyle(.grouped)
        .frame(minWidth: 430, minHeight: 560)
        .onAppear { mon.refreshVolume(); OverlayDimmer.shared.apply(level: Float(mon.level), warm: Float(mon.warm)) }
        .onReceive(NotificationCenter.default.publisher(for: .asusBrightUp)) { _ in flash("亮度 \(Int(mon.level*100))%") }
        .onReceive(NotificationCenter.default.publisher(for: .asusBrightDown)) { _ in flash("亮度 \(Int(mon.level*100))%") }
        .onReceive(NotificationCenter.default.publisher(for: .asusFanUp)) { _ in flash("模式 \(M.names[min(2,mon.mode)])") }
        .onReceive(NotificationCenter.default.publisher(for: .asusFanDown)) { _ in flash("模式 \(M.names[min(2,mon.mode)])") }
        .overlay(alignment: .top) { toastView }
    }

    private var hero: some View {
        Section {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                    .resizable().interpolation(.high).frame(width: 46, height: 46)
                VStack(alignment: .leading, spacing: 3) {
                    Text("ASUS 控制台").font(.title2.weight(.semibold))
                    Text("Zenbook UX3402VA · i9‑13900H").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 5) {
                    SoftPill(text: "CPU \(Int(mon.cpu))%", system: "cpu")
                    SoftPill(text: mon.charging ? "充电 \(mon.battery)%" : "电池 \(mon.battery)%",
                             system: mon.charging ? "bolt.fill" : "battery.75")
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var performanceSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Picker("性能模式", selection: modeBinding) {
                    ForEach(0..<3, id: \.self) { i in
                        Label { Text(M.names[i]) } icon: {
                            Image(nsImage: modeGlyph(i, size: 14)).renderingMode(.template)
                        }.tag(i)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text(M.detail[min(2, max(0, mon.mode))])
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        } header: {
            Text("性能与风扇")
        } footer: {
            Text("风扇曲线随模式切换（WMI sSetThermal）。切换性能模式的快捷键可在下方自定义；⌃⌥← / → 可直接上一档 / 下一档；每次切换屏幕正中会显示当前状态。")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var shortcutSection: some View {
        Section {
            LabeledContent("切换性能模式") { ShortcutRecorder() }
            Text("默认 ⌃⌥P：每按一次在 静音 → 均衡 → 性能 之间循环。点「录制」后按下你想要的组合键（需含 ⌃ / ⌥ / ⌘），Esc 取消。⌃⌥← / → 仍可直接切上一档 / 下一档。")
                .font(.caption2).foregroundStyle(.secondary)
        } header: {
            Text("快捷键")
        }
    }

    private var displaySection: some View {
        Section {
            LabeledContent("亮度") {
                HStack(spacing: 8) {
                    Image(systemName: "sun.min").foregroundStyle(.secondary)
                    Slider(value: brightBinding, in: 0.2...1.0).frame(width: 210)
                        .scrollAdjust(brightBinding, range: 0.2...1.0, step: 0.03)
                    Image(systemName: "sun.max").foregroundStyle(.secondary)
                }
            }
            LabeledContent("护眼预设") {
                HStack(spacing: 8) {
                    presetButton("白天", 0)
                    presetButton("柔和", 1)
                    presetButton("夜间", 2)
                }
            }
        } header: {
            Text("显示")
        } footer: {
            Text("软件覆盖层调光，物理可见、免重启，关闭窗口即恢复。F4 / F5（或 ⌃⌥↑ / ↓）调亮度。")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func presetButton(_ title: String, _ idx: Int) -> some View {
        let active: Bool = {
            switch idx {
            case 0: return abs(mon.level-1.0)<0.02 && abs(mon.warm-0.0)<0.02
            case 1: return abs(mon.level-0.88)<0.02 && abs(mon.warm-0.05)<0.02
            default: return abs(mon.level-0.7)<0.02 && abs(mon.warm-0.20)<0.02
            }
        }()
        return Button(title) { mon.applyPreset(idx); flash("护眼：\(title)") }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(active ? Color.accentColor : nil)
    }

    private var soundSection: some View {
        Section("声音") {
            LabeledContent("音量") {
                HStack(spacing: 8) {
                    Image(systemName: mon.muted ? "speaker.slash.fill" : "speaker.wave.1").foregroundStyle(.secondary)
                    Slider(value: volBinding, in: 0...1).frame(width: 210)
                        .scrollAdjust(volBinding, range: 0...1, step: 0.04)
                    Image(systemName: "speaker.wave.3").foregroundStyle(.secondary)
                }
            }
            Toggle("静音", isOn: muteBinding)
            LabeledContent("当前音量") {
                Text("\(Int((mon.volume*100).rounded()))%").monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }

    private var keyboardSection: some View {
        Section {
            Picker("键盘背光", selection: kbdBinding) {
                ForEach(0..<4, id: \.self) { i in Text(M.kbdNames[i]).tag(i) }
            }
            .pickerStyle(.segmented)
            Toggle("Fn Lock（功能键锁定）", isOn: fnBinding)
            Text(mon.fnLock ? "已开启：F1–F12 直接生效，媒体功能需配合 Fn。"
                            : "已关闭：F 键输出媒体功能（音量 / 亮度等）。")
                .font(.caption2).foregroundStyle(.secondary)
        } header: {
            Text("键盘")
        }
    }

    private var batterySection: some View {
        Section {
            Picker("充电上限", selection: chargeBinding) {
                Text("100%").tag(100); Text("80%").tag(80); Text("60%").tag(60)
            }
            .pickerStyle(.segmented)
            Text("100% 满充 / 80% 日常 / 60% 长寿。当前电量 \(mon.battery)%\(mon.charging ? "（充电中）" : "")。")
                .font(.caption2).foregroundStyle(.secondary)
        } header: {
            Text("电池与充电")
        }
    }

    private var systemSection: some View {
        Section("系统状态") {
            statRow("CPU", value: mon.cpu/100, text: "\(Int(mon.cpu))%")
            statRow("内存", value: mon.memTotalGB > 0 ? mon.memUsedGB/mon.memTotalGB : 0,
                    text: String(format: "%.1f / %.0f GB", mon.memUsedGB, mon.memTotalGB))
            statRow("电池", value: Double(mon.battery)/100,
                    text: mon.charging ? "充电中 \(mon.battery)%" : "\(mon.battery)%")
        }
    }

    private func statRow(_ label: String, value: Double, text: String) -> some View {
        HStack(spacing: 10) {
            Text(label).frame(width: 44, alignment: .leading).foregroundStyle(.secondary)
            ProgressView(value: max(0, min(1, value))).progressViewStyle(.linear)
            Text(text).font(.callout).monospacedDigit().frame(width: 108, alignment: .trailing)
        }
        .padding(.vertical, 2)
    }

    private var startupSection: some View {
        Section {
            Toggle(isOn: autoBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("开机自启（静默）")
                    Text("登录时在后台启动：不显示窗口、不占 Dock，仅驻留状态栏。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("启动")
        }
    }

    private var advancedSection: some View {
        Section {
            advancedRow("独显 Eco（关闭独显）", available: mon.caps.dgpu) {
                Toggle("独显 Eco", isOn: Binding(get: { false }, set: { mon.setDGPUDisabled($0) })).labelsHidden()
            }
            advancedStatusRow("键盘 RGB 灯效", available: mon.caps.rgb)
            advancedStatusRow("风扇曲线编辑", available: mon.caps.fanCurve)
            Text("以上能力由 WMI 驱动回报的 features（\(mon.caps.featuresHex)）决定。本机型驱动未开放 RGB / 风扇曲线 / 独显 Eco，故仅显示状态。原 MHelper 的受支持功能已全部并入本 App，MHelper GUI 可停用。")
                .font(.caption2).foregroundStyle(.secondary)
        } header: {
            Text("高级（合并自 MHelper）")
        }
    }

    @ViewBuilder
    private func advancedRow<C: View>(_ title: String, available: Bool, @ViewBuilder control: () -> C) -> some View {
        LabeledContent(title) {
            if available { control() } else { Text("本机型不支持").font(.caption).foregroundStyle(.tertiary) }
        }
    }
    private func advancedStatusRow(_ title: String, available: Bool) -> some View {
        LabeledContent(title) {
            Text(available ? "可用" : "本机型不支持").font(.caption).foregroundStyle(available ? .secondary : .tertiary)
        }
    }

    private var aboutSection: some View {
        Section {
            Text("图形加速：Intel Iris Xe（8086:0xA7A0）已由 NootedGreen 驱动栈加速 — VRAM 1536MB / Metal 2 / HiDPI / H.264·HEVC 硬解。风扇转速与温度本机型 WMI 不提供。")
                .font(.caption2).foregroundStyle(.secondary)
            LabeledContent("控制来源") {
                Text(mon.mhelperRunning ? "MHelper 运行中（将自动停用）" : "ASUS 控制台（唯一）")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var toastView: some View {
        VStack {
            if !toast.isEmpty {
                Text(toast)
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(Capsule().fill(.regularMaterial))
                    .overlay(Capsule().stroke(.quaternary, lineWidth: 1))
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer()
        }
        .animation(.snappy(duration: 0.25), value: toast)
        .allowsHitTesting(false)
    }

    private func flash(_ s: String) {
        toastWork?.cancel()
        toast = s
        let w = DispatchWorkItem { if toast == s { toast = "" } }
        toastWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3, execute: w)
    }
}

// MARK: - 状态栏下拉面板（原生 Control Center 风格）
struct StatusBarPanel: View {
    @ObservedObject var mon: Monitor

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(nsImage: modeGlyph(min(2, max(0, mon.mode)), size: 16)).renderingMode(.template).foregroundStyle(.tint)
                Text("ASUS 控制台").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("CPU \(Int(mon.cpu))%").font(.system(size: 10)).foregroundStyle(.secondary)
            }

            group("性能模式") {
                Picker("", selection: Binding(get: { mon.mode }, set: { mon.setMode($0) })) {
                    ForEach(0..<3, id: \.self) { i in Text(M.names[i]).tag(i) }
                }.pickerStyle(.segmented).labelsHidden()
            }
            group("亮度") {
                HStack(spacing: 8) {
                    Image(systemName: "sun.min").foregroundStyle(.secondary).font(.system(size: 11))
                    Slider(value: Binding(get: { mon.level }, set: { mon.setBrightness(level: $0, warm: mon.warm) }), in: 0.2...1.0)
                        .scrollAdjust(Binding(get: { mon.level }, set: { mon.setBrightness(level: $0, warm: mon.warm) }), range: 0.2...1.0, step: 0.03)
                    Text("\(Int(mon.level * 100))%").font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary).frame(width: 30, alignment: .trailing)
                }
                HStack(spacing: 6) {
                    panelButton("白天") { mon.applyPreset(0) }
                    panelButton("柔和") { mon.applyPreset(1) }
                    panelButton("夜间") { mon.applyPreset(2) }
                }
            }
            group("音量") {
                HStack(spacing: 8) {
                    Image(systemName: mon.muted ? "speaker.slash.fill" : "speaker.wave.1").foregroundStyle(.secondary).font(.system(size: 11))
                    Slider(value: Binding(get: { mon.volume }, set: { mon.setVolume($0) }), in: 0...1)
                        .scrollAdjust(Binding(get: { mon.volume }, set: { mon.setVolume($0) }), range: 0...1, step: 0.04)
                    Text("\(Int((mon.volume*100).rounded()))%").font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary).frame(width: 30, alignment: .trailing)
                }
            }
            group("键盘背光") {
                Picker("", selection: Binding(get: { mon.kbd }, set: { mon.setKbd($0) })) {
                    ForEach(0..<4, id: \.self) { i in Text(M.kbdNames[i]).tag(i) }
                }.pickerStyle(.segmented).labelsHidden()
            }
            group("充电上限") {
                Picker("", selection: Binding(get: { mon.charge }, set: { mon.setCharge($0) })) {
                    Text("100%").tag(100); Text("80%").tag(80); Text("60%").tag(60)
                }.pickerStyle(.segmented).labelsHidden()
            }
            group("剪贴板") {
                Button { ClipPanelController.shared.toggle() } label: {
                    Label("剪贴板历史 ⌃⌥V", systemImage: "doc.on.clipboard").font(.system(size: 11)).frame(maxWidth: .infinity)
                }.buttonStyle(.bordered).controlSize(.small)
            }
            Divider()
            HStack {
                Button {
                    MainWindowController.shared.show()
                } label: { Text("打开控制台").font(.system(size: 11, weight: .semibold)) }
                    .buttonStyle(.borderless)
                Spacer()
                Button(role: .destructive) { NSApp.terminate(nil) } label: {
                    Text("退出").font(.system(size: 11))
                }.buttonStyle(.borderless)
            }
        }
        .padding(14)
        .frame(width: 300)
    }

    private func group<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            content()
        }
    }
    private func panelButton(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).font(.system(size: 11, weight: .medium)).frame(maxWidth: .infinity) }
            .buttonStyle(.bordered).controlSize(.small)
    }
}

// MARK: - 菜单栏图标：每种性能模式一个独立图标 + 名称
struct MenuBarLabel: View {
    @ObservedObject var mon: Monitor
    var body: some View {
        Image(nsImage: modeGlyph(min(2, max(0, mon.mode))))
            .renderingMode(.template)
        .onReceive(NotificationCenter.default.publisher(for: .asusShowMain)) { _ in
            MainWindowController.shared.show()
        }
    }
}

// MARK: - 主窗口控制器（不依赖 SwiftUI WindowGroup，菜单栏 App 也能可靠弹出）
final class MainWindowController {
    static let shared = MainWindowController()
    private var window: NSWindow?
    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 760),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "ASUS 控制台"
            w.isReleasedWhenClosed = false
            w.minSize = NSSize(width: 520, height: 600)
            w.contentView = NSHostingView(rootView: ContentView())
            window = w
        }
        guard let w = window else { return }
        if !w.isVisible {
            let vis = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
            let h = min(760, vis.height - 40)
            let ww: CGFloat = 560
            w.setFrame(NSRect(x: vis.midX - ww/2, y: vis.midY - h/2, width: ww, height: h), display: false)
        }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        // 关闭菜单栏下拉面板等临时窗口，避免挡住刚打开的控制台
        for other in NSApp.windows where other !== w && other.isVisible && !(other is OverlayWindow) {
            other.orderOut(nil)
        }
    }
}

// MARK: - AppDelegate
class AppDelegate: NSObject, NSApplicationDelegate {
    private var fittedOnce = false
    func applicationDidFinishLaunching(_ n: Notification) {
        // 原生观感：跟随系统外观，不强制深色
        NSApp.setActivationPolicy(.accessory)
        // 清理任何残留的光标隐藏状态；异常退出时也恢复光标
        CGDisplayShowCursor(CGMainDisplayID())
        signal(SIGTERM) { _ in CGDisplayShowCursor(CGMainDisplayID()); _exit(0) }
        signal(SIGINT) { _ in CGDisplayShowCursor(CGMainDisplayID()); _exit(0) }
        // 单控制源：停用 MHelper GUI 的登录自启并退出它（内核驱动 kext 保留）
        MHelperGuard.retireAutostart()
        MHelperGuard.terminate()
        Monitor.shared.applySavedOnLaunch()
        Monitor.shared.enforceTakeover()
        HotkeyTap.shared.start()
        CarbonHotkeys.shared.start()
        HIDConsumerTap.shared.start()
        // 全局快捷键动作：常驻处理，不依赖窗口是否打开（之前挂在窗口视图上，窗口关闭即失效）
        let nc = NotificationCenter.default
        nc.addObserver(forName: .asusBrightUp, object: nil, queue: .main) { _ in Monitor.shared.nudgeBrightness(+0.06) }
        nc.addObserver(forName: .asusBrightDown, object: nil, queue: .main) { _ in Monitor.shared.nudgeBrightness(-0.06) }
        nc.addObserver(forName: .asusFanUp, object: nil, queue: .main) { _ in Monitor.shared.setMode(min(2, Monitor.shared.mode + 1)) }
        nc.addObserver(forName: .asusFanDown, object: nil, queue: .main) { _ in Monitor.shared.setMode(max(0, Monitor.shared.mode - 1)) }
        nc.addObserver(forName: .asusModeCycle, object: nil, queue: .main) { _ in Monitor.shared.cycleMode() }
        // 剪贴板历史：轮询捕获 + 快速面板热键
        ClipStore.shared.start()
        nc.addObserver(forName: .asusClipboard, object: nil, queue: .main) { _ in ClipPanelController.shared.toggle() }
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidBecomeMain(_:)),
                                               name: NSWindow.didBecomeMainNotification, object: nil)
    }
    @objc private func windowDidBecomeMain(_ n: Notification) {
        guard !fittedOnce, let w = n.object as? NSWindow, !(w is OverlayWindow) else { return }
        fittedOnce = true
        fit(w)
    }
    private func fit(_ win: NSWindow) {
        guard let scr = NSScreen.main else { return }
        let vis = scr.visibleFrame
        let h = min(760, vis.height - 40)
        let w: CGFloat = 560
        win.setFrame(NSRect(x: vis.midX - w/2, y: vis.midY - h/2, width: w, height: h), display: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NotificationCenter.default.post(name: .asusShowMain, object: nil)
        return true
    }
    func applicationWillTerminate(_ n: Notification) { OverlayDimmer.shared.reset(); ClipStore.shared.flush() }
}

@main
struct AsusConsoleApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        MenuBarExtra {
            StatusBarPanel(mon: Monitor.shared)
        } label: {
            MenuBarLabel(mon: Monitor.shared)
        }
        .menuBarExtraStyle(.window)
    }
}

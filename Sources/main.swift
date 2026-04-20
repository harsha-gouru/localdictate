// LocalDictate — menu bar app. Hold Right Option, speak, release.
// 100% on-device speech-to-text via Apple's Speech framework (SFSpeechRecognizer
// with requiresOnDeviceRecognition=true). No network, no API keys, no cloud.
//
// Stack:
//   - Hotkey:     CGEventTap on kCGEventFlagsChanged for right_option (keycode 61)
//   - Recording:  AVAudioEngine.inputNode.installTap → AVAudioFile (PCM16 WAV)
//   - STT:        SFSpeechURLRecognitionRequest, on-device path
//   - Paste:      save pasteboard → set string → synthetic ⌘V → restore

import Cocoa
import AVFoundation
import Carbon.HIToolbox
import SQLite3
import UserNotifications
import os
import IOKit.hid
import Speech

// MARK: - SQLite event log (stored under ~/Library/Logs/LocalDictate/events.db)

final class EventLog {
    static let shared = EventLog()
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "localdictate.log")
    private let osLog = OSLog(subsystem: "app.localdictate", category: "events")
    let dbURL: URL

    init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/LocalDictate")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dbURL = dir.appendingPathComponent("events.db")
        if sqlite3_open(dbURL.path, &db) == SQLITE_OK {
            let sql = """
            CREATE TABLE IF NOT EXISTS events(
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                ts REAL NOT NULL, level TEXT NOT NULL,
                event TEXT NOT NULL, detail TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_ts ON events(ts);
            CREATE TABLE IF NOT EXISTS recordings(
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                ts REAL NOT NULL,
                app_name TEXT NOT NULL, bundle_id TEXT NOT NULL,
                formatting_mode TEXT NOT NULL,
                raw_text TEXT NOT NULL, final_text TEXT NOT NULL,
                stt_ms INTEGER NOT NULL, audio_seconds REAL NOT NULL,
                audio_rms REAL NOT NULL, audio_peak REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_recordings_ts ON recordings(ts);
            """
            sqlite3_exec(db, sql, nil, nil, nil)
        }
    }

    func log(_ level: String, _ event: String, _ detail: String = "") {
        let ts = Date().timeIntervalSince1970
        os_log("%{public}@ %{public}@ %{public}@", log: osLog, type: .default, level, event, detail)
        NSLog("[LocalDictate] \(level) \(event) \(detail)")
        queue.async { [weak self] in
            guard let self = self, let db = self.db else { return }
            var stmt: OpaquePointer?
            let sql = "INSERT INTO events(ts, level, event, detail) VALUES(?, ?, ?, ?)"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_double(stmt, 1, ts)
                sqlite3_bind_text(stmt, 2, (level as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 3, (event as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 4, (detail as NSString).utf8String, -1, nil)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    func saveRecording(appName: String, bundleID: String, formattingMode: String,
                       rawText: String, finalText: String, sttMS: Int, audioStats: AudioStats) {
        let ts = Date().timeIntervalSince1970
        queue.async { [weak self] in
            guard let self = self, let db = self.db else { return }
            var stmt: OpaquePointer?
            let sql = """
            INSERT INTO recordings(ts, app_name, bundle_id, formatting_mode,
                raw_text, final_text, stt_ms, audio_seconds, audio_rms, audio_peak)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_double(stmt, 1, ts)
                sqlite3_bind_text(stmt, 2, (appName as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 3, (bundleID as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 4, (formattingMode as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 5, (rawText as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 6, (finalText as NSString).utf8String, -1, nil)
                sqlite3_bind_int(stmt, 7, Int32(sttMS))
                sqlite3_bind_double(stmt, 8, audioStats.seconds)
                sqlite3_bind_double(stmt, 9, audioStats.rms)
                sqlite3_bind_double(stmt, 10, audioStats.peak)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    func recentRecordings(_ n: Int = 25) -> String {
        var out = ""
        queue.sync {
            guard let db = self.db else { return }
            var stmt: OpaquePointer?
            let sql = """
            SELECT ts, app_name, formatting_mode, stt_ms, audio_seconds, raw_text, final_text
            FROM recordings ORDER BY id DESC LIMIT ?
            """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int(stmt, 1, Int32(n))
                let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
                var rows: [String] = []
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let ts = sqlite3_column_double(stmt, 0)
                    let app = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                    let mode = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                    let sttMS = sqlite3_column_int(stmt, 3)
                    let seconds = sqlite3_column_double(stmt, 4)
                    let raw = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
                    let final = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? ""
                    let time = f.string(from: Date(timeIntervalSince1970: ts))
                    rows.append("\(time)  \(app)  [\(mode)]  stt=\(sttMS)ms  audio=\(String(format: "%.2fs", seconds))\nraw:   \(raw)\nfinal: \(final)")
                }
                sqlite3_finalize(stmt)
                out = rows.reversed().joined(separator: "\n\n")
            }
        }
        return out
    }
}

func LOG(_ level: String, _ event: String, _ detail: String = "") { EventLog.shared.log(level, event, detail) }

struct AudioStats { let seconds: Double; let rms: Double; let peak: Double }
struct PasteTarget { let appName: String; let bundleID: String; let formattingMode: String }

final class AppSettings {
    static let shared = AppSettings()
    private let defaults = UserDefaults.standard
    private enum K {
        static let enableFormatting = "settings.enableFormatting"
        static let formattingMode = "settings.formattingMode"
        static let showHUD = "settings.showHUD"
        static let playSounds = "settings.playSounds"
        static let locale = "settings.locale"
    }
    var enableFormatting: Bool {
        get { defaults.object(forKey: K.enableFormatting) == nil ? true : defaults.bool(forKey: K.enableFormatting) }
        set { defaults.set(newValue, forKey: K.enableFormatting) }
    }
    var formattingMode: String {
        get { defaults.string(forKey: K.formattingMode) ?? "auto" }
        set { defaults.set(newValue, forKey: K.formattingMode) }
    }
    var showHUD: Bool {
        get { defaults.object(forKey: K.showHUD) == nil ? true : defaults.bool(forKey: K.showHUD) }
        set { defaults.set(newValue, forKey: K.showHUD) }
    }
    var playSounds: Bool {
        get { defaults.object(forKey: K.playSounds) == nil ? true : defaults.bool(forKey: K.playSounds) }
        set { defaults.set(newValue, forKey: K.playSounds) }
    }
    var locale: String {
        get { defaults.string(forKey: K.locale) ?? "en-US" }
        set { defaults.set(newValue, forKey: K.locale) }
    }
}

// Right Option = 61. See <HIToolbox/Events.h> for other keycodes.
let HOTKEY_KEYCODE: CGKeyCode = 61

// MARK: - Floating HUD

final class HUD {
    private var panel: NSPanel?
    private var dot: NSView?
    private var label: NSTextField?
    private var pulseTimer: Timer?

    func show(_ text: String, color: NSColor) {
        DispatchQueue.main.async {
            if self.panel == nil { self.build() }
            self.label?.stringValue = text
            self.dot?.layer?.backgroundColor = color.cgColor
            self.position()
            self.panel?.orderFrontRegardless()
            self.startPulse()
        }
    }

    func hide() {
        DispatchQueue.main.async {
            self.stopPulse()
            self.panel?.orderOut(nil)
        }
    }

    private func build() {
        let w: CGFloat = 180, h: CGFloat = 44
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isFloatingPanel = true; p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.backgroundColor = .clear; p.isOpaque = false; p.hasShadow = true; p.ignoresMouseEvents = true

        let content = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor(white: 0, alpha: 0.82).cgColor
        content.layer?.cornerRadius = h / 2

        let d = NSView(frame: NSRect(x: 16, y: h/2 - 5, width: 10, height: 10))
        d.wantsLayer = true
        d.layer?.backgroundColor = NSColor.systemRed.cgColor
        d.layer?.cornerRadius = 5
        content.addSubview(d)

        let lbl = NSTextField(labelWithString: "Listening…")
        lbl.frame = NSRect(x: 34, y: 12, width: w - 44, height: 20)
        lbl.textColor = .white
        lbl.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        lbl.backgroundColor = .clear; lbl.isBezeled = false; lbl.isEditable = false
        content.addSubview(lbl)

        p.contentView = content
        self.panel = p; self.dot = d; self.label = lbl
    }

    private func position() {
        guard let p = panel, let screen = NSScreen.main else { return }
        let f = screen.visibleFrame
        p.setFrameOrigin(NSPoint(x: f.midX - p.frame.width / 2, y: f.minY + 80))
    }

    private func startPulse() {
        stopPulse()
        pulseTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            guard let d = self?.dot, let layer = d.layer else { return }
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = 1.0; anim.toValue = 0.25
            anim.duration = 0.3; anim.autoreverses = true
            layer.add(anim, forKey: "pulse")
        }
    }

    private func stopPulse() {
        pulseTimer?.invalidate(); pulseTimer = nil
        dot?.layer?.removeAnimation(forKey: "pulse")
        dot?.layer?.opacity = 1.0
    }
}

final class Dictator: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var eventTap: CFMachPort?
    var eventTapSource: CFRunLoopSource?
    var tapWatchdog: Timer?
    var engine: AVAudioEngine?
    var file: AVAudioFile?
    var recordingURL: URL?
    var recording = false
    let hud = HUD()
    var pendingTarget: PasteTarget?
    var pendingAudioStats: AudioStats?
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?

    func applicationDidFinishLaunching(_ n: Notification) {
        LOG("INFO", "app_launch", "pid=\(getpid())")
        NSApp.setActivationPolicy(.accessory)
        buildMenu()
        refreshEventTap(reason: "launch", prompt: true)
        ensureSpeechAuthorization { granted in
            LOG("INFO", "speech_auth_startup", granted ? "granted" : "not_granted")
        }
    }

    // MARK: - Permissions

    func checkAccessibility(prompt: Bool = true) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: prompt] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(opts)
        LOG(trusted ? "INFO" : "WARN", "accessibility", trusted ? "trusted" : "not_trusted")
        return trusted
    }

    func checkInputMonitoring(prompt: Bool = true) -> Bool {
        let access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        let name = access == kIOHIDAccessTypeGranted ? "granted" : (access == kIOHIDAccessTypeDenied ? "denied" : "unknown")
        LOG(access == kIOHIDAccessTypeGranted ? "INFO" : "ERROR", "input_monitoring", name)
        if access != kIOHIDAccessTypeGranted && prompt { _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }
        return access == kIOHIDAccessTypeGranted
    }

    func refreshEventTap(reason: String, prompt: Bool) {
        let ax = checkAccessibility(prompt: prompt)
        let im = checkInputMonitoring(prompt: prompt)
        guard ax && im else {
            teardownEventTap()
            LOG("WARN", "event_tap_inactive", "reason=\(reason) ax=\(ax) input_monitoring=\(im)")
            return
        }
        installEventTap()
    }

    // MARK: - Menu

    func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setIcon("mic")
        let m = NSMenu()
        m.addItem(withTitle: "Hold Right Option to dictate", action: nil, keyEquivalent: "")
        m.addItem(.separator())
        m.addItem(withTitle: "Show Recent Dictations…", action: #selector(showDictations), keyEquivalent: "d")
        m.addItem(withTitle: "Reveal Log DB in Finder", action: #selector(revealDB), keyEquivalent: "")
        m.addItem(.separator())
        m.addItem(withTitle: "Re-check Accessibility", action: #selector(recheckAX), keyEquivalent: "")
        m.addItem(withTitle: "Re-check Input Monitoring", action: #selector(recheckIM), keyEquivalent: "")
        m.addItem(withTitle: "Open Input Monitoring Settings", action: #selector(openInputMonitoringPane), keyEquivalent: "")
        m.addItem(withTitle: "Open Microphone Settings", action: #selector(openMicrophonePane), keyEquivalent: "")
        m.addItem(withTitle: "Open Speech Recognition Settings", action: #selector(openSpeechPane), keyEquivalent: "")
        m.addItem(.separator())
        m.addItem(withTitle: "About LocalDictate", action: #selector(showAbout), keyEquivalent: "")
        m.addItem(withTitle: "Quit", action: #selector(NSApp.terminate(_:)), keyEquivalent: "q")
        for it in m.items { it.target = self }
        statusItem.menu = m
    }

    func setIcon(_ state: String) {
        DispatchQueue.main.async {
            guard let btn = self.statusItem.button else { return }
            switch state {
            case "rec":  btn.title = "● REC"
            case "busy": btn.title = "⋯"
            default:     btn.title = "🎙"
            }
        }
    }

    @objc func showDictations() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "Recent Dictations"
        w.center()
        let scroll = NSScrollView(frame: w.contentView!.bounds)
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        let tv = NSTextView(frame: scroll.bounds)
        tv.autoresizingMask = [.width, .height]
        tv.isEditable = false
        tv.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        tv.string = EventLog.shared.recentRecordings(50)
        scroll.documentView = tv
        w.contentView = scroll
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func revealDB() { NSWorkspace.shared.activateFileViewerSelecting([EventLog.shared.dbURL]) }
    @objc func recheckAX() { refreshEventTap(reason: "user_recheck_ax", prompt: true) }
    @objc func recheckIM() { refreshEventTap(reason: "user_recheck_im", prompt: true) }
    @objc func openInputMonitoringPane() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
    }
    @objc func openMicrophonePane() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }
    @objc func openSpeechPane() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")!)
    }
    @objc func showAbout() {
        let a = NSAlert()
        a.messageText = "LocalDictate"
        a.informativeText = "Hold Right Option → speak → release → text pastes at cursor.\n\n100% on-device via Apple's Speech framework. No network, no API keys."
        a.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    // MARK: - Global hotkey (CGEventTap)

    func installEventTap() {
        if let tap = eventTap {
            if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
            if tapWatchdog == nil { installTapWatchdog() }
            return
        }
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        let cb: CGEventTapCallBack = { _, type, event, refcon in
            let me = Unmanaged<Dictator>.fromOpaque(refcon!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                LOG("WARN", "tap_disabled", type == .tapDisabledByTimeout ? "timeout" : "user_input")
                DispatchQueue.main.async { me.refreshEventTap(reason: "tap_disabled", prompt: false) }
                return Unmanaged.passUnretained(event)
            }
            if type == .flagsChanged {
                let kc = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
                if kc == HOTKEY_KEYCODE {
                    let pressed = event.flags.contains(.maskAlternate)
                    DispatchQueue.main.async { me.handleHotkey(pressed: pressed) }
                }
            }
            return Unmanaged.passUnretained(event)
        }
        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .listenOnly, eventsOfInterest: mask,
                                          callback: cb, userInfo: refcon) else {
            LOG("ERROR", "event_tap_create_failed", "Accessibility not granted")
            return
        }
        eventTap = tap
        let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
        eventTapSource = src
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        LOG("INFO", "event_tap_installed", "keycode=\(HOTKEY_KEYCODE)")
        installTapWatchdog()
    }

    func installTapWatchdog() {
        tapWatchdog?.invalidate()
        tapWatchdog = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self, let t = self.eventTap else { return }
            if !CGEvent.tapIsEnabled(tap: t) {
                let ax = self.checkAccessibility(prompt: false)
                let im = self.checkInputMonitoring(prompt: false)
                guard ax && im else {
                    self.teardownEventTap()
                    LOG("WARN", "event_tap_inactive", "reason=watchdog ax=\(ax) input_monitoring=\(im)")
                    return
                }
                CGEvent.tapEnable(tap: t, enable: true)
                LOG("WARN", "tap_watchdog", "reenabled")
            }
        }
    }

    func teardownEventTap() {
        tapWatchdog?.invalidate(); tapWatchdog = nil
        if let src = eventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), src, .commonModes)
            eventTapSource = nil
        }
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
            eventTap = nil
            LOG("INFO", "event_tap_removed", "")
        }
    }

    func handleHotkey(pressed: Bool) {
        LOG("DEBUG", "hotkey", "pressed=\(pressed) recording=\(recording)")
        if pressed && !recording { startRecording() }
        else if !pressed && recording { stopAndTranscribe() }
    }

    // MARK: - Recording

    func startRecording() {
        ensureMicrophoneAccess { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                self.notify("LocalDictate", "Microphone access required")
                self.openMicrophonePane()
                return
            }
            self.startRecordingNow()
        }
    }

    func ensureMicrophoneAccess(_ completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: completion(true)
        case .notDetermined:
            NSApp.activate(ignoringOtherApps: true)
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default: completion(false)
        }
    }

    func startRecordingNow() {
        let eng = AVAudioEngine()
        let input = eng.inputNode
        let hw = input.outputFormat(forBus: 0)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("localdictate-\(Int(Date().timeIntervalSince1970)).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: hw.sampleRate,
            AVNumberOfChannelsKey: hw.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        do {
            let f = try AVAudioFile(forWriting: url, settings: settings)
            input.installTap(onBus: 0, bufferSize: 4096, format: hw) { buf, _ in try? f.write(from: buf) }
            try eng.start()
            engine = eng; file = f; recordingURL = url
            recording = true
            setIcon("rec")
            if AppSettings.shared.playSounds { NSSound(named: "Tink")?.play() }
            if AppSettings.shared.showHUD { hud.show("Listening…", color: .systemRed) }
            LOG("INFO", "rec_start", "sr=\(Int(hw.sampleRate)) ch=\(hw.channelCount)")
        } catch {
            LOG("ERROR", "rec_start_failed", "\(error)")
            notify("LocalDictate", "Could not start mic: \(error.localizedDescription)")
        }
    }

    func stopAndTranscribe() {
        recording = false
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        file = nil
        setIcon("busy")
        if AppSettings.shared.showHUD { hud.show("Transcribing…", color: .systemYellow) }
        guard let url = recordingURL else { setIcon("mic"); hud.hide(); return }
        recordingURL = nil

        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        pendingTarget = currentTarget()
        pendingAudioStats = analyzeAudio(url: url)
        LOG("INFO", "rec_stop", "bytes=\(size) seconds=\(String(format: "%.2f", pendingAudioStats?.seconds ?? 0))")
        if size < 8_000 {
            LOG("WARN", "rec_too_short", "bytes=\(size) discarded")
            pendingTarget = nil; pendingAudioStats = nil
            try? FileManager.default.removeItem(at: url)
            setIcon("mic"); hud.hide(); return
        }
        transcribe(url: url)
    }

    // MARK: - Apple on-device STT

    func transcribe(url: URL) {
        let t0 = Date()
        LOG("INFO", "stt_start", "")
        ensureSpeechAuthorization { [weak self] authorized in
            guard let self = self else { return }
            guard authorized else {
                self.notify("LocalDictate", "Speech Recognition permission denied — open System Settings")
                self.failTranscription(url: url, reason: "stt_no_auth")
                return
            }
            let locale = Locale(identifier: AppSettings.shared.locale)
            let rec = self.recognizer ?? SFSpeechRecognizer(locale: locale)
            self.recognizer = rec
            guard let rec = rec, rec.isAvailable else {
                self.notify("LocalDictate", "Speech recognizer unavailable")
                self.failTranscription(url: url, reason: "stt_unavailable")
                return
            }
            if rec.supportsOnDeviceRecognition == false {
                self.notify("LocalDictate", "On-device recognition unavailable for \(locale.identifier)")
                self.failTranscription(url: url, reason: "stt_on_device_unsupported")
                return
            }

            let request = SFSpeechURLRecognitionRequest(url: url)
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = false
            if #available(macOS 13.0, *) { request.addsPunctuation = true }

            self.task = rec.recognitionTask(with: request) { [weak self] result, error in
                guard let self = self else { return }
                if let error = error {
                    self.notify("LocalDictate", "STT error: \(error.localizedDescription)")
                    self.failTranscription(url: url, reason: "stt_error", detail: error.localizedDescription)
                    return
                }
                guard let result = result, result.isFinal else { return }
                let text = result.bestTranscription.formattedString
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.failTranscription(url: url, reason: "stt_empty")
                    return
                }
                self.finishTranscription(url: url, rawText: text, t0: t0)
            }
        }
    }

    private func ensureSpeechAuthorization(_ completion: @escaping (Bool) -> Void) {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current == .authorized { completion(true); return }
        if current == .denied || current == .restricted { completion(false); return }
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async { completion(status == .authorized) }
        }
    }

    private func finishTranscription(url: URL, rawText: String, t0: Date) {
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = pendingTarget ?? currentTarget()
        let finalText = formatTranscript(trimmed, for: target)
        let stats = pendingAudioStats ?? AudioStats(seconds: 0, rms: 0, peak: 0)
        EventLog.shared.saveRecording(appName: target.appName, bundleID: target.bundleID,
                                      formattingMode: target.formattingMode,
                                      rawText: trimmed, finalText: finalText, sttMS: ms, audioStats: stats)
        LOG("INFO", "stt_ok", "ms=\(ms) chars=\(trimmed.count) app=\(target.appName) mode=\(target.formattingMode)")
        try? FileManager.default.removeItem(at: url)
        pendingTarget = nil; pendingAudioStats = nil
        DispatchQueue.main.async {
            self.setIcon("mic"); self.hud.hide(); self.paste(finalText)
        }
    }

    private func failTranscription(url: URL, reason: String, detail: String = "") {
        try? FileManager.default.removeItem(at: url)
        LOG("ERROR", reason, detail)
        pendingTarget = nil; pendingAudioStats = nil
        DispatchQueue.main.async { self.setIcon("mic"); self.hud.hide() }
    }

    func analyzeAudio(url: URL) -> AudioStats? {
        guard let audioFile = try? AVAudioFile(forReading: url) else { return nil }
        let format = audioFile.processingFormat
        let frameCount = AVAudioFrameCount(audioFile.length)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              (try? audioFile.read(into: buffer)) != nil,
              let channel = buffer.floatChannelData?[0] else { return nil }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return nil }
        var sumSquares = 0.0, peak = 0.0
        for i in 0..<frames {
            let s = Double(channel[i]); sumSquares += s * s; peak = max(peak, abs(s))
        }
        return AudioStats(seconds: Double(frames) / format.sampleRate,
                          rms: sqrt(sumSquares / Double(frames)), peak: peak)
    }

    // MARK: - Target + formatting

    func currentTarget() -> PasteTarget {
        let app = NSWorkspace.shared.frontmostApplication
        let appName = app?.localizedName ?? "Unknown"
        let bundleID = app?.bundleIdentifier ?? "unknown"
        return PasteTarget(appName: appName, bundleID: bundleID,
                           formattingMode: formattingMode(forAppName: appName, bundleID: bundleID))
    }

    func formattingMode(forAppName appName: String, bundleID: String) -> String {
        let h = "\(appName) \(bundleID)".lowercased()
        if h.contains("terminal") || h.contains("iterm") || h.contains("warp") { return "terminal" }
        if h.contains("xcode") || h.contains("visual studio code") || h.contains("zed") { return "code" }
        if h.contains("slack") || h.contains("discord") || h.contains("messages") ||
            h.contains("whatsapp") || h.contains("telegram") || h.contains("mail") { return "chat" }
        if h.contains("notion") || h.contains("obsidian") || h.contains("notes") ||
            h.contains("word") || h.contains("pages") { return "prose" }
        return "default"
    }

    func formatTranscript(_ text: String, for target: PasteTarget) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let s = AppSettings.shared
        guard s.enableFormatting else { return trimmed }
        let mode = s.formattingMode == "auto" ? target.formattingMode : s.formattingMode
        switch mode {
        case "terminal": return normalizeInlineWhitespace(asciiPunctuation(trimmed))
        case "code":
            return asciiPunctuation(trimmed)
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        case "chat", "prose", "default":
            let n = normalizeSentenceSpacing(trimmed)
            return (mode == "prose") ? n : collapseBlankLines(n)
        default: return trimmed
        }
    }

    func asciiPunctuation(_ t: String) -> String {
        t.replacingOccurrences(of: "\u{201C}", with: "\"")
         .replacingOccurrences(of: "\u{201D}", with: "\"")
         .replacingOccurrences(of: "\u{2019}", with: "'")
         .replacingOccurrences(of: "\u{2018}", with: "'")
         .replacingOccurrences(of: "\u{2014}", with: "--")
         .replacingOccurrences(of: "\u{2013}", with: "-")
    }

    func normalizeInlineWhitespace(_ t: String) -> String {
        t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
         .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func normalizeSentenceSpacing(_ t: String) -> String {
        var out = t.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        out = out.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        out = out.replacingOccurrences(of: " *([,.;:!?]) *", with: "$1 ", options: .regularExpression)
        out = out.replacingOccurrences(of: " +\n", with: "\n", options: .regularExpression)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func collapseBlankLines(_ t: String) -> String {
        t.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
    }

    // MARK: - Paste

    func paste(_ text: String) {
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(text, forType: .string)
        let src = CGEventSource(stateID: .combinedSessionState)
        let v = CGKeyCode(kVK_ANSI_V)
        let down = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: true); down?.flags = .maskCommand
        let up = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: false); up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
        LOG("INFO", "paste", "chars=\(text.count)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            pb.clearContents()
            if let saved = saved { pb.setString(saved, forType: .string) }
        }
    }

    func notify(_ title: String, _ body: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in
            let content = UNMutableNotificationContent()
            content.title = title; content.body = body
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}

// MARK: - Main

let app = NSApplication.shared
let delegate = Dictator()
app.delegate = delegate
app.run()

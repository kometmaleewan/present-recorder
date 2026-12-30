import AVFoundation
import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit

private enum State: Equatable {
    case idle, countdown(Int), recording, saving
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let engine = CaptureEngine()
    private let hotKeys = HotKeys()
    private let defaults = UserDefaults.standard
    private var settings = OverlaySettings()
    private var state = State.idle { didSet { refreshUI() } }

    private var window: NSWindow!
    private var statusItem: NSStatusItem!
    private let preview = PreviewView(frame: .zero)
    private let displayPopup = NSPopUpButton()
    private let cameraPopup = NSPopUpButton()
    private let microphonePopup = NSPopUpButton()
    private let cornerPopup = NSPopUpButton()
    private let shapePopup = NSPopUpButton()
    private let fitPopup = NSPopUpButton()
    private let sizeSlider = NSSlider(value: 0.18, minValue: 0.10, maxValue: 0.40, target: nil, action: nil)
    private let levelMeter = NSLevelIndicator()
    private let faceCheck = NSButton(checkboxWithTitle: "แสดงหน้า (⌃⌥⌘H)", target: nil, action: nil)
    private let mirrorCheck = NSButton(checkboxWithTitle: "กลับซ้าย-ขวาแบบส่องกระจก", target: nil, action: nil)
    private let minimizeCheck = NSButton(checkboxWithTitle: "ย่อหน้าต่างนี้ตอนอัด", target: nil, action: nil)
    private let countdownCheck = NSButton(checkboxWithTitle: "นับถอยหลัง 3 วินาที", target: nil, action: nil)
    private let recordButton = NSButton(title: "", target: nil, action: nil)
    private let playButton = NSButton(title: "เล่นคลิปล่าสุด", target: nil, action: nil)
    private let folderButton = NSButton(title: "เปิดโฟลเดอร์วิดีโอ", target: nil, action: nil)
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let warningLabel = NSTextField(wrappingLabelWithString: "")
    private let privacyButton = NSButton(title: "เปิดหน้าตั้งค่าสิทธิ์", target: nil, action: nil)
    private let relaunchButton = NSButton(title: "เปิดโปรแกรมใหม่", target: nil, action: nil)
    private var permissionRow: NSStackView!

    private var cameras: [AVCaptureDevice] = []
    private var microphones: [AVCaptureDevice] = []
    private var cameraAllowed = false
    private var microphoneAllowed = false
    private var screenError: String?
    private var deviceProblems: [String] = []
    private var countdownTimer: Timer?
    private var clockTimer: Timer?
    private var recordingStart = Date()
    private var activity: NSObjectProtocol?
    private var lastRecording: URL?
    private var terminating = false

    private var outputFolder: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PresentRecorder")
    }

    // MARK: - เริ่มโปรแกรม

    func applicationDidFinishLaunching(_ notification: Notification) {
        loadSettings()
        buildMenus()
        buildWindow()

        engine.onPreview = { [weak self] in self?.preview.show($0) }
        engine.onAudioLevel = { [weak self] peak in
            // แสดงเป็นเดซิเบล -50...0 ให้เห็นการขยับชัด
            self?.levelMeter.doubleValue = Double(max(0, (20 * log10(max(peak, 0.00001)) + 50) / 50)) * 20
        }
        engine.onFailure = { [weak self] message in self?.fail(message) }
        engine.update(settings)

        hotKeys.register(keyCode: kVK_ANSI_R) { [weak self] in self?.toggleRecording() }
        hotKeys.register(keyCode: kVK_ANSI_H) { [weak self] in self?.toggleFace() }

        NotificationCenter.default.addObserver(self, selector: #selector(devicesChanged),
                                               name: AVCaptureDevice.wasConnectedNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(devicesChanged),
                                               name: AVCaptureDevice.wasDisconnectedNotification, object: nil)

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refreshUI()
        Task { @MainActor in await self.requestPermissions() }
        #if AUTOTEST
        runAutoTest()
        #endif
    }

    @MainActor
    private func requestPermissions() async {
        // ขอสิทธิ์หน้าจอก่อน เพราะต้องเปิดโปรแกรมใหม่หลังอนุญาต
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        await startScreen()
        cameraAllowed = await AVCaptureDevice.requestAccess(for: .video)
        microphoneAllowed = await AVCaptureDevice.requestAccess(for: .audio)
        Log.write("permissions screen=\(CGPreflightScreenCaptureAccess()) camera=\(cameraAllowed) mic=\(microphoneAllowed)")
        reloadDevices()
    }

    private func startScreen() async {
        let index = max(displayPopup.indexOfSelectedItem, 0)
        let displayID = NSScreen.screens.indices.contains(index)
            ? NSScreen.screens[index].deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            : nil
        var message: String?
        do {
            try await engine.startScreen(displayID: displayID ?? CGMainDisplayID())
        } catch {
            Log.write("screen capture failed: \(error)")
            message = error.localizedDescription
        }
        await MainActor.run {
            self.screenError = message
            self.refreshUI()
        }
    }

    // MARK: - อุปกรณ์

    private func reloadDevices() {
        cameras = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified).devices
        microphones = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices

        fill(cameraPopup, with: cameras, savedKey: "camera", none: "ไม่ใช้กล้อง",
             preferred: cameras.first { $0.deviceType == .builtInWideAngleCamera } ?? cameras.first)
        // ไมค์ในตัวเครื่องมาก่อน กันไม่ให้ไปเลือกไดรเวอร์เสียงเสมือนซึ่งไม่ได้ยินเสียงพูด
        let builtInTransport = Int32(bitPattern: 0x626C746E) // 'bltn'
        fill(microphonePopup, with: microphones, savedKey: "microphone", none: "ไม่ใช้ไมค์",
             preferred: microphones.first { $0.transportType == builtInTransport }
                 ?? AVCaptureDevice.default(for: .audio))
        applyDevices()
    }

    private func fill(_ popup: NSPopUpButton, with devices: [AVCaptureDevice], savedKey: String,
                      none: String, preferred: AVCaptureDevice?) {
        popup.removeAllItems()
        // ใช้ NSMenu โดยตรง เพราะ addItem(withTitle:) จะลบรายการที่ชื่อซ้ำ
        for device in devices {
            let item = NSMenuItem(title: device.localizedName, action: nil, keyEquivalent: "")
            item.representedObject = device.uniqueID
            popup.menu?.addItem(item)
        }
        popup.menu?.addItem(NSMenuItem(title: none, action: nil, keyEquivalent: ""))

        let saved = defaults.string(forKey: savedKey)
        if saved == "none" {
            popup.selectItem(at: devices.count)
        } else if let index = devices.firstIndex(where: { $0.uniqueID == saved })
                    ?? devices.firstIndex(where: { $0.uniqueID == preferred?.uniqueID }) {
            popup.selectItem(at: index)
        } else {
            popup.selectItem(at: 0)
        }
    }

    private func selected(_ popup: NSPopUpButton, from devices: [AVCaptureDevice]) -> AVCaptureDevice? {
        let id = popup.selectedItem?.representedObject as? String
        return devices.first { $0.uniqueID == id }
    }

    private func applyDevices() {
        let camera = cameraAllowed ? selected(cameraPopup, from: cameras) : nil
        let microphone = microphoneAllowed ? selected(microphonePopup, from: microphones) : nil
        if microphone == nil { levelMeter.doubleValue = 0 }
        engine.configureDevices(camera: camera, microphone: microphone) { [weak self] problems in
            problems.forEach { Log.write($0) }
            self?.deviceProblems = problems
            self?.refreshUI()
        }
    }

    @objc private func devicesChanged() {
        DispatchQueue.main.async {
            if self.state == .idle { self.reloadDevices() }
        }
    }

    @objc private func deviceSelected(_ sender: NSPopUpButton) {
        let key = sender === cameraPopup ? "camera" : "microphone"
        defaults.set(sender.selectedItem?.representedObject as? String ?? "none", forKey: key)
        applyDevices()
    }

    @objc private func displaySelected() {
        Task { await startScreen() }
    }

    // MARK: - การจัดวาง

    private func loadSettings() {
        defaults.register(defaults: ["size": 0.18, "centerX": 1.0, "centerY": 0.0,
                                     "minimize": true, "countdown": true])
        settings.size = CGFloat(defaults.double(forKey: "size"))
        settings.center = CGPoint(x: defaults.double(forKey: "centerX"), y: defaults.double(forKey: "centerY"))
        settings.shape = OverlayShape(rawValue: defaults.integer(forKey: "shape")) ?? .circle
        settings.screenFit = ScreenFit(rawValue: defaults.integer(forKey: "fit")) ?? .fit
        settings.mirror = defaults.bool(forKey: "mirror")
    }

    private func saveSettings() {
        defaults.set(Double(settings.size), forKey: "size")
        defaults.set(Double(settings.center.x), forKey: "centerX")
        defaults.set(Double(settings.center.y), forKey: "centerY")
        defaults.set(settings.shape.rawValue, forKey: "shape")
        defaults.set(settings.screenFit.rawValue, forKey: "fit")
        defaults.set(settings.mirror, forKey: "mirror")
        defaults.set(minimizeCheck.state == .on, forKey: "minimize")
        defaults.set(countdownCheck.state == .on, forKey: "countdown")
        engine.update(settings)
    }

    private static let corners = [CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 0),
                                  CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)]

    @objc private func layoutChanged(_ sender: Any?) {
        if sender as? NSPopUpButton === cornerPopup, Self.corners.indices.contains(cornerPopup.indexOfSelectedItem) {
            settings.center = Self.corners[cornerPopup.indexOfSelectedItem]
        }
        settings.size = CGFloat(sizeSlider.doubleValue)
        settings.shape = OverlayShape(rawValue: shapePopup.indexOfSelectedItem) ?? .circle
        settings.screenFit = ScreenFit(rawValue: fitPopup.indexOfSelectedItem) ?? .fit
        settings.visible = faceCheck.state == .on
        settings.mirror = mirrorCheck.state == .on
        saveSettings()
    }

    @objc private func toggleFace() {
        faceCheck.state = faceCheck.state == .on ? .off : .on
        layoutChanged(nil)
    }

    // MARK: - การอัด

    @objc private func toggleRecording() {
        switch state {
        case .idle: beginCountdown()
        case .countdown: cancelCountdown()
        case .recording: stopRecording()
        case .saving: break
        }
    }

    private func beginCountdown() {
        guard engine.hasScreenFrame else {
            showWindow()
            statusLabel.stringValue = "ยังไม่ได้ภาพหน้าจอ จึงเริ่มอัดไม่ได้"
            return
        }
        if !microphoneAllowed || selected(microphonePopup, from: microphones) == nil {
            showWindow()
            guard confirm("คลิปนี้จะไม่มีเสียง", detail: "ยังไม่ได้เลือกไมค์ หรือยังไม่ได้อนุญาตให้ใช้ไมค์",
                          proceed: "อัดแบบไม่มีเสียง") else { return }
        }
        if minimizeCheck.state == .on { window.miniaturize(nil) }
        guard countdownCheck.state == .on else { startRecording(); return }

        state = .countdown(3)
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, case .countdown(let remaining) = self.state else { return }
            if remaining > 1 {
                self.state = .countdown(remaining - 1)
            } else {
                self.countdownTimer?.invalidate()
                self.startRecording()
            }
        }
    }

    private func cancelCountdown() {
        countdownTimer?.invalidate()
        state = .idle
        showWindow()
    }

    private func startRecording() {
        do {
            try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let url = outputFolder.appendingPathComponent("present-\(formatter.string(from: Date())).mp4")
            let includeAudio = microphoneAllowed && selected(microphonePopup, from: microphones) != nil
            try engine.startRecording(to: url, includeAudio: includeAudio)
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleDisplaySleepDisabled], reason: "กำลังอัดวิดีโอ")
            recordingStart = Date()
            clockTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                self?.refreshUI()
            }
            Log.write("recording started \(url.lastPathComponent) audio=\(includeAudio)")
            state = .recording
        } catch {
            Log.write("start failed: \(error)")
            state = .idle
            showWindow()
            statusLabel.stringValue = "เริ่มอัดไม่ได้: \(error.localizedDescription)"
        }
    }

    private func stopRecording(reason: String? = nil) {
        guard state == .recording else { return }
        clockTimer?.invalidate()
        let expectedAudio = microphoneAllowed && selected(microphonePopup, from: microphones) != nil
        state = .saving
        engine.stopRecording { [weak self] result, peak in
            guard let self else { return }
            if let activity = self.activity { ProcessInfo.processInfo.endActivity(activity) }
            self.activity = nil
            var message: String
            switch result {
            case .success(let recording):
                self.lastRecording = recording.url
                message = "บันทึกแล้ว (\(Self.timeText(recording.seconds))): \(recording.url.path)"
                if expectedAudio && (recording.audioBuffers == 0 || peak < 0.005) {
                    message += "\n⚠️ แทบไม่ได้ยินเสียงจากไมค์ ลองเล่นคลิปเช็กและเลือกไมค์ใหม่"
                }
                Log.write("saved \(recording.url.path) seconds=\(recording.seconds) frames=\(recording.videoFrames) "
                          + "audio=\(recording.audioBuffers) peak=\(peak)")
            case .failure(let error):
                message = "บันทึกไม่สำเร็จ: \(error.localizedDescription)"
                Log.write("save failed: \(error)")
            }
            if let reason { message = reason + "\n" + message }
            self.state = .idle
            self.statusLabel.stringValue = message
            if self.terminating {
                NSApp.reply(toApplicationShouldTerminate: true)
            } else {
                self.showWindow()
            }
        }
    }

    private func fail(_ message: String) {
        Log.write(message)
        if state == .recording {
            stopRecording(reason: message)
        } else {
            if case .countdown = state { cancelCountdown() }
            statusLabel.stringValue = message
        }
        if !engine.hasScreenFrame { screenError = message }
    }

    @objc private func playLast() {
        if let lastRecording { NSWorkspace.shared.open(lastRecording) }
    }

    @objc private func openFolder() {
        try? FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(outputFolder)
    }

    @objc private func openPrivacySettings() {
        let pane = !CGPreflightScreenCaptureAccess() ? "Privacy_ScreenCapture"
            : (!cameraAllowed ? "Privacy_Camera" : "Privacy_Microphone")
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    @objc private func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    // MARK: - หน้าตา

    private func refreshUI() {
        guard window != nil else { return }
        let busy = state != .idle
        switch state {
        case .idle:
            recordButton.title = "⏺  เริ่มอัด  (⌃⌥⌘R)"
            statusItem.button?.title = "⏺ อัด"
        case .countdown(let remaining):
            recordButton.title = "ยกเลิก (เริ่มใน \(remaining))"
            statusItem.button?.title = "เริ่มใน \(remaining)"
            statusLabel.stringValue = "กำลังจะเริ่มอัดใน \(remaining)…"
        case .recording:
            let elapsed = Self.timeText(Date().timeIntervalSince(recordingStart))
            recordButton.title = "⏹  หยุดอัด \(elapsed)  (⌃⌥⌘R)"
            statusItem.button?.title = "🔴 \(elapsed)"
            statusLabel.stringValue = "กำลังอัด… กด ⌃⌥⌘R หรือคลิกไอคอนบนแถบเมนูเพื่อหยุด"
        case .saving:
            recordButton.title = "กำลังบันทึก…"
            statusItem.button?.title = "กำลังบันทึก…"
        }
        recordButton.isEnabled = state != .saving && (busy || screenError == nil)
        [displayPopup, cameraPopup, microphonePopup].forEach { $0.isEnabled = !busy }
        playButton.isEnabled = !busy && lastRecording != nil

        var warnings: [String] = []
        if !CGPreflightScreenCaptureAccess() {
            warnings.append("• ยังไม่ได้สิทธิ์บันทึกหน้าจอ: เปิด PresentRecorder ในหน้า “การบันทึกหน้าจอ” แล้วกด “เปิดโปรแกรมใหม่”")
        } else if let screenError {
            warnings.append("• จับภาพหน้าจอไม่ได้: \(screenError)")
        }
        if AVCaptureDevice.authorizationStatus(for: .video) == .denied {
            warnings.append("• กล้องถูกปิดสิทธิ์ไว้")
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
            warnings.append("• ไมค์ถูกปิดสิทธิ์ไว้")
        }
        warnings += deviceProblems.map { "• \($0)" }
        warningLabel.stringValue = warnings.joined(separator: "\n")
        permissionRow.isHidden = warnings.isEmpty
    }

    private static func timeText(_ seconds: Double) -> String {
        let total = Int(seconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 800),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "PresentRecorder — อัดหน้าจอพร้อมหน้ากล้อง"
        window.isReleasedWhenClosed = false
        window.delegate = self

        for (index, screen) in NSScreen.screens.enumerated() {
            displayPopup.menu?.addItem(NSMenuItem(title: "\(index + 1). \(screen.localizedName)",
                                                  action: nil, keyEquivalent: ""))
        }
        displayPopup.target = self
        displayPopup.action = #selector(displaySelected)
        [cameraPopup, microphonePopup].forEach {
            $0.target = self
            $0.action = #selector(deviceSelected(_:))
        }

        cornerPopup.addItems(withTitles: ["ล่างขวา", "ล่างซ้าย", "บนขวา", "บนซ้าย", "กำหนดเอง (ลากในตัวอย่าง)"])
        cornerPopup.selectItem(at: Self.corners.firstIndex(of: settings.center) ?? 4)
        shapePopup.addItems(withTitles: ["วงกลม", "สี่เหลี่ยมมุมมน"])
        shapePopup.selectItem(at: settings.shape.rawValue)
        fitPopup.addItems(withTitles: ["เห็นจอครบ (มีขอบดำซ้าย-ขวา)", "เต็มเฟรม 16:9 (ตัดขอบบน-ล่าง)"])
        fitPopup.selectItem(at: settings.screenFit.rawValue)
        sizeSlider.doubleValue = Double(settings.size)
        sizeSlider.isContinuous = true
        faceCheck.state = .on
        mirrorCheck.state = settings.mirror ? .on : .off
        minimizeCheck.state = defaults.bool(forKey: "minimize") ? .on : .off
        countdownCheck.state = defaults.bool(forKey: "countdown") ? .on : .off
        for control in [cornerPopup, shapePopup, fitPopup, sizeSlider, faceCheck, mirrorCheck,
                        minimizeCheck, countdownCheck] as [NSControl] {
            control.target = self
            control.action = #selector(layoutChanged(_:))
        }

        levelMeter.levelIndicatorStyle = .continuousCapacity
        levelMeter.maxValue = 20
        levelMeter.warningValue = 17
        levelMeter.criticalValue = 19.5

        preview.onDrag = { [weak self] point in
            guard let self else { return }
            self.settings.center = point
            self.cornerPopup.selectItem(at: 4)
            self.saveSettings()
        }

        func label(_ text: String) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.alignment = .right
            return field
        }
        let grid = NSGridView(views: [
            [label("หน้าจอ"), displayPopup, label("ตำแหน่งหน้า"), cornerPopup],
            [label("กล้อง"), cameraPopup, label("ขนาดหน้า"), sizeSlider],
            [label("ไมค์"), microphonePopup, label("รูปทรง"), shapePopup],
            [label("ระดับเสียง"), levelMeter, label("ภาพจอ"), fitPopup],
            [NSGridCell.emptyContentView, faceCheck, NSGridCell.emptyContentView, minimizeCheck],
            [NSGridCell.emptyContentView, mirrorCheck, NSGridCell.emptyContentView, countdownCheck],
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.rowAlignment = .none
        grid.yPlacement = .center
        for control in [displayPopup, cameraPopup, microphonePopup, cornerPopup, shapePopup, fitPopup] {
            control.widthAnchor.constraint(equalToConstant: 270).isActive = true
        }
        sizeSlider.widthAnchor.constraint(equalToConstant: 270).isActive = true
        levelMeter.widthAnchor.constraint(equalToConstant: 270).isActive = true

        privacyButton.target = self
        privacyButton.action = #selector(openPrivacySettings)
        relaunchButton.target = self
        relaunchButton.action = #selector(relaunch)
        warningLabel.textColor = .systemOrange
        permissionRow = NSStackView(views: [warningLabel, privacyButton, relaunchButton])
        warningLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        recordButton.target = self
        recordButton.action = #selector(toggleRecording)
        recordButton.controlSize = .large
        recordButton.bezelStyle = .rounded
        recordButton.keyEquivalent = "\r"
        playButton.target = self
        playButton.action = #selector(playLast)
        folderButton.target = self
        folderButton.action = #selector(openFolder)
        let buttons = NSStackView(views: [recordButton, playButton, folderButton])
        buttons.spacing = 12

        statusLabel.stringValue = "ลากวงหน้าในตัวอย่างเพื่อย้ายตำแหน่งได้ หน้าต่างนี้จะไม่ติดไปในวิดีโอ"
        statusLabel.alignment = .center
        statusLabel.isSelectable = true

        let stack = NSStackView(views: [preview, permissionRow, grid, buttons, statusLabel])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        window.contentView = content
        let aspect = preview.heightAnchor.constraint(equalTo: preview.widthAnchor, multiplier: 9.0 / 16.0)
        aspect.priority = .defaultHigh
        preview.setContentHuggingPriority(.defaultLow, for: .vertical)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            preview.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            preview.heightAnchor.constraint(greaterThanOrEqualToConstant: 220),
            permissionRow.widthAnchor.constraint(equalTo: preview.widthAnchor),
            statusLabel.widthAnchor.constraint(equalTo: preview.widthAnchor),
            aspect,
        ])
        window.contentMinSize = NSSize(width: 760, height: 620)
        window.center()
    }

    private func buildMenus() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "ซ่อน PresentRecorder", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "ออก", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "ย่อหน้าต่าง", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "ปิด", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        NSApp.mainMenu = main

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        let items: [(String, Selector)] = [
            ("เริ่ม / หยุดอัด  (⌃⌥⌘R)", #selector(toggleRecording)),
            ("ซ่อน / แสดงหน้า  (⌃⌥⌘H)", #selector(toggleFace)),
            ("แสดงหน้าต่าง", #selector(showWindow)),
        ]
        for (title, action) in items {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "ออก", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        statusItem.menu = menu
    }

    @objc private func showWindow() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func confirm(_ title: String, detail: String, proceed: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "ยกเลิก")
        alert.addButton(withTitle: proceed)
        return alert.runModal() == .alertSecondButtonReturn
    }

    // MARK: - ปิดโปรแกรม

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // ถ้ากำลังอัดอยู่ ให้บันทึกไฟล์ให้เสร็จก่อนปิด
        switch state {
        case .recording:
            terminating = true
            stopRecording()
            return .terminateLater
        case .saving:
            terminating = true
            return .terminateLater
        default:
            return .terminateNow
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine.shutdown()
    }

    #if AUTOTEST
    /// เฉพาะ build สำหรับทดสอบ: --autotest <วินาที> อัดอัตโนมัติแล้วปิดตัวเอง
    private func runAutoTest() {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--autotest"), arguments.count > index + 1,
              let seconds = Double(arguments[index + 1]) else { return }
        var waited = 0.0
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
            waited += 1
            let ready = self.engine.hasScreenFrame && self.engine.hasCameraFrame && self.microphoneAllowed
            Log.write("autotest waiting=\(waited) screen=\(self.engine.hasScreenFrame) "
                      + "camera=\(self.engine.hasCameraFrame) mic=\(self.microphoneAllowed)")
            guard ready || waited >= 15 else { return }
            timer.invalidate()
            guard self.engine.hasScreenFrame else {
                Log.write("autotest aborted: no screen frame")
                NSApp.terminate(nil)
                return
            }
            self.minimizeCheck.state = .off
            self.countdownCheck.state = .off
            self.startRecording()
            Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in NSApp.terminate(nil) }
        }
    }
    #endif
}

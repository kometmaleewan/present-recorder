import Carbon.HIToolbox
import Foundation

enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/PresentRecorder.log")

    static func write(_ message: String) {
        let line = Data("\(ISO8601DateFormatter().string(from: Date())) \(message)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: url)
        }
    }
}

/// ปุ่มลัดที่ใช้ได้แม้กำลังอยู่ในโปรแกรมอื่น (ไม่ต้องขอสิทธิ์ Accessibility)
final class HotKeys {
    private var actions: [UInt32: () -> Void] = [:]
    private var references: [EventHotKeyRef] = []

    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            Unmanaged<HotKeys>.fromOpaque(context!).takeUnretainedValue().actions[id.id]?()
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
    }

    /// ลงทะเบียน ⌃⌥⌘ + ปุ่ม คืนค่า false ถ้าลงทะเบียนไม่ได้
    @discardableResult
    func register(keyCode: Int, action: @escaping () -> Void) -> Bool {
        let id = UInt32(actions.count + 1)
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(controlKey | optionKey | cmdKey),
                                         EventHotKeyID(signature: OSType(0x50524543), id: id),
                                         GetApplicationEventTarget(), 0, &reference)
        guard status == noErr, let reference else { return false }
        actions[id] = action
        references.append(reference)
        return true
    }
}

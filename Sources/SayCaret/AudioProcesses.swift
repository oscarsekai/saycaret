import CoreAudio
import Foundation

/// Core Audio 的 process 物件清單（決策 11、2.3）：誰在用麥克風、誰在播放聲音。
/// 錯誤：讀不到清單回傳 nil（呼叫端 log 一行，CONTRACT 3 表）；單一 process 的屬性讀不到當成沒有。副作用：無。
enum AudioProcesses {
    struct Info: Equatable {
        let objectID: AudioObjectID
        let pid: pid_t
        let bundleID: String?
        let isRunningInput: Bool
        let isRunningOutput: Bool
    }

    static func list() -> [Info]? {
        var addr = AudioDevices.address(kAudioHardwarePropertyProcessObjectList)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.compactMap { id in
            guard let pid: Int32 = scalar(id, kAudioProcessPropertyPID) else { return nil }
            return Info(objectID: id, pid: pid, bundleID: bundleID(id),
                        isRunningInput: (scalar(id, kAudioProcessPropertyIsRunningInput) as UInt32? ?? 0) != 0,
                        isRunningOutput: (scalar(id, kAudioProcessPropertyIsRunningOutput) as UInt32? ?? 0) != 0)
        }
    }

    /// SayCaret 自己在 Core Audio 的 process 物件；還沒用過音訊時系統不認得，回傳 nil。
    static func selfObject() -> AudioObjectID? {
        var addr = AudioDevices.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = ProcessInfo.processInfo.processIdentifier
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    private static func scalar<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> T? where T: FixedWidthInteger {
        var addr = AudioDevices.address(selector)
        var value: T = 0
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func bundleID(_ id: AudioObjectID) -> String? {
        var addr = AudioDevices.address(kAudioProcessPropertyBundleID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        let s = value.takeRetainedValue() as String
        return s.isEmpty ? nil : s
    }
}

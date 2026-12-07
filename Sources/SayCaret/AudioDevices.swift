import CoreAudio
import Foundation

/// 一支輸入裝置。`uid` 跨重開機、重新插拔都不變，用來比對；`id` 只在這次連線有效（決策 12）。
struct AudioInputDevice: Equatable, Identifiable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let isBluetooth: Bool
}

/// Core Audio 的輸入裝置查詢。錯誤：查不到的屬性當成沒有（回傳 nil 或略過那支）。副作用：無。
enum AudioDevices {
    static func inputs() -> [AudioInputDevice] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr
        else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids.compactMap(device)
    }

    /// 系統預設的輸入裝置；沒有任何輸入裝置時是 nil。
    static func defaultInput() -> AudioInputDevice? {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown
        else { return nil }
        return device(id)
    }

    /// 麥克風啟動失敗時寫進 log：系統預設與每支輸入裝置的 id，例如「預設 #109；MacBook Air的麥克風 #109、iPhone麥克風 #114」。
    static func summary() -> String {
        let list = inputs().map { "\($0.name) #\($0.id)" }.joined(separator: "、")
        return "預設 \(defaultInput().map { "#\($0.id)" } ?? "無")；\(list.isEmpty ? "沒有輸入裝置" : list)"
    }

    static func isAlive(_ id: AudioDeviceID) -> Bool {
        var addr = address(kAudioDevicePropertyDeviceIsAlive)
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &alive) == noErr && alive != 0
    }

    /// 有輸入聲道的裝置才回傳。
    private static func device(_ id: AudioDeviceID) -> AudioInputDevice? {
        var streams = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &size) == noErr, size > 0,
              let uid = string(id, kAudioDevicePropertyDeviceUID)
        else { return nil }
        let name = string(id, kAudioObjectPropertyName) ?? uid
        var transportAddr = address(kAudioDevicePropertyTransportType)
        var transport: UInt32 = 0
        var tsize = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(id, &transportAddr, 0, nil, &tsize, &transport)
        let bluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        return AudioInputDevice(id: id, uid: uid, name: name, isBluetooth: bluetooth)
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func address(_ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
}

/// 裝置插拔或系統預設輸入改變時，在主執行緒呼叫 `onChange`。設定視窗的清單與「選的麥克風接回來」用。
/// 錯誤：註冊失敗時記進 app.log，不會回呼。副作用：註冊 Core Audio 監聽，`deinit` 時移除。
final class AudioDeviceWatcher {
    private let block: AudioObjectPropertyListenerBlock
    private let selectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice]

    init(onChange: @escaping @MainActor () -> Void) {
        block = { _, _ in MainActor.assumeIsolated { onChange() } }
        for s in selectors {
            var addr = AudioDevices.address(s)
            let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, block)
            if status != noErr { AppLog.write("裝置插拔監聽註冊失敗（\(status)）：設定視窗的麥克風清單要重開才更新") }
        }
    }

    deinit {
        for s in selectors {
            var addr = AudioDevices.address(s)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, block)
        }
    }
}

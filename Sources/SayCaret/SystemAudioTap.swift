import AVFoundation
import CoreAudio
import Foundation
import SayCaretCore

/// 電腦聲音（「對方」那一軌）的 process tap（決策 1、2.3）：`CATapDescription` 錄全部 process、排除 SayCaret 自己，
/// 接進私有的 aggregate device，IOProc 收到的立體聲 float 混成單聲道、轉 16kHz int16（`AudioPipeline` 混音模式）。
///
/// 錯誤：建立失敗時 `start` 丟 `TapError`，已建好的部分會先拆掉（呼叫端變成提示卡「錄不到電腦聲音」，只錄「我」）；
/// 錄音中的事件由 `onEvent` 回報（輸出裝置改變、主裝置不在了），由 `TapHealth` 決定要不要重建。
/// 副作用：建立／銷毀 tap 與 aggregate device；音訊在 `queue` 上呼叫 `onChunk`（0.25 秒一塊）；第一次建立時系統會跳
/// 「錄製系統音訊」權限詢問。被拒時 tap 照樣建得起來、只錄到 0（決策 1），由 `TapHealth` 偵測。
/// `start`／`stop` 從主執行緒呼叫；`stop` 可重複呼叫。
final class SystemAudioTap: @unchecked Sendable {
    enum TapError: Error, Equatable {
        case noOutputDevice
        case createTap(OSStatus)
        case tapFormat(OSStatus)
        case createAggregate(OSStatus)
        case pipeline
        case ioProc(OSStatus)
        case start(OSStatus)
    }

    enum Event: Equatable {
        /// 預設輸出裝置改變。
        case outputDeviceChanged
        /// aggregate device 的主裝置 `DeviceIsAlive` 變成 0。
        case mainDeviceDied
    }

    /// 16kHz 單聲道 int16，0.25 秒一塊，在 `queue` 上呼叫。
    var onChunk: ((Data) -> Void)?
    /// 每個 IO 週期的 RMS（音量條用），在 `queue` 上呼叫。
    var onLevel: ((Float) -> Void)?
    /// 在 `queue` 上呼叫。
    var onEvent: ((Event) -> Void)?

    let queue = DispatchQueue(label: "saycaret.tap")
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var started = false
    private var mainDevice = AudioObjectID(kAudioObjectUnknown)
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var aliveListener: AudioObjectPropertyListenerBlock?
    private var pipeline: AudioPipeline?
    private var format: AVAudioFormat?
    private var generation = 0  // 每次 start 加一，舊的回呼看到不同就略過

    func start() throws {
        guard tapID == kAudioObjectUnknown else { return }
        do { try build() } catch {
            teardown()
            throw error
        }
    }

    /// 完整拆除順序（2.3）：停 IOProc → 銷毀 IOProc → 銷毀 aggregate device → 銷毀 tap。
    func stop() {
        teardown()
    }

    /// 有別的 process（不含 SayCaret 自己）正在播放聲音（`kAudioProcessPropertyIsRunningOutput`）；讀不到當成沒有。
    func othersPlaying() -> Bool {
        let me = ProcessInfo.processInfo.processIdentifier
        return AudioProcesses.list()?.contains { $0.isRunningOutput && $0.pid != me } ?? false
    }

    // MARK: - 建立

    private func build() throws {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var outAddr = AudioDevices.address(kAudioHardwarePropertyDefaultOutputDevice)
        var outputID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &outAddr, 0, nil, &size, &outputID) == noErr,
              outputID != kAudioObjectUnknown, let outputUID = Self.uid(outputID)
        else { throw TapError.noOutputDevice }
        mainDevice = outputID

        // 排除 SayCaret 自己：要用自己的 audio process object（TranslatePIDToProcessObject）
        let excluded = AudioProcesses.selfObject().map { [$0] } ?? []
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        desc.name = "SayCaret 筆記"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        var status = AudioHardwareCreateProcessTap(desc, &tapID)
        guard status == noErr else { tapID = AudioObjectID(kAudioObjectUnknown); throw TapError.createTap(status) }

        var fmtAddr = AudioDevices.address(kAudioTapPropertyFormat)
        var asbd = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioObjectGetPropertyData(tapID, &fmtAddr, 0, nil, &asbdSize, &asbd)
        guard status == noErr else { throw TapError.tapFormat(status) }
        guard let fmt = AVAudioFormat(streamDescription: &asbd), let p = AudioPipeline(inputFormat: fmt, mixToMono: true)
        else { throw TapError.pipeline }
        format = fmt
        pipeline = p

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SayCaret 筆記",
            kAudioAggregateDeviceUIDKey: "com.oscarsekai.SayCaret.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: desc.uuid.uuidString,
            ]],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else { aggregateID = AudioObjectID(kAudioObjectUnknown); throw TapError.createAggregate(status) }

        generation += 1
        let gen = generation
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, input, _, _, _ in
            self?.ioProc(input, generation: gen)
        }
        guard status == noErr else { procID = nil; throw TapError.ioProc(status) }
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { throw TapError.start(status) }
        started = true
        watch(gen)
    }

    /// IOProc 在 `queue` 上跑（建立時指定），直接餵 pipeline，不需要另外切執行緒。
    private func ioProc(_ input: UnsafePointer<AudioBufferList>, generation gen: Int) {
        guard gen == generation, let fmt = format, let pipeline else { return }
        // 不複製：pipeline.push 同步用完就還，buffer 只在這次回呼內有效
        guard let buffer = AVAudioPCMBuffer(pcmFormat: fmt, bufferListNoCopy: input, deallocator: nil) else { return }
        if let onLevel, let ch = buffer.floatChannelData, buffer.frameLength > 0 {
            let n = Int(buffer.frameLength), step = buffer.stride
            var sum: Float = 0
            for i in 0..<n { sum += ch[0][i * step] * ch[0][i * step] }
            onLevel((sum / Float(n)).squareRoot())
        }
        for chunk in pipeline.push(buffer) { onChunk?(chunk) }
    }

    // MARK: - 監聽（2.3 tap 健康檢查的輸入）

    private func watch(_ gen: Int) {
        let output: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.generation == gen else { return }
            self.onEvent?(.outputDeviceChanged)
        }
        let alive: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.generation == gen, !AudioDevices.isAlive(self.mainDevice) else { return }
            self.onEvent?(.mainDeviceDied)
        }
        var outAddr = AudioDevices.address(kAudioHardwarePropertyDefaultOutputDevice)
        var aliveAddr = AudioDevices.address(kAudioDevicePropertyDeviceIsAlive)
        let a = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &outAddr, queue, output)
        let b = AudioObjectAddPropertyListenerBlock(mainDevice, &aliveAddr, queue, alive)
        if a != noErr || b != noErr { AppLog.write("tap 裝置監聽註冊失敗（\(a)、\(b)）：只剩 30 秒全 0 的重建") }
        outputListener = output
        aliveListener = alive
    }

    private func unwatch() {
        if let outputListener {
            var addr = AudioDevices.address(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, outputListener)
        }
        if let aliveListener {
            var addr = AudioDevices.address(kAudioDevicePropertyDeviceIsAlive)
            AudioObjectRemovePropertyListenerBlock(mainDevice, &addr, queue, aliveListener)
        }
        outputListener = nil
        aliveListener = nil
    }

    private func teardown() {
        unwatch()
        generation += 1
        if aggregateID != kAudioObjectUnknown, let procID {
            if started { AudioDeviceStop(aggregateID, procID) }  // 1. 停 IOProc
            AudioDeviceDestroyIOProcID(aggregateID, procID)  // 2. 銷毀 IOProc
        }
        procID = nil
        started = false
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }  // 3. 銷毀 aggregate
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }  // 4. 銷毀 tap
        tapID = AudioObjectID(kAudioObjectUnknown)
        // 還不滿一塊的尾端不要了：重建期間「對方」補靜音（決策 17），不會缺時間
        queue.sync { pipeline = nil; format = nil }
    }

    private static func uid(_ id: AudioObjectID) -> String? {
        var addr = AudioDevices.address(kAudioDevicePropertyDeviceUID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

import AVFoundation

/// 麥克風硬體格式 → 16kHz 單聲道 16-bit，並切成 0.25 秒一塊（CONTRACT 2.2、決策 10）。
/// 麥克風與模擬模式走同一條，模擬模式才涵蓋得到格式轉換（決策 18）。
///
/// 錯誤：無法建立轉換器時 init 回傳 nil；轉換失敗的那塊丟掉並回傳空陣列。副作用：無。不是執行緒安全，由呼叫端排隊。
public final class AudioPipeline {
    public static let chunkBytes = WAV.sampleRate / 4 * 2  // 0.25 秒

    public static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: Double(WAV.sampleRate), channels: 1, interleaved: true)!

    private let converter: AVAudioConverter
    private let inputFormat: AVAudioFormat
    /// 混音模式且來源是多聲道時，先自己平均成這個單聲道格式再轉換
    /// （AVAudioConverter 內建的多轉單是相加，兩聲道都大聲時會爆音）。
    private let mixFormat: AVAudioFormat?
    private var pending = Data()

    /// - Parameter mixToMono: true＝多聲道平均混成單聲道（電腦聲音的 process tap，決策 1）；
    ///   false（預設）＝只取第一聲道（麥克風）。
    public init?(inputFormat: AVAudioFormat, mixToMono: Bool = false) {
        let mix = mixToMono && inputFormat.channelCount > 1
        let source = mix ? AVAudioFormat(standardFormatWithSampleRate: inputFormat.sampleRate, channels: 1) : inputFormat
        guard let source, let c = AVAudioConverter(from: source, to: Self.outputFormat) else { return nil }
        // 多聲道麥克風只取第一聲道，不混音（混音會讓單側收音的裝置變小聲）；tap 是整個系統的立體聲輸出，要混
        if source.channelCount > 1 { c.channelMap = [0] }
        converter = c
        mixFormat = mix ? source : nil
        self.inputFormat = inputFormat
    }

    /// 餵一塊硬體格式的音訊，回傳湊滿的 0.25 秒區塊（可能 0 塊或多塊）。
    public func push(_ input: AVAudioPCMBuffer) -> [Data] {
        let buffer = mixFormat.flatMap { mixed(input, to: $0) } ?? input
        let ratio = Self.outputFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else { return [] }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if fed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, let ch = out.int16ChannelData else { return [] }
        pending.append(Data(bytes: ch[0], count: Int(out.frameLength) * 2))
        var chunks: [Data] = []
        while pending.count >= Self.chunkBytes {
            chunks.append(pending.prefix(Self.chunkBytes))
            pending.removeFirst(Self.chunkBytes)
        }
        return chunks
    }

    private func mixed(_ input: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let src = input.floatChannelData,
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: input.frameLength),
              let dst = out.floatChannelData?[0]
        else { return nil }
        let n = Int(input.frameLength)
        let channels = Int(input.format.channelCount)
        let stride = input.stride
        for i in 0..<n {
            var sum: Float = 0
            for c in 0..<channels { sum += src[c][i * stride] }
            dst[i] = sum / Float(channels)
        }
        out.frameLength = input.frameLength
        return out
    }

    /// 錄音結束：交出還不滿一塊的剩餘音訊。
    public func flush() -> Data? {
        defer { pending = Data() }
        return pending.isEmpty ? nil : pending
    }
}

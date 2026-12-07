import Combine
import Foundation

/// 兩軌音量（0…1，約 30Hz 更新）。獨立成一個 ObservableObject，只有音量條的畫面會跟著重畫。
/// 錯誤：無。副作用：無。
@MainActor
final class NoteLevels: ObservableObject {
    @Published var me: Float = 0
    @Published var them: Float = 0
}

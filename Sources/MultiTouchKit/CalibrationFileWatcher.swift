import Foundation

/// 校正工具可原子替換或刪除校正檔，所以從路徑輪詢 mtime。由裝置佇列建立及取消。
///
/// 輪詢在自己的佇列上讀取，讀檔再慢也不會延後觸控；裝置佇列只在 mtime 改變時收到一次非同步通知。
/// 兩個佇列都不會同步等待對方。每個監看各用一個佇列，前一個監看卡住的讀取不會拖慢下一個。
final class CalibrationFileWatcher: @unchecked Sendable {
    private let queue: DispatchQueue
    private let timer: DispatchSourceTimer
    /// 建立後只在 `pollQueue` 上存取
    private var previousDate: Date?
    /// 只在 `queue` 上存取：取消前已讀到、還在途中的結果據此丟棄
    private var isCancelled = false

    /// - Parameter pollQueue: 讀取 mtime 的序列佇列，不可與 `queue` 相同（測試時可指定，用來等待途中的讀取）
    init(queue: DispatchQueue,
         pollQueue: DispatchQueue = DispatchQueue(label: "MultiTouchKit.calibration-poll", qos: .utility),
         interval: DispatchTimeInterval = .seconds(2),
         leeway: DispatchTimeInterval = .milliseconds(500), modificationDate: @escaping @Sendable () -> Date?,
         onChange: @escaping @Sendable () -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        self.queue = queue
        // 基準要在返回前取得：呼叫端接著才讀取校正，之後的更新都會與這個基準不同
        previousDate = modificationDate()
        timer = DispatchSource.makeTimerSource(queue: pollQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let date = modificationDate()
            guard date != previousDate else { return }
            previousDate = date
            queue.async { [weak self] in
                guard let self, !isCancelled else { return }
                onChange()
            }
        }
        timer.resume()
    }

    deinit { timer.cancel() }

    /// 在 `queue` 上呼叫，不等待途中的讀取。返回後不會再通知
    func cancel() {
        dispatchPrecondition(condition: .onQueue(queue))
        isCancelled = true
        timer.cancel()
    }
}

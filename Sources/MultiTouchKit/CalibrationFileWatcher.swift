import Foundation

/// 校正工具可原子替換或刪除校正檔，所以從路徑輪詢 mtime。由裝置佇列建立及取消。
final class CalibrationFileWatcher: @unchecked Sendable {
    private let timer: DispatchSourceTimer
    private var previousDate: Date?

    init(queue: DispatchQueue, interval: DispatchTimeInterval = .seconds(2),
         leeway: DispatchTimeInterval = .milliseconds(500), modificationDate: @escaping @Sendable () -> Date?,
         onChange: @escaping @Sendable () -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        previousDate = modificationDate()
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let date = modificationDate()
            guard date != previousDate else { return }
            previousDate = date
            onChange()
        }
        timer.resume()
    }

    deinit { timer.cancel() }

    func cancel() { timer.cancel() }
}

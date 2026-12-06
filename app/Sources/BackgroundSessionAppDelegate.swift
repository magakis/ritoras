import UIKit

final class BackgroundSessionAppDelegate: NSObject, UIApplicationDelegate {
    private var logFlushObservers: [NSObjectProtocol] = []

    override init() {
        super.init()
        let center = NotificationCenter.default
        logFlushObservers = [
            UIApplication.didEnterBackgroundNotification,
            UIApplication.willTerminateNotification
        ].map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { _ in
                FileLogger.flushPendingLogs()
            }
        }
    }

    deinit {
        for observer in logFlushObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard identifier == BackgroundTranscriptionUploader.backgroundSessionIdentifier else {
            DispatchQueue.main.async(execute: completionHandler)
            return
        }

        BackgroundTranscriptionUploader.shared.setBackgroundEventsCompletionHandler {
            completionHandler()
        }
        BackgroundTranscriptionUploader.shared.restore { _ in }
    }
}

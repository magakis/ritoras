import SwiftUI
import AVFoundation
@main
struct RitorasApp: App {
    @UIApplicationDelegateAdaptor(BackgroundSessionAppDelegate.self) private var appDelegate
    @StateObject private var settings = AppSettings.shared
    @StateObject private var dictationViewModel = DictationViewModel()
    @State private var dictationRequest: DictationRequest?
    @Environment(\.scenePhase) private var scenePhase

    init() {
        FileLogger.shared.info(.app, "Container app launched", payload: ["version": Bundle.main.infoDictionary?["CFBundleVersion"] ?? "?"])
        // Log the resolved app-group identifier via FileLogger (post-resolution, safe to use FileLogger now).
        FileLogger.shared.debug(.app, "AppGroupResolver outcome", payload: [
            "resolvedIdentifier": SharedConfig.Defaults.appGroupId,
            "strategy": AppGroupResolver.shared.resolvedStrategy,
            "bundleId": Bundle.main.bundleIdentifier ?? "?",
            "containerPath": SharedConfig.snapshotFilePathDescription(),
            "resolutionTrace": AppGroupResolver.shared.resolutionTrace
        ])
        // Full resolution diagnostics incl. ALTAppGroups.
        SharedConfig.logAppGroupDiagnostics(component: .app)
        MetricKitSubscriber.shared.start()
        FileLogger.shared.info(.app, "MetricKit subscriber started")
        // Phase 4: prune expired failed-job records on launch.
        FailedJobStore.shared.pruneOlderThan(SharedConfig.Recording.retention)
        DictationDiagnosticsAudioStore.shared.maintainOnLaunch()
        // Phase 5: start network path monitor for resettable URLSession.
        NetworkChangeMonitor.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                SettingsView()
            }
            .environmentObject(settings)
            .environmentObject(dictationViewModel)
            .task {
                dictationViewModel.startLocalhostServer()
                dictationViewModel.setSceneActive(scenePhase == .active)
                // Request microphone permission from the container app.
                // The keyboard extension CANNOT show this dialog without being dismissed.
                if AVAudioSession.sharedInstance().recordPermission == .undetermined {
                    AVAudioSession.sharedInstance().requestRecordPermission { _ in }
                }
            }
            .task {
                await BackgroundTranscriptionUploader.shared.reconcileStartupTasks()
                await dictationViewModel.reconcilePendingJobsOnLaunch()
                BackgroundTranscriptionUploader.shared.sweepStaleJobs()
            }
            .task {
                // Phase 4: migrate flat-file logs, then run the first SQLite retention pass.
                let taskId = UIApplication.shared.beginBackgroundTask(withName: "LogStoreMigration")
                DispatchQueue.global(qos: .utility).async {
                    LogStoreMigration.runIfNeeded()
                    LogStore.shared.rotateIfNeeded()
                    DispatchQueue.main.async {
                        UIApplication.shared.endBackgroundTask(taskId)
                    }
                }
            }
            .task {
                // Phase 4: auto-retry sweep (opt-in, default off).
                guard SharedConfig.Recovery.autoRetryOnLaunch else { return }
                let maxRetries = SharedConfig.Recovery.maxAutoRetries
                let candidates = FailedJobStore.shared.list().filter {
                    $0.retryCount < maxRetries
                }
                guard !candidates.isEmpty else { return }
                FileLogger.shared.debug(.app, "auto-retry sweep starting",
                                        payload: ["count": candidates.count])
                for record in candidates {
                    try? await Task.sleep(nanoseconds: UInt64(
                        SharedConfig.Recovery.retryBackoffSeconds * 1_000_000_000))
                    await dictationViewModel.retry(jobId: record.jobId)
                }
            }
            .onOpenURL { url in
                FileLogger.shared.info(.app, "Received URL", payload: ["url": url.absoluteString])

                guard url.scheme == SharedConfig.Defaults.urlScheme,
                      url.host == SharedConfig.Defaults.dictateURLPath else {
                    FileLogger.shared.debug(.app, "URL doesn't match ritoras://dictate — ignoring",
                                              payload: ["url": url.absoluteString])
                    return
                }

                if let id = parseId(from: url) {
                    FileLogger.shared.info(.app, "Parsed dictation ID",
                                           payload: ["id": id.uuidString, "url": url.absoluteString])
                    dictationRequest = DictationRequest(id: id)
                    dictationViewModel.startLocalhostServer()
                } else {
                    FileLogger.shared.warn(.app, "Failed to parse ID from URL",
                                           payload: ["url": url.absoluteString])
                    // Don't present DictationView with random UUID
                }
            }
            .onChange(of: scenePhase) { newPhase in
                dictationViewModel.setSceneActive(newPhase == .active)
                let phaseName: String
                switch newPhase {
                case .active:
                    phaseName = "active"
                    dictationViewModel.startLocalhostServer()
                    dictationViewModel.reconcileOnActivation()
                    dictationViewModel.ensureLocalhostServerHealthy()
                case .background:
                    phaseName = "background"
                case .inactive:
                    phaseName = "inactive"
                @unknown default:
                    phaseName = "unknown"
                }
                FileLogger.shared.info(.lifecycle, "ScenePhase: \(phaseName)",
                                       payload: ["id": dictationViewModel.activeID.map { String($0.uuidString.prefix(8)) } ?? "nil"])
            }
            .fullScreenCover(item: $dictationRequest) { request in
                DictationView(requestId: request.id)
                    .environmentObject(dictationViewModel)
            }
        }
    }

    /// Parses a UUID from the `id` query parameter in the incoming URL.
    /// Supports both `ritoras://dictate` (returns nil) and
    /// `ritoras://dictate?id=<UUID>` (returns the parsed UUID).
    private func parseId(from url: URL) -> UUID? {
        // Try URLComponents first
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let idString = components.queryItems?.first(where: { $0.name == "id" })?.value,
           let uuid = UUID(uuidString: idString) {
            return uuid
        }
        // Manual fallback: parse query string directly
        guard let query = url.query else { return nil }
        for param in query.split(separator: "&") {
            let parts = param.split(separator: "=", maxSplits: 1)
            if parts.count == 2, parts[0] == "id" {
                let value = String(parts[1]).removingPercentEncoding ?? String(parts[1])
                if let uuid = UUID(uuidString: value) {
                    return uuid
                }
            }
        }
        return nil
    }
}

/// Identifiable wrapper for a dictation request UUID, used to present
/// DictationView as a `.fullScreenCover(item:)`.
struct DictationRequest: Identifiable {
    let id: UUID
}

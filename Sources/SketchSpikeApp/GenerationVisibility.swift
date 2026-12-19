import Foundation
#if canImport(UIKit)
import UIKit
import BackgroundTasks

/// The visible background layer for full-song renders — a
/// BGContinuedProcessingTask (iOS 26) submitted when a render
/// starts, so the system pill / Dynamic Island shows the render's
/// title and progress while André is elsewhere on the phone
/// (his standing rule: every long process registers one;
/// background URLSession alone is invisible and does not count).
///
/// Same identifier discipline as DownloadVisibility (the
/// PersonaSpike build-4 crash lesson): ONE fixed identifier,
/// registered at launch in the app delegate before anything can
/// submit; submit() never registers; a submission without a
/// confirmed launch registration is skipped — submitting an
/// unregistered identifier aborts the process in a scheduler
/// assertion Swift cannot catch. The exact identifier AND its
/// wildcard form both live in Info.plist.
///
/// Division of labour: the task only SHOWS the render. Expiration
/// completes the system task and asks the view model to stop the
/// render cleanly (the recorded stop source is the background
/// stop, exactly as SongSpike labels it) — MLX work is never left
/// submitting GPU work into a revoked grant.
final class GenerationTaskBox: @unchecked Sendable {
    let task: BGContinuedProcessingTask
    private(set) var title: String
    private let completeLock = NSLock()
    private var didComplete = false
    private var lastUnits: Int64 = -1
    private var lastReportAt = Date.distantPast

    init(_ task: BGContinuedProcessingTask, title: String) {
        self.task = task
        self.title = title
        task.progress.totalUnitCount = 1000
        task.progress.completedUnitCount = 0
        task.updateTitle(title, subtitle: "Rendering…")
    }

    func report(fraction: Double, subtitle: String) {
        let units = Int64(min(0.999, max(0, fraction)) * 1000)
        let now = Date()
        let shouldForward = completeLock.withLock {
            if didComplete { return false }
            let moved = abs(units - lastUnits) >= 5
            let stale = now.timeIntervalSince(lastReportAt) >= 1
            guard moved || stale else { return false }
            lastUnits = units
            lastReportAt = now
            return true
        }
        guard shouldForward else { return }
        task.progress.completedUnitCount = units
        task.updateTitle(title, subtitle: subtitle)
    }

    func complete(success: Bool) {
        let first: Bool = completeLock.withLock {
            if didComplete { return false }
            didComplete = true
            return true
        }
        guard first else { return }
        if success { task.progress.completedUnitCount = 1000 }
        task.setTaskCompleted(success: success)
    }
}

enum GenerationVisibility {
    static let taskID = "com.andrepato.sketchspike.generate"
    static let wildcardID = "com.andrepato.sketchspike.generate.*"

    private static let lock = NSLock()
    private nonisolated(unsafe) static var box: GenerationTaskBox?
    private nonisolated(unsafe) static var active = false
    private nonisolated(unsafe) static var pendingTitle = "Rendering a song"

    private nonisolated(unsafe) static var registeredStorage = false
    private static let registerLock = NSLock()
    static var isRegistered: Bool { registerLock.withLock { registeredStorage } }

    /// Called by the view model when the system grant expires:
    /// the render must stop cleanly rather than submit GPU work
    /// into a revoked grant. Storage follows the same
    /// lock-guarded nonisolated(unsafe) pattern as `box` above —
    /// set from the view model, read from the expiration handler
    /// on the scheduler's queue.
    private nonisolated(unsafe) static var onExpirationStorage: (@Sendable () -> Void)?
    static var onExpiration: (@Sendable () -> Void)? {
        get { lock.withLock { onExpirationStorage } }
        set { lock.withLock { onExpirationStorage = newValue } }
    }

    /// True while the system has delivered a live task for the
    /// current render — the view model's background-stop logic
    /// consults this: with a live grant, leaving the app does
    /// NOT stop the render (continuing is what the grant is
    /// for); without one, the SongSpike rule applies.
    static var hasActiveTask: Bool {
        lock.withLock { box != nil }
    }

    @discardableResult
    static func registerHandler() -> Bool {
        if isRegistered { return true }
        let ok = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: taskID, using: nil
        ) { task in
            guard let continued = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let delivered = GenerationTaskBox(continued, title: lock.withLock { pendingTitle })
            lock.withLock { box = delivered }
            continued.expirationHandler = {
                delivered.complete(success: false)
                lock.withLock {
                    if box === delivered { box = nil }
                    active = false
                }
                onExpiration?()
            }
            // A task delivered on a fresh launch with no render
            // running has nothing to show: complete it.
            DispatchQueue.main.async {
                let isActive = lock.withLock { active }
                if !isActive {
                    delivered.complete(success: true)
                    lock.withLock {
                        if box === delivered { box = nil }
                    }
                }
            }
        }
        registerLock.withLock { registeredStorage = ok }
        return ok
    }

    /// A render started (foreground user action only): submit
    /// the continued task so the pill appears when André leaves.
    static func begin(title: String) {
        lock.withLock {
            active = true
            pendingTitle = title
        }
        let hasBox = lock.withLock { box != nil }
        if hasBox { return }
        guard isRegistered else { return }
        let request = BGContinuedProcessingTaskRequest(
            identifier: taskID, title: title, subtitle: "Rendering…")
        request.strategy = .queue
        try? BGTaskScheduler.shared.submit(request)
    }

    static func report(fraction: Double, subtitle: String) {
        let current = lock.withLock { box }
        current?.report(fraction: fraction, subtitle: subtitle)
    }

    static func end(success: Bool) {
        let finished: GenerationTaskBox? = lock.withLock {
            active = false
            let current = box
            box = nil
            return current
        }
        finished?.complete(success: success)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskID)
    }
}
#endif

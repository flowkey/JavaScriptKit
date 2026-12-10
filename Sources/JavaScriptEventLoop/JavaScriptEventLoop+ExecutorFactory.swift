// Implementation of custom executors for JavaScript event loop
// This file implements the ExecutorFactory protocol to provide custom main and global executors
// for Swift concurrency in JavaScript environment.
// See: https://github.com/swiftlang/swift/pull/80266
// See: https://forums.swift.org/t/pitch-2-custom-main-and-global-executors/78437

#if compiler(>=6.4) || (swift(>=6.3) && arch(wasm32))
@_spi(ExperimentalCustomExecutors) @_spi(ExperimentalScheduling) import _Concurrency
#else
import _Concurrency
#endif  // #if compiler(>=6.4) || (swift(>=6.3) && arch(wasm32))
import _CJavaScriptEventLoop
import _CJavaScriptKit

#if compiler(>=6.4) || (swift(>=6.3) && arch(wasm32))

// MARK: - MainExecutor Implementation
// MainExecutor is used by the main actor to execute tasks on the main thread
@available(macOS 9999, iOS 9999, watchOS 9999, tvOS 9999, visionOS 9999, *)
@_spi(ExperimentalCustomExecutors)
extension JavaScriptEventLoop: MainExecutor {
    public func run() throws {
        // This method is called from `swift_task_asyncMainDrainQueueImpl`.
        // https://github.com/swiftlang/swift/blob/swift-DEVELOPMENT-SNAPSHOT-2025-04-12-a/stdlib/public/Concurrency/ExecutorImpl.swift#L28
        // Yield control to the JavaScript event loop to skip the `exit(0)`
        // call by `swift_task_asyncMainDrainQueueImpl`.
        swjs_unsafe_event_loop_yield()
    }
    public func stop() {}
}

@available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
extension JavaScriptEventLoop: TaskExecutor {}

@available(macOS 9999, iOS 9999, watchOS 9999, tvOS 9999, visionOS 9999, *)
@_spi(ExperimentalCustomExecutors)
extension JavaScriptEventLoop: SchedulingExecutor {
    public func enqueue<C: Clock>(
        _ job: consuming ExecutorJob,
        after delay: C.Duration,
        tolerance: C.Duration?,
        clock: C
    ) {
        #if $Embedded
        // ContinuousClock and SuspendingClock are unavailable in Embedded Swift,
        // but Swift.Duration is, and every standard clock uses it.
        guard let duration = delay as? Duration else {
            fatalError("Unsupported clock type; only Duration-based clocks are supported in Embedded Swift")
        }
        #else
        let duration: Duration
        if let _ = clock as? ContinuousClock {
            duration = delay as! ContinuousClock.Duration
        } else if let _ = clock as? SuspendingClock {
            duration = delay as! SuspendingClock.Duration
        } else {
            fatalError("Unsupported clock type; only ContinuousClock and SuspendingClock are supported")
        }
        #endif
        let milliseconds = Self.delayInMilliseconds(from: duration)
        self.enqueue(
            UnownedJob(job),
            withDelay: milliseconds
        )
    }

    private static func delayInMilliseconds(from swiftDuration: Duration) -> Double {
        let (seconds, attoseconds) = swiftDuration.components
        return Double(seconds) * 1_000 + (Double(attoseconds) / 1_000_000_000_000_000)
    }
}

// MARK: - ExecutorFactory Implementation
@available(macOS 9999, iOS 9999, watchOS 9999, tvOS 9999, visionOS 9999, *)
@_spi(ExperimentalCustomExecutors)
extension JavaScriptEventLoop: ExecutorFactory {
    // Forward all operations to the current thread's JavaScriptEventLoop instance
    final class CurrentThread: TaskExecutor, SchedulingExecutor, MainExecutor, SerialExecutor {
        func checkIsolated() {}

        func enqueue(_ job: consuming ExecutorJob) {
            JavaScriptEventLoop.shared.enqueue(job)
        }

        func enqueue<C: Clock>(
            _ job: consuming ExecutorJob,
            after delay: C.Duration,
            tolerance: C.Duration?,
            clock: C
        ) {
            JavaScriptEventLoop.shared.enqueue(
                job,
                after: delay,
                tolerance: tolerance,
                clock: clock
            )
        }
        func run() throws {
            try JavaScriptEventLoop.shared.run()
        }
        func stop() {
            JavaScriptEventLoop.shared.stop()
        }
    }

    #if $Embedded
    // Not a `static let`: an optimized Embedded build turns that into a statically initialized object in
    // this module, while a module that inlines `mainExecutor` initializes the global lazily, with an object
    // of its own. The main actor would then get a different executor from the one the hook compares against.
    private nonisolated(unsafe) static var mainCurrentThread: CurrentThread?

    /// Embedded Swift's runtime counts only the generic executor as the main executor. Without the hook,
    /// main actor code fails its isolation check both when JavaScript calls it outside any task and when
    /// its job runs on the event loop, whose executor differs from the main actor's.
    private static func installIsMainExecutorHook() {
        typealias Original = @convention(thin) (UnownedSerialExecutor) -> Bool
        typealias Hook = @convention(thin) (UnownedSerialExecutor, Original) -> Bool
        let hook: Hook = { executor, original in
            // The executor's object is the first word of the runtime's `SerialExecutorRef`.
            let executorObject = unsafeBitCast(executor, to: (UnsafeMutableRawPointer?, UInt).self).0
            return executorObject
                == JavaScriptEventLoop.mainCurrentThread.map { Unmanaged.passUnretained($0).toOpaque() }
                || executorObject == Unmanaged.passUnretained(JavaScriptEventLoop.shared).toOpaque()
                || original(executor)
        }
        swift_task_isMainExecutor_hook = unsafeBitCast(hook, to: UnsafeMutableRawPointer?.self)
    }

    public static var mainExecutor: any MainExecutor {
        if let mainCurrentThread {
            return mainCurrentThread
        }
        let executor = CurrentThread()
        mainCurrentThread = executor
        installIsMainExecutorHook()
        return executor
    }
    #else
    public static var mainExecutor: any MainExecutor {
        CurrentThread()
    }
    #endif

    public static var defaultExecutor: any TaskExecutor {
        CurrentThread()
    }
}

#endif  // #if compiler(>=6.4) || (swift(>=6.3) && arch(wasm32))

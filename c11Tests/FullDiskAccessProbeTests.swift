import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

/// Behavioral unit tests for `FullDiskAccessProbe`. These exercise the timer,
/// backoff, and lifecycle observable through the public API; the static
/// `readsTCCDb()` is smoke-checked since its return value depends on whether
/// the host running the tests already has FDA granted.
final class FullDiskAccessProbeTests: XCTestCase {

    /// Lock-guarded counter for cross-thread tallying. Probe callbacks may
    /// run on the probe's private background queue, while assertions run on
    /// the test thread; `NSLock` keeps the read/write sides honest without
    /// pulling in any actor machinery.
    private final class Counter {
        private let lock = NSLock()
        private var _value: Int = 0
        var value: Int {
            lock.lock(); defer { lock.unlock() }
            return _value
        }
        func increment() {
            lock.lock(); defer { lock.unlock() }
            _value += 1
        }
    }

    // 1. Granted callback fires exactly once when probe returns true.
    func testProbeInvokesGrantedCallbackOnceWhenProbeReturnsTrue() {
        let counter = Counter()
        let granted = expectation(description: "onGranted invoked")
        let probe = FullDiskAccessProbe(
            probe: { true },
            schedule: [0.02],
            onGranted: {
                counter.increment()
                granted.fulfill()
            }
        )
        probe.start()
        wait(for: [granted], timeout: 10.0)
        XCTAssertEqual(counter.value, 1, "Granted should fire exactly once")
    }

    // 2. Granted is not invoked when the probe never returns true.
    func testProbeDoesNotInvokeGrantedWhenProbeReturnsFalse() {
        let counter = Counter()
        let probed = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "fda-probe-test")
        let probe = FullDiskAccessProbe(
            probe: { probed.signal(); return false },
            schedule: [0.02, 0.02, 0.02],
            queue: queue,
            onGranted: { counter.increment() }
        )
        probe.start()
        for attempt in 1...3 {
            XCTAssertEqual(probed.wait(timeout: .now() + 10), .success, "probe attempt \(attempt) runs")
        }
        probe.stop()
        // A grant is posted to main from the probe's queue, so once the queue
        // has drained, a main block queued now runs after any grant.
        queue.sync {}
        let drained = expectation(description: "main drained after the probe attempts")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 10.0)
        XCTAssertEqual(counter.value, 0)
    }

    // 3. stop() cancels a pending tick before it fires.
    func testProbeStopCancelsPendingTick() {
        let probeCount = Counter()
        let granted = Counter()
        let scheduled = Counter()
        let queue = DispatchQueue(label: "fda-probe-test")
        // stop() is queued behind start() before the tick's timer exists, so
        // the tick is always still pending when stop runs. A 0.05 s tick
        // against the 0.8 s wait leaves a wide margin for an uncancelled tick
        // to show itself on a loaded host.
        let probe = FullDiskAccessProbe(
            probe: { probeCount.increment(); return false },
            schedule: [0.05],
            queue: queue,
            onScheduled: { _ in scheduled.increment() },
            onGranted: { granted.increment() }
        )
        probe.start()
        probe.stop()
        Thread.sleep(forTimeInterval: 0.8)
        queue.sync {}
        XCTAssertEqual(scheduled.value, 1, "start scheduled the tick that stop cancels")
        XCTAssertEqual(probeCount.value, 0, "No probe should run after immediate stop")
        XCTAssertEqual(granted.value, 0)
    }

    // 4. stop() is safe to call multiple times.
    func testProbeStopIsIdempotent() {
        let probe = FullDiskAccessProbe(
            probe: { false },
            schedule: [10.0],
            onGranted: { }
        )
        probe.start()
        probe.stop()
        probe.stop()
        probe.stop()
        // Smoke: no crash. Brief sleep lets queued operations drain so
        // the probe isn't deallocated mid-flight.
        Thread.sleep(forTimeInterval: 0.05)
    }

    // 6. kick() runs an extra probe attempt without resetting backoff.
    func testProbeKickRunsExtraAttemptOutOfBand() {
        // schedule[0]=0.05 ensures the initial scheduled tick fires fast;
        // schedule[1]=3600 keeps the next scheduled tick out of the test
        // window. The kick is the only additional probe attempt. The test
        // owns the probe's serial queue: `queue.sync {}` returns only after
        // every block queued before it (the tick, the kick) has run.
        let counter = Counter()
        let probed = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "fda-probe-test")
        var delays: [TimeInterval] = []
        let probe = FullDiskAccessProbe(
            probe: { counter.increment(); probed.signal(); return false },
            schedule: [0.05, 3600],
            queue: queue,
            onScheduled: { delays.append($0) },
            onGranted: { }
        )
        probe.start()
        XCTAssertEqual(probed.wait(timeout: .now() + 10), .success, "initial scheduled tick fires")
        queue.sync {}                        // the tick has scheduled the next one
        probe.kick()                         // out-of-band extra attempt
        queue.sync {}                        // the kick's attempt has run
        XCTAssertEqual(counter.value, 2,
            "Expected initial scheduled tick + kick = 2 probe attempts"
        )
        XCTAssertEqual(queue.sync { delays }, [0.05, 3600],
            "the kick schedules no tick of its own and leaves the pending one")
        probe.stop()
        queue.sync {}
    }

    // 7. nextDelay produces the expected backoff sequence with last-repeat.
    func testBackoffScheduleProducesExpectedDelays() {
        let schedule: [TimeInterval] = [0.5, 1, 2, 4, 8, 10]
        var observed: [TimeInterval] = []
        for index in 0..<7 {
            observed.append(
                FullDiskAccessProbe.nextDelay(forAttempt: index, schedule: schedule)
            )
        }
        XCTAssertEqual(observed, [0.5, 1, 2, 4, 8, 10, 10])
    }

    // 8. readsTCCDb is a guarded boolean — never crashes regardless of FDA state.
    func testTCCDbProbeReturnsBoolWithoutCrashing() {
        _ = FullDiskAccessProbe.readsTCCDb()
        // No crash = pass; we don't assert the value (host may or may not have FDA).
    }
}

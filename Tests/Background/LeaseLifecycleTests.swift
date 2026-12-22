import Dispatch
import Foundation

// One claim is given back exactly once, in every order of the events.

/// A request whose grant and expiration the test decides.
private final class Request: @unchecked Sendable {
    let ends = Shared(0), expirations = Shared(0), requests = Shared(0)
    let expired = Shared<(@Sendable () -> Void)?>(nil)
    var lease: RecoveryExecutionLease?

    init(grants: Bool = true, during: @escaping @Sendable (Request) -> Void = { _ in },
         atEnd: @escaping @Sendable (Request) -> Void = { _ in }) {
        lease = RecoveryExecutionLease(provider: { [weak self] expired in
            guard let self else { return nil }
            requests.use { $0 += 1 }
            self.expired.use { $0 = expired }
            during(self)
            guard grants else { return nil }
            return { self.ends.use { $0 += 1 }; atEnd(self) }
        }, expired: { [expirations] in expirations.use { $0 += 1 } })
    }
    func expire() { expired.use { $0 }?() }
    func expect(ends: Int, expirations: Int, _ marker: String) {
        check(self.ends.use { $0 } == ends && self.expirations.use { $0 } == expirations, marker,
              "\(self.ends.use { $0 }) ends, \(self.expirations.use { $0 }) expirations")
    }
}

/// Runs work while the main thread stays occupied by this wait.
@MainActor private func whileMainIsBusy(_ marker: String, _ body: @escaping @Sendable () -> Void) {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { body(); done.signal() }
    check(done.wait(timeout: .now() + 10) == .success, marker)
}

private let time = ExecutionTimeSim.shared
private let app = "/private/var/containers/Bundle/Application/A/Socks5.app/Socks5"
private let container = "/private/var/containers/Bundle/Application/B/LiveContainer.app"

let leaseCases: [String: AudioCase] = [
    "orders": {
        let finished = Request()
        finished.lease!.start()
        finished.expect(ends: 0, expirations: 0, "CLAIM_ENDED_EARLY")
        check(finished.lease!.finish() && !finished.lease!.finish(), "END_REPORTED_TWICE")
        finished.expire()
        finished.expect(ends: 1, expirations: 0, "END_THEN_EXPIRATION")

        let expired = Request()
        expired.lease!.start()
        expired.expire()
        expired.expire()
        expired.lease!.finish()
        expired.expect(ends: 1, expirations: 1, "EXPIRATION_THEN_END")

        let expiredDuringEnd = Request(atEnd: { $0.expire(); $0.lease?.finish() })
        expiredDuringEnd.lease!.start()
        expiredDuringEnd.lease!.finish()
        expiredDuringEnd.expect(ends: 1, expirations: 0, "EXPIRATION_DURING_THE_END")

        let expiredDuringRequest = Request(during: { $0.expire() })
        expiredDuringRequest.lease!.start()
        expiredDuringRequest.expect(ends: 1, expirations: 1, "EXPIRATION_BEFORE_THE_REQUEST_RETURNED")

        let finishedDuringRequest = Request(during: { $0.lease!.finish() })
        finishedDuringRequest.lease!.start()
        finishedDuringRequest.expect(ends: 1, expirations: 0, "END_BEFORE_THE_REQUEST_RETURNED")

        let refused = Request(grants: false)
        refused.lease!.start()
        refused.lease!.finish()
        refused.expect(ends: 0, expirations: 0, "REFUSED_CLAIM_WAS_ENDED")

        let unused = Request()
        unused.lease!.finish()
        unused.lease!.start()
        check(unused.requests.use { $0 } == 0, "REQUEST_AFTER_THE_END")

        let released = Request()
        released.lease!.start()
        released.lease = nil
        released.expect(ends: 1, expirations: 0, "RELEASED_CLAIM_KEPT")
        released.expire()
        released.expect(ends: 1, expirations: 0, "OLD_EXPIRATION_ENDED_AGAIN")
    },
    "race": {
        for _ in 0..<200 {
            let request = Request()
            request.lease!.start()
            DispatchQueue.concurrentPerform(iterations: 16) { index in
                if index % 2 == 0 { request.lease!.finish() } else { request.expire() }
            }
            check(request.ends.use { $0 } == 1 && request.expirations.use { $0 } <= 1, "RACE_ENDED_THE_CLAIM_TWICE")
        }
    },
    "background-task": {
        let provider = RecoveryExecutionLease.platformProvider()
        // Request and end need no main thread.
        whileMainIsBusy("CLAIM_WAITED_FOR_MAIN") {
            let lease = RecoveryExecutionLease(provider: provider)
            lease.start()
            check(time.use { $0.tasks.count == 1 && $0.begun[0].name == "Loop sound recovery" }, "NO_NAMED_BACKGROUND_TASK")
            lease.finish()
            check(time.use { $0.tasks.isEmpty && $0.ended.count == 1 }, "END_LEFT_THE_CALLING_THREAD")
        }
        // The system expects the end before its handler returns.
        let expired = Shared(0)
        let lease = RecoveryExecutionLease(provider: provider, expired: { expired.use { $0 += 1 } })
        lease.start()
        time.expireTasks()
        check(time.use { $0.tasks.isEmpty && $0.ended.last!.inHandler && $0.ended.last!.main }, "EXPIRED_TASK_NOT_ENDED_IN_ITS_HANDLER")
        lease.finish()
        // It may expire before its identifier is known.
        time.use { $0.expiresFirst = true }
        let early = RecoveryExecutionLease(provider: provider, expired: { expired.use { $0 += 1 } })
        let started = Shared(false)
        DispatchQueue.global().async { early.start(); started.use { $0 = true } }
        await until("REQUEST_DID_NOT_RETURN") { started.use { $0 } }
        time.use { $0.expiresFirst = false }
        check(time.use { $0.tasks.isEmpty } && expired.use { $0 } == 2, "EARLY_EXPIRED_TASK_KEPT")
        early.finish()
        time.use { $0.refuses = true }
        let refused = RecoveryExecutionLease(provider: provider)
        refused.start()
        refused.finish()
        check(time.use { $0.begun.count == 4 && $0.ended.count == 3 && $0.wrongEnds == 0 && $0.activitiesBegun == 0 }, "TASKS_NOT_BALANCED")
    },
    "expiring-activity": {
        loadedImage = container + "/PlugIns/LiveProcess.appex/LiveProcess"
        let provider = RecoveryExecutionLease.platformProvider()
        let expired = Shared(0)
        func lease() -> RecoveryExecutionLease { RecoveryExecutionLease(provider: provider, expired: { expired.use { $0 += 1 } }) }
        let first = lease()
        first.start()
        await until("NO_ACTIVITY") { time.use { $0.activities.count == 1 } }
        await pause(0.05)
        check(time.use { $0.activitiesReturned } == 0, "ACTIVITY_RETURNED_DURING_THE_RECOVERY")
        first.finish()
        await until("ACTIVITY_KEPT_AFTER_THE_END") { time.use { $0.activitiesReturned } == 1 }
        // The system calls the block again with true and waits for the first call.
        let second = lease()
        second.start()
        await until("NO_ACTIVITY") { time.use { $0.activities.count == 1 } }
        time.expireActivities()
        await until("ACTIVITY_KEPT_AFTER_EXPIRATION") { time.use { $0.activitiesReturned } == 2 }
        second.finish()
        check(expired.use { $0 } == 1, "EXPIRATION_NOT_REPORTED_ONCE")
        // The block may start only after the claim has ended.
        time.use { $0.hold = true }
        let late = lease()
        late.start()
        await until("NO_ACTIVITY") { time.use { $0.held } }
        late.finish()
        time.release.signal()
        await until("LATE_ACTIVITY_WAITS_FOREVER") { time.use { $0.activitiesReturned } == 3 }
        // Without execution time the only call says true.
        time.use { $0.refuses = true }
        let refused = lease()
        refused.start()
        await until("REFUSAL_NOT_REPORTED") { expired.use { $0 } == 2 }
        refused.finish()
        check(time.use { $0.begun.isEmpty && $0.activitiesBegun == 4 && $0.activities.isEmpty }, "EXTENSION_USED_A_BACKGROUND_TASK")
    },
    "process-kind": {
        // What a guest is told about its bundle does not matter, only the real executable does.
        let kinds: [(image: String?, isExtension: Bool)] = [
            (app, false), (container + "/LiveContainer", false), (nil, false),
            (container + "/PlugIns/LiveProcess.appex/LiveProcess", true),
            ("/private/var/containers/Bundle/Application/A/My.appex.tools/Socks5.app/Socks5", false)
        ]
        for (image, isExtension) in kinds {
            loadedImage = image
            let before = time.use { ($0.begun.count, $0.activitiesBegun) }
            let lease = RecoveryExecutionLease(provider: RecoveryExecutionLease.platformProvider())
            lease.start()
            let after = time.use { ($0.begun.count, $0.activitiesBegun) }
            check(after.0 - before.0 == (isExtension ? 0 : 1) && after.1 - before.1 == (isExtension ? 1 : 0),
                  "WRONG_PROTECTION_FOR_THE_PROCESS", image ?? "none")
            lease.finish()
        }
    }
]

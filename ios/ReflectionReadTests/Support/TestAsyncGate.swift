import Foundation

actor TestAsyncGate {
    private var started = false
    private var resumed = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumeWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if resumed { return }
        await withCheckedContinuation { resumeWaiters.append($0) }
    }

    func open() {
        resume()
    }

    func signalStartedAndWaitToResume() async {
        markStarted()
        await wait()
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func resume() {
        resumed = true
        let pending = resumeWaiters
        resumeWaiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    private func markStarted() {
        started = true
        let pending = startedWaiters
        startedWaiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

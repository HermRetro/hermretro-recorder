import Foundation

// A failed open and a normal shutdown must both settle before the launcher
// exhausts its five-second grace. Never emit a confirmed release on timeout.
func boundedTeardown(_ done: @escaping () -> Void) -> () -> Void {
    let deadline = DispatchWorkItem { exit(1) }
    DispatchQueue.global().asyncAfter(deadline: .now() + 4.5, execute: deadline)
    return {
        deadline.cancel()
        done()
    }
}

// All transitions run on the protocol queue. Multiple shutdown callers join
// the same release and late callbacks from a retired stream have no effect.
final class Connection {
    let selection: Selection
    let feed: Feed
    var preview: Preview { feed.preview }
    private let stream: Stream
    private var opening: ((Failure?) -> Void)?
    private var waiters: [() -> Void] = []
    private var released = false
    private let watchdog = DispatchSource.makeTimerSource(queue: .main)
    var failed: ((Failure) -> Void)?
    var stopping: Bool { released || !waiters.isEmpty }

    init(selection: Selection, stream: Stream, preview: Preview) {
        self.selection = selection
        self.stream = stream
        feed = Feed(preview)
    }

    func open(_ completion: @escaping (Failure?) -> Void) {
        opening = completion
        preview.onFirst = { [weak self] in self?.checkReady() }
        feed.firstAudio = { [weak self] in self?.checkReady() }
        preview.onFailure = { [weak self] in self?.interrupt($0) }
        watchdog.setEventHandler { [weak self] in self?.checkHealth() }
        watchdog.schedule(deadline: .now() + 1, repeating: .seconds(1))
        watchdog.activate()
        stream.start(selection: selection, feed: feed) { [weak self] in self?.interrupt($0) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.opening != nil else { return }
            let media = self.preview.latest == nil ? "video" : "USB audio"
            self.interrupt(Failure("NO_SAMPLES", "The selected Chromatic \(media) did not start."))
        }
    }

    private func checkReady() {
        guard !stopping, preview.latest != nil, selection.audio == nil || feed.snapshot.format != nil else { return }
        let callback = opening
        opening = nil
        callback?(nil)
    }

    private func checkHealth() {
        guard opening == nil, !stopping else { return }
        let stats = feed.snapshot
        let now = feed.healthTime(uptime())
        if now - (stats.video ?? 0) > 2500 || (selection.audio != nil && now - (stats.audio ?? 0) > 2500) {
            interrupt(Failure("STALLED", "A selected Chromatic input stopped sending samples."))
        }
    }

    func interrupt(_ problem: Failure) {
        guard !stopping else { return }
        if let opening {
            stop(boundedTeardown { opening(problem) })
        } else {
            failed?(problem)
        }
    }

    func stop(_ done: @escaping () -> Void) {
        if released { return done() }
        opening = nil
        waiters.append(done)
        guard waiters.count == 1 else { return }
        watchdog.cancel()
        let drain = DispatchGroup()
        drain.enter()
        preview.stop { drain.leave() }
        drain.enter()
        stream.stop { drain.leave() }
        drain.notify(queue: .main) {
            self.released = true
            let callbacks = self.waiters
            self.waiters = []
            for callback in callbacks { callback() }
        }
    }
}

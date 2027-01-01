import Photos
import UIKit

/// Loads the pictures of tiles and screens. Everybody who wants the same picture shares one job; a job nobody waits
/// for any more is cancelled.
///
/// Runs on its own queues, not in Swift tasks: those share a handful of threads with analysis and backup, and a
/// blocked one left the grid grey. Every job ends – PhotoKit gives no callback for some cancelled requests, or for
/// requests under way when iOS suspended the app – by a time limit, and all of them start afresh when the app returns
/// from the background.
final class ImageLoader: @unchecked Sendable {
    static let shared = ImageLoader()
    /// `final` false: a small version to show meanwhile. The last call has `final` true (nil = could not be loaded).
    typealias Handler = @MainActor (_ image: UIImage?, _ final: Bool) -> Void

    /// Someone waiting for a picture.
    final class Ticket: @unchecked Sendable {
        fileprivate let key: String
        fileprivate let number: Int
        fileprivate init(key: String, number: Int) { self.key = key; self.number = number }
        func cancel() { ImageLoader.shared.cancel(self) }
    }

    private final class Job: @unchecked Sendable {
        let id: String, size: ImmichClient.Size, key: String
        var waiters: [Int: Handler] = [:]
        /// Raised with every new start; answers of an earlier one are ignored.
        var run = 0
        var retried = false
        var urgent: Bool
        var request: PHImageRequestID?
        var task: Task<Void, Never>?
        var soft: UIImage?
        /// Its work on the picture, to hurry it up when somebody looks after all
        weak var step: Operation?
        /// Loaded ahead: nobody waits for it yet
        var ahead = false
        /// Waits for the list of stored previews to be read (first moments after launch)
        var patience = 40
        init(id: String, size: ImmichClient.Size, key: String, urgent: Bool) {
            self.id = id; self.size = size; self.key = key; self.urgent = urgent
        }
    }

    private let lock = NSLock()
    private var jobs: [String: Job] = [:]
    private var pending: [Job] = []
    private var draining = false
    private var counter = 0
    private var manager = PHCachingImageManager()
    private var leftAt: Date?
    private let issue = DispatchQueue(label: "tiles.issue", qos: .userInteractive)
    private let stopping = DispatchQueue(label: "tiles.stop", qos: .utility)
    private let decode: OperationQueue = {
        let q = OperationQueue(); q.name = "tiles.decode"; q.maxConcurrentOperationCount = 4; q.qualityOfService = .userInteractive
        return q
    }()
    private let disk: OperationQueue = {
        let q = OperationQueue(); q.name = "tiles.disk"; q.maxConcurrentOperationCount = 3; q.qualityOfService = .userInteractive
        return q
    }()

    /// Pictures nobody looks at yet (loaded ahead): few at a time, and iOS may use the saving cores for them.
    private static func quiet(_ name: String) -> OperationQueue {
        let q = OperationQueue(); q.name = name; q.maxConcurrentOperationCount = 2; q.qualityOfService = .utility
        return q
    }
    private let decodeAhead = ImageLoader.quiet("tiles.decode.ahead")
    private let diskAhead = ImageLoader.quiet("tiles.disk.ahead")
    private func enqueue(_ op: Operation, for j: Job, _ now: OperationQueue, _ later: OperationQueue) {
        let (urgent, ahead) = lock.withLock { j.step = op; return (j.urgent, j.ahead) }
        op.qualityOfService = ahead ? .utility : .userInteractive
        op.queuePriority = urgent ? .high : .normal
        (ahead ? later : now).addOperation(op)
    }

    init() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.lock.withLock { self?.leftAt = Date() }
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self, self.lock.withLock({ () -> Bool in defer { self.leftAt = nil }; return self.leftAt != nil }) else { return }
            self.restartAll()
        }
        // after restartAll (observers are called in the order they were added): tiles that had given up ask again
        for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification,
                     Notification.Name("DrimeNetworkRestored")] {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                NotificationCenter.default.post(name: .retryPictures, object: nil)
            }
        }
    }

    // MARK: Asking

    @discardableResult
    func load(_ id: String, _ size: ImmichClient.Size, urgent: Bool = true, ahead: Bool = false, _ handler: @escaping Handler) -> Ticket {
        let key = "\(id)-\(size.rawValue)"
        var start = false
        var soft: UIImage?
        let ticket: Ticket = lock.withLock {
            counter += 1
            if let j = jobs[key] {
                j.waiters[counter] = handler
                j.urgent = j.urgent || urgent
                if j.ahead, !ahead {
                    j.ahead = false
                    j.step?.qualityOfService = .userInteractive; j.step?.queuePriority = .veryHigh
                }
                soft = j.soft
            } else {
                let j = Job(id: id, size: size, key: key, urgent: urgent)
                j.ahead = ahead
                j.waiters[counter] = handler
                jobs[key] = j
                pending.append(j)
                start = !draining
                draining = true
            }
            return Ticket(key: key, number: counter)
        }
        if let soft { DispatchQueue.main.async { handler(soft, false) } }
        if start { issue.async { self.drain() } }
        return ticket
    }

    private func cancel(_ t: Ticket) {
        let stop = lock.withLock { () -> (() -> Void)? in
            guard let j = jobs[t.key], j.waiters.removeValue(forKey: t.number) != nil, j.waiters.isEmpty else { return nil }
            jobs[t.key] = nil
            return halt(j)
        }
        stop?()
    }

    /// Ends what a job has under way (call with `lock` held; run the result without it).
    private func halt(_ j: Job) -> () -> Void {
        j.run += 1
        let request = j.request, task = j.task, manager = self.manager
        j.request = nil; j.task = nil
        return {
            if let request { manager.cancelImageRequest(request) }
            task?.cancel()
        }
    }

    /// The picture changed (edit) while it was being loaded.
    func restart(_ id: String) {
        MediaSource.shared.forgetAsset(id)
        restart { $0.id == id }
    }
    /// Back from the background: whatever was asked for before may never be answered. The waiters stay.
    private func restartAll() {
        lock.withLock { pending.removeAll() }
        restart { _ in true }
        lock.withLock { manager = PHCachingImageManager() }
    }
    private func restart(where match: (Job) -> Bool) {
        var stops: [() -> Void] = []
        var start = false
        lock.withLock {
            let hit = jobs.values.filter(match)
            guard !hit.isEmpty else { return }
            for j in hit {
                stops.append(halt(j)); j.soft = nil; j.retried = false
                if !pending.contains(where: { $0 === j }) { pending.append(j) }
            }
            start = !draining
            draining = true
        }
        // Not here: this runs on the main thread when the app comes back, and cancelling waits for Photos, which may be stuck
        // itself at that moment. On a queue of its own, so the new requests do not wait either.
        if !stops.isEmpty { stopping.async { stops.forEach { $0() } } }
        if start { issue.async { self.drain() } }
    }

    // MARK: Working

    private func current(_ j: Job, _ run: Int) -> Bool { jobs[j.key] === j && j.run == run }     // with `lock` held

    /// Takes everything asked for since the last time, newest and visible first, with one Photos lookup for all.
    private func drain() {
        while true {
            let batch: [(Job, Int)] = lock.withLock {
                let live = pending.reversed().filter { jobs[$0.key] === $0 }
                pending.removeAll()
                if live.isEmpty { draining = false }
                return (live.filter(\.urgent) + live.filter { !$0.urgent }).map { ($0, $0.run) }
            }
            guard !batch.isEmpty else { return }
            let photos = MediaSource.shared.tileAssets(batch.map(\.0.id))
            for (j, run) in batch {
                if let a = photos[j.id] {
                    askPhotos(j, run, a, network: j.size != .thumbnail || MediaSource.shared.isShared(j.id))
                } else {
                    readStored(j, run)
                }
            }
        }
    }

    private func askPhotos(_ j: Job, _ run: Int, _ a: PHAsset, network: Bool) {
        let o = PHImageRequestOptions()
        o.deliveryMode = .opportunistic          // small version first, then the sharp one
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = network
        let edge = MediaSource.pixels(j.size)
        let (go, manager) = lock.withLock { (current(j, run), self.manager) }
        guard go else { return }
        let request = manager.requestImage(for: a, targetSize: CGSize(width: edge, height: edge), contentMode: .aspectFill,
                                           options: o) { [weak self] img, info in
            let soft = info?[PHImageResultIsDegradedKey] as? Bool ?? false
            self?.answered(j, run, a, img, soft: soft, network: network)
        }
        let keep = lock.withLock { () -> Bool in
            guard current(j, run) else { return false }
            j.request = request
            return true
        }
        if !keep { manager.cancelImageRequest(request) }
        limit(j, run, seconds: network ? 45 : 6)
    }

    /// The next source is asked: the clock of the one before must not end it.
    private func again(_ j: Job, _ run: Int) -> Int? {
        lock.withLock {
            guard current(j, run) else { return nil }
            j.run += 1; j.request = nil
            return j.run
        }
    }

    private func answered(_ j: Job, _ run: Int, _ a: PHAsset, _ img: UIImage?, soft: Bool, network: Bool) {
        let state = lock.withLock { () -> (live: Bool, soft: UIImage?) in
            let live = current(j, run)
            if live, soft, let img { j.soft = img }
            return (live, j.soft)
        }
        guard state.live else { return }
        if let img {
            let op = BlockOperation { [self] in
                guard lock.withLock({ current(j, run) }) else { return }
                let ready = img.preparingForDisplay() ?? img
                if soft { deliverSoft(j, run, ready) } else { finish(j, run, ready) }
            }
            enqueue(op, for: j, decode, decodeAhead)
        } else if soft {
            return                                                   // the sharp one is still to come
        } else if !network, j.size == .thumbnail {
            // nothing usable on the iPhone (iCloud Photos keeps only the tiniest version): ask iCloud
            guard let run = again(j, run) else { return }
            issue.async { self.askPhotos(j, run, a, network: true) }
        } else if MediaSource.shared.item(j.id)?.isLocal != false {
            finish(j, run, j.size == .thumbnail ? state.soft : nil)
        } else {
            guard let run = again(j, run) else { return }
            ask(j, run)                                              // a freed item whose copy is not readable: preview or Drime
        }
    }

    /// Items without a picture in Photos: the preview stored on the iPhone, else Drime.
    private func readStored(_ j: Job, _ run: Int) {
        guard MediaSource.shared.item(j.id) != nil else { ask(j, run); return }     // catalog not built yet
        guard OfflineStore.shared.ready || j.patience <= 0 else {
            j.patience -= 1
            issue.asyncAfter(deadline: .now() + 0.05) { [self] in
                if lock.withLock({ current(j, run) }) { readStored(j, run) }
            }
            return
        }
        let op = BlockOperation { [self] in
            guard lock.withLock({ current(j, run) }) else { return }
            let edge = MediaSource.pixels(j.size)
            var data: Data?
            if j.size == .thumbnail { data = OfflineStore.shared.data(.thumbnail, j.id) }
            if data == nil { data = OfflineStore.shared.data(.preview, j.id) }
            if let data, let img = MediaSource.downscale(data, edge: edge) { finish(j, run, img) } else {
                // the small one that is here shows until the large one has come
                if j.size != .thumbnail, let small = OfflineStore.shared.data(.thumbnail, j.id),
                   let img = MediaSource.downscale(small, edge: MediaSource.pixels(.thumbnail)) { deliverSoft(j, run, img) }
                ask(j, run)
            }
        }
        enqueue(op, for: j, disk, diskAhead)
    }

    /// Everything else (waits for the catalog, iCloud, Drime).
    private func ask(_ j: Job, _ run: Int) {
        lock.withLock {
            guard current(j, run) else { return }
            j.task = Task.detached(priority: j.ahead ? .utility : .userInitiated) { [self] in
                let img = await MediaSource.shared.image(j.id, j.size)
                if !Task.isCancelled { finish(j, run, img) }
            }
        }
        limit(j, run, seconds: 75)
    }

    /// No answer in time: once more from the start, then give up (the tile asks again later).
    private func limit(_ j: Job, _ run: Int, seconds: Double) {
        issue.asyncAfter(deadline: .now() + seconds) { [weak self, weak j] in
            guard let self, let j else { return }
            var stop: (() -> Void)?, giveUp: Int?
            let drainNow = self.lock.withLock { () -> Bool in
                guard self.current(j, run) else { return false }
                stop = self.halt(j)                          // ends this run: what still comes of it is ignored
                guard !j.retried else { giveUp = j.run; return false }
                j.retried = true
                self.pending.append(j)
                defer { self.draining = true }
                return !self.draining
            }
            stop?()
            if drainNow { self.drain() }
            if let giveUp { self.finish(j, giveUp, nil) }
        }
    }

    // MARK: Answering

    private func deliverSoft(_ j: Job, _ run: Int, _ img: UIImage) {
        let waiters = lock.withLock { current(j, run) ? Array(j.waiters.values) : [] }
        guard !waiters.isEmpty else { return }
        DispatchQueue.main.async { for w in waiters { w(img, false) } }
    }

    private func finish(_ j: Job, _ run: Int, _ img: UIImage?) {
        let waiters = lock.withLock { () -> [Handler]? in
            guard current(j, run) else { return nil }
            jobs[j.key] = nil
            j.run += 1
            return Array(j.waiters.values)
        }
        guard let waiters else { return }
        if let img {
            ImageCache.shared.set(j.key, img)
            if j.size == .thumbnail { MicroThumbs.shared.learn(j.id, from: img) }
        }
        DispatchQueue.main.async { for w in waiters { w(img, true) } }
    }
}

extension Notification.Name {
    /// Pictures that could not be loaded may be available now (app back in front, connection restored).
    static let retryPictures = Notification.Name("retryPictures")
}

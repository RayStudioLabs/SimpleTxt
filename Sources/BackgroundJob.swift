import Foundation

// A dependent command (Save, Undo, Close, Quit) can finish an in-flight edit
// immediately without waiting for another turn of the main run loop. No worker
// may wait on the UI, and each result is consumed exactly once on the UI thread.
@MainActor
final class BackgroundJob<Output> {
    private final class Work: Operation, @unchecked Sendable {
        private let run: () -> Output
        private(set) var result: Output?

        init(_ run: @escaping () -> Output) { self.run = run }
        override func main() { result = autoreleasepool(invoking: run) }
    }

    private let work: Work
    private var completion: ((Output) -> Void)?
    private var waiting: [() -> Void] = []

    init(on queue: OperationQueue, run: @escaping () -> Output, completion: @escaping (Output) -> Void) {
        self.completion = completion
        work = Work(run)
        work.completionBlock = { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.finish() }
        }
        queue.addOperation(work)
    }

    func finish() {
        guard let completion else { return }
        self.completion = nil
        work.waitUntilFinished()
        if let result = work.result { completion(result) }
        let callbacks = waiting
        waiting.removeAll()
        callbacks.forEach { $0() }
    }

    func afterCommit(_ action: @escaping () -> Void) { waiting.append(action) }
}

enum DocumentQueues {
    static let reads: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    static let saves: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()

    // Committing a paste must never queue behind unrelated file opens.
    static let insertions: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()
}

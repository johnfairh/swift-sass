//
//  Concurrency+Extras.swift
//  DartSass
//
//  Licensed under MIT (https://github.com/johnfairh/swift-sass/blob/main/LICENSE
//

// MARK: Lock

import class Dispatch.DispatchSemaphore

/// Quick non-async lock
struct Lock {
    private let dsem: DispatchSemaphore

    init() {
        dsem = DispatchSemaphore(value: 1)
    }

    @discardableResult
    func locked<T>(_ call: () throws -> T) rethrows -> T {
        dsem.wait()
        defer { dsem.signal() }
        return try call()
    }
}

// MARK: ContinuationQueue

/// List of waiting tasks with defined/reentrant kicking order
actor ContinuationQueue {
    typealias Element = CheckedContinuation<Void, Never>
    private var waiting: [Element] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            waiting.append(continuation)
        }
    }

    func kick() {
        let kicked = waiting
        waiting = []
        kicked.forEach { $0.resume() }
    }
}

// MARK: TestSuspend

enum TestSuspendPoint {
    case initThunk
    case endOfInitializing
    case sendVersionRequest
    case childTermination
}

protocol TestSuspendHook: Sendable {
    func suspend(for point: TestSuspendPoint) async
}

nonisolated(unsafe) var TestSuspend: (any TestSuspendHook)?

// MARK: weird things probably meaning I don't understand something

func precondition(_ cond: Bool, _ msg: String = "") {
    Swift.precondition(cond, msg)
}

// MARK: OrderedAsyncWorkStream

actor OrderedAsyncWorkStream<InboundType: Sendable, OutboundType: Sendable> {
    typealias WorkFn = @Sendable (InboundType) async throws -> OutboundType
    typealias FullOutboundType = Result<OutboundType, any Error>

    private let workFn: WorkFn
    let outputStream: AsyncStream<FullOutboundType>
    private let outputStreamContinuation: AsyncStream<FullOutboundType>.Continuation

    private var nextIn: Int
    private var nextOut: Int

    private var outWaiting: [Int : FullOutboundType]

    init(workFn: @escaping WorkFn) {
        self.workFn = workFn
        (self.outputStream, self.outputStreamContinuation) = AsyncStream.makeStream()
        self.nextIn = 1
        self.nextOut = 1
        self.outWaiting = .init()
    }

    func send(item: InboundType) {
        let thisID = nextIn
        nextIn += 1
        Task.detached {
            let r = await Result {
                try await self.workFn(item)
            }
            await self.merge(item: r, id: thisID)
        }
    }

    private func merge(item: FullOutboundType, id: Int) {
        if nextOut == id {
            nextOut += 1
            outputStreamContinuation.yield(item)
            if !outWaiting.isEmpty {
                let copy = outWaiting
                outWaiting = .init()
                for kv in copy.sorted(by: { $0.key < $1.key }) {
                    merge(item: kv.value, id: kv.key)
                }
            }
        } else {
            outWaiting[id] = item
        }
    }
}

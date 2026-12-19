//
//  Work.swift
//  swift-sass
//
//  Licensed under MIT (https://github.com/johnfairh/swift-sass/blob/main/LICENSE
//
import Synchronization

// MARK: Work Sequence protocol

///
/// A full user-useful interaction with the compiler is called ``Work``.
///
/// Work starts with an ``OutboundMessage`` to the compiler -- our 'request' -- and ends with
/// a ``RawInboundMessage`` from the compiler -- its 'response'.  Between there can be any number of
/// ``RawInboundMessage`` -- its 'request' -> ``OutboundMessage`` -- our 'response' pairs.
///
/// If the compiler dies or gets upset then the sequence can be abandoned at any time.
///

/// This is the interface to work from the compiler -- all it can do is
/// be cancelled or receive (raw) messages.
protocol Work: Sendable {
    var compilationID: CompilationID { get }
    var debugPrefix: String { get }
    var isChecking: Bool { get }

    func receive(_ message: RawInboundMessage)
    func abandon(_ error: ProtocolError)
}

extension Work {
    func debug(_ msg: @autoclosure () -> String) {
        CompilerControl.debug("\(debugPrefix): \(msg())")
    }
}

// MARK: Request ID allocation

/// Each request we make has a unique ID.  Different requests that belong to the
/// same Work have different RequestIDs -- but they share a CompilationID, and
/// that CompilationID is the RequestID of the Work's first request.
enum RequestID {
    private static let _next = Atomic<UInt32>(4000) /* eyecatcher */
    static var next: UInt32 {
        _next.wrappingAdd(1, ordering: .relaxed).oldValue
    }
    // For tests
    static var peekNext: UInt32 {
        _next.load(ordering: .relaxed)
    }
}

// MARK: Work Message Queue

/// This is the object passed around the compiler to represent the request.
/// It has identity and implements a message queue for the work task
/// to read from.
struct WorkQueue: Work {
    let compilationID: CompilationID
    let debugPrefix: String
    let isChecking: Bool

    typealias WorkMessageStream = AsyncThrowingStream<RawInboundMessage, any Error>

    let queue: WorkMessageStream
    let continuation: WorkMessageStream.Continuation

    init(compilationID: CompilationID, debugPrefix: String, isChecking: Bool) {
        self.compilationID = compilationID
        self.debugPrefix = debugPrefix
        self.isChecking = isChecking
        (queue, continuation) = WorkMessageStream.makeStream()
    }

    func receive(_ message: RawInboundMessage) {
        continuation.yield(message)
    }

    func abandon(_ error: ProtocolError) {
        continuation.finish(throwing: error)
    }

    func pump<T>(with: (DecodedInboundMessage) async throws -> T?) async throws -> T {
        for try await rawMessage in queue {
            // The ProtoBuf decode happens on the next line
            let msg = try DecodedInboundMessage(rawMessage)
            if let finished = try await with(msg) {
                return finished
            }
        }
        debug("\(debugPrefix) msgloop task cancelled?")
        throw CancellationError()
        // XXX this is fun because the sass compiler will still reply to us.
        // XXX that will be an unknown compilation-ID and we will reset the compiler,
        // XXX which will actually be 'fine' because it will flush out the bad ref
        // XXX from that layer and everyone else will just restart! Hrm.
    }
}

protocol CompilerWorkService: Actor {
    func startWork(_ work: Work, message: OutboundMessage) async throws
    func send(for work: Work, message: OutboundMessage) async
    func stopWork(_ work: Work) async

    func reportProtocolError(for work: Work, error: ProtocolError) async
}

private func debug(_ msg: @autoclosure () -> String) {
    CompilerControl.debug(msg())
}

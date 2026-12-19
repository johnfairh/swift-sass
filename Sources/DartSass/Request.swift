//
//  Request.swift
//  swift-sass
//
//  Licensed under MIT (https://github.com/johnfairh/swift-sass/blob/main/LICENSE
//
import Synchronization

// MARK: Request protocol

typealias RequestMessage = ProtobufBytes

/// This is the interface to requests from the compiler -- all it can do is
/// be cancelled or receive (binary) messages.
protocol Request: Sendable {
    var compilationID: CompilationID { get }
    var debugPrefix: String { get }
    var isChecking: Bool { get }

    func receive(_ message: RawInboundMessage)
    func abandon(_ error: ProtocolError)
}

extension Request {
    func debug(_ msg: @autoclosure () -> String) {
        CompilerControl.debug("\(debugPrefix): \(msg())")
    }
}

// MARK: Request ID allocation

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

// MARK: Request Message Queue

/// This is the object passed around the compiler to represent the request.
/// It has identity and implements a message queue for the request task
/// to read from.
fileprivate struct RequestMessageQueue: Request {
    let compilationID: CompilationID
    let debugPrefix: String
    let isChecking: Bool

    typealias RequestMessageStream = AsyncThrowingStream<RawInboundMessage, any Error>

    let queue: RequestMessageStream
    let continuation: RequestMessageStream.Continuation

    init(compilationID: CompilationID, debugPrefix: String, isChecking: Bool) {
        self.compilationID = compilationID
        self.debugPrefix = debugPrefix
        self.isChecking = isChecking
        (queue, continuation) = RequestMessageStream.makeStream()
    }

    static func forVersion(requestID: UInt32) -> RequestMessageQueue {
        .init(compilationID: .version, debugPrefix: "VerID=\(requestID)", isChecking: true)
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

// MARK: Version Request

enum CompilerRequests {
    static func getVersions(compiler: CompilerClient) async throws -> Versions {
        let requestID = RequestID.next
        let messageQueue = RequestMessageQueue.forVersion(requestID: requestID)

        let versionRequest = OutboundMessage.versionRequest {
            $0.id = requestID
        }
        try await compiler.startSequence(for: messageQueue, message: versionRequest)
        defer { await compiler.stopSequence(for: messageQueue) }

        return try await messageQueue.pump { msg in
            switch msg.message.message {
            case .versionResponse(let rsp):
                return Versions(rsp)
            default:
                await compiler.reportProtocolError(for: messageQueue, error: ProtocolError("Unexpected response to Version-Req: \(msg)"))
                return nil
            }
        }
    }
}

protocol CompilerClient: Actor {
    func startSequence(for request: Request, message: OutboundMessage) async throws
    func send(for request: Request, message: OutboundMessage) async
    func stopSequence(for request: Request) async

    func reportProtocolError(for request: Request, error: ProtocolError) async
}

private func debug(_ msg: @autoclosure () -> String) {
    CompilerControl.debug(msg())
}

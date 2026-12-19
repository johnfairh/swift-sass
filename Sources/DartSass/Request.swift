//
//  Request.swift
//  swift-sass
//
//  Licensed under MIT (https://github.com/johnfairh/swift-sass/blob/main/LICENSE
//
import Synchronization

// MARK: Request protocol

typealias ProtobufBytes = Array<UInt8>

typealias RequestMessage = ProtobufBytes

typealias CompilationID = UInt32

/// This is the interface to requests from the compiler -- all it can do is
/// be cancelled or receive (binary) messages.
protocol Request: Sendable {
    var compilationID: CompilationID { get }
    var debugPrefix: String { get }
    var isChecking: Bool { get }

    func send(_ message: RequestMessage) // XXX this is a dumb name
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
    let compilationID: UInt32
    let debugPrefix: String
    let isChecking: Bool

    typealias RequestMessageStream = AsyncThrowingStream<RequestMessage, any Error>

    let queue: RequestMessageStream
    let continuation: RequestMessageStream.Continuation

    init(compilationID: UInt32, debugPrefix: String, isChecking: Bool) {
        self.compilationID = compilationID
        self.debugPrefix = debugPrefix
        self.isChecking = isChecking
        (queue, continuation) = RequestMessageStream.makeStream()
    }

    static func forVersion(requestID: UInt32) -> RequestMessageQueue {
        .init(compilationID: 0, debugPrefix: "VerID=\(requestID)", isChecking: true)
    }

    func send(_ message: RequestMessage) {
        continuation.yield(message)
    }

    func abandon(_ error: ProtocolError) {
        continuation.finish(throwing: error)
    }

    func pump<T>(with: (Sass_EmbeddedProtocol_OutboundMessage) async throws -> T?) async throws -> T {
        for try await message in queue {
            // The ProtoBuf decode happens on the next line - runs for each request
            // on its own task.
            let msg = try Sass_EmbeddedProtocol_OutboundMessage(serializedBytes: message)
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

        let versionRequest = Sass_EmbeddedProtocol_InboundMessage.VersionRequest.with {
            $0.id = requestID
        }
        try await compiler.startSequence(for: messageQueue, message: try versionRequest.serializedBytes())
        defer { await compiler.stopSequence(for: messageQueue) }

        return try await messageQueue.pump { msg in
            switch msg.message {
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
    func startSequence(for request: Request, message: ProtobufBytes) async throws
    func send(for request: Request, message: ProtobufBytes) async
    func stopSequence(for request: Request) async

    func reportProtocolError(for request: Request, error: ProtocolError) async
}

private func debug(_ msg: @autoclosure () -> String) {
    CompilerControl.debug(msg())
}

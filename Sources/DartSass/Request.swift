//
//  Request.swift
//  swift-sass
//
//  Licensed under MIT (https://github.com/johnfairh/swift-sass/blob/main/LICENSE
//
import Synchronization

typealias ProtobufBytes = Array<UInt8>

typealias RequestMessage = ProtobufBytes

protocol Request {
    nonisolated var compilationID: UInt32 { get }
    nonisolated var debugPrefix: String { get }

    nonisolated func send(_ message: RequestMessage)
    nonisolated func abandon(_ error: ProtocolError)
}

// MARK: Request ID allocation

enum RequestID {
    private static let _next = Atomic<UInt32>(4000)
    static var next: UInt32 {
        _next.wrappingAdd(1, ordering: .relaxed).oldValue
    }
    // For tests
    static var peekNext: UInt32 {
        _next.load(ordering: .relaxed)
    }
}

// MARK: Message queue sending & receiving for requests

fileprivate struct MessageQueue {
    let debugPrefix: String

    typealias RequestMessageQueue = AsyncThrowingStream<RequestMessage, any Error>

    let queue: RequestMessageQueue
    let continuation: RequestMessageQueue.Continuation

    init(debugPrefix: String) {
        self.debugPrefix = debugPrefix
        (queue, continuation) = RequestMessageQueue.makeStream()
    }

    func send(_ message: RequestMessage) {
        continuation.yield(message)
    }

    func abandon(_ error: ProtocolError) {
        continuation.finish(throwing: error)
    }

    func pump<T>(with: (Sass_EmbeddedProtocol_OutboundMessage) async throws -> T?) async throws -> T {
        for try await message in queue {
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

actor VersionRequest2: Request {
    private let compiler: CompilerClient

    nonisolated let compilationID = UInt32(0) // Version is always zero
    nonisolated let requestID: UInt32 // our ID for uniqueness/debug
    nonisolated let debugPrefix: String

    fileprivate let queue: MessageQueue

    init(compiler: CompilerClient) {
        let reqID = RequestID.next
        let debugPrefix = "VerID=\(reqID)"
        self.requestID = reqID
        self.debugPrefix = debugPrefix
        self.queue = MessageQueue(debugPrefix: debugPrefix)
        self.compiler = compiler
    }

    nonisolated func send(_ message: RequestMessage) { queue.send(message) }
    nonisolated func abandon(_ error: ProtocolError) { queue.abandon(error) }

    func run() async throws -> Versions {
        let versionRequest = Sass_EmbeddedProtocol_InboundMessage.VersionRequest.with {
            $0.id = requestID
        }
        try await compiler.startSequence(for: self, message: try versionRequest.serializedBytes())
        defer { await compiler.stopSequence(for: self) }

        return try await queue.pump { msg in
            switch msg.message {
            case .versionResponse(let rsp):
                return Versions(rsp)
            default:
                throw ProtocolError("Unexpected response to Version-Req: \(msg)")
            }
        }
    }
}

protocol CompilerClient: Actor {
    func startSequence(for request: Request, message: ProtobufBytes) async throws
    func send(for request: Request, message: ProtobufBytes) async
    func stopSequence(for request: Request) async
}

private func debug(_ msg: @autoclosure () -> String) {
    CompilerControl.logger.debug(.init(stringLiteral: msg()))
}

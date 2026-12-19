//
//  CompilerInstance.swift
//  swift-sass
//
//  Licensed under MIT (https://github.com/johnfairh/swift-sass/blob/main/LICENSE
//

import Subprocess
import System
import Foundation
import struct NIOCore.NIOAsyncChannel
import protocol NIOCore.EventLoop
import protocol NIOCore.EventLoopGroup
import struct NIOCore.NIOAsyncChannelOutboundWriter
import NIOPosix


/// An instance of the Sass compiler
///
/// Runs the child process with a NIO channel attached to it.
/// (will:)
/// Has the queue of running work
actor CompilerInstance {
    private let eventLoop: EventLoop

    func debug(_ msg: @autoclosure () -> String) {
        CompilerControl.logger.debug(.init(stringLiteral: msg()))
    }

    var pid: pid_t { processID?.value ?? 0 }
    private var processID: ProcessIdentifier?

    // Shutdown / collapse
    private var taskGroup: ThrowingTaskGroup<Void, any Error>?
    private var stopError: ProtocolError?
    private var isStopping: Bool { stopError != nil }

    func stopInstance(error: ProtocolError) {
        if let stopError {
            debug("CompilerInstance double stop. Old: \(stopError.description) New: \(error.description)")
        } else {
            self.stopError = error
            debug("CompilerInstance stop: \(error.description)")
            taskGroup?.cancelAll()
            requestSequences.values.forEach { $0.abandon(error) }
            kickWaitUntilReady()
        }
    }

    // Channels
    private(set) var outbound: NIOAsyncChannelOutboundWriter<OutboundMessage>?

    private func setOutbound(_ outbound: NIOAsyncChannelOutboundWriter<OutboundMessage>) {
        self.outbound = outbound
        kickWaitUntilReady()
    }

    // WaitUntilReady
    private var waitUntilReadyContinuation: CheckedContinuation<Void,Never>?

    func waitUntilReady() async throws {
        precondition(waitUntilReadyContinuation == nil)

        if let stopError { throw stopError }
        if outbound != nil { return }

        debug("CompilerInstance WaitUntilReady: waiting")
        await withCheckedContinuation { cont in
            waitUntilReadyContinuation = cont
        }
        try await waitUntilReady()
    }

    private func kickWaitUntilReady() {
        if let waitUntilReadyContinuation {
            debug("CompilerInstance WaitUntilReady: kicking")
            self.waitUntilReadyContinuation = nil
            waitUntilReadyContinuation.resume()
        }
    }

    // Tracked request sequences
    private var requestSequences: [UInt32 : any Request]

    // Quiesce
    private var quiesceContinuation: CheckedContinuation<Void, Never>?

    func quiesce() async {
        precondition(quiesceContinuation == nil, "Overlapping quiesce requests")

        if requestSequences.isEmpty { return }
        debug("Waiting for outstanding requests: \(requestSequences.count)")
        // XXX Compiler.onStuckQuiesce?()

        await withCheckedContinuation {
            quiesceContinuation = $0
        }
        await quiesce()
    }

    private func kickQuiesce() {
        if let quiesceContinuation {
            self.quiesceContinuation = nil
            quiesceContinuation.resume()
        }
    }

    // Init

    init(eventLoop: EventLoop) {
        self.eventLoop = eventLoop
        self.requestSequences = .init()
    }

    /// Run the compiler.   Report errors via stopInstance if anything goes wrong.
    func run() async -> ProtocolError? {
        do {
            let stdoutPipe = try FileDescriptor.pipe()
            let stdinPipe = try FileDescriptor.pipe()

            try await withThrowingTaskGroup(of: Void.self) { group in
                defer { taskGroup = nil }
                taskGroup = group

                group.addTask {
                    try await self.runChildProcess(inputFD: stdinPipe.readEnd, outputFD: stdoutPipe.writeEnd)
                }

                group.addTask {
                    try await self.manageNIOChannel(inputFD: stdoutPipe.readEnd, outputFD: stdinPipe.writeEnd)
                }

                try await group.waitForAll()
            }
        } catch {
            stopInstance(error: ProtocolError("Compiler setup error: \(error)"))
        }
        return stopError
    }

    /// Throws only if the process fails to start, otherwise returns its exit status
    func runChildProcess(inputFD: FileDescriptor, outputFD: FileDescriptor) async throws {
        let ts = try await Subprocess.run(
            .path(FilePath("/Users/johnf/project/PipeExplore/Child.rb")),
            arguments: .init(["Argy"]),
            input: .fileDescriptor(inputFD, closeAfterSpawningProcess: true),
            output: .fileDescriptor(outputFD, closeAfterSpawningProcess: true),
            error: .discarded) { execution in
                processID = execution.processIdentifier
            }.terminationStatus

        if !isStopping {
            stopInstance(error: ProtocolError("Compiler process exitted unexpectedly: \(ts)"))
        } else {
            debug("CompilerInstance process exit while already stopping: \(ts)")
        }
    }

    /// Throws only if the NIO setup gorp goes wrong
    func manageNIOChannel(inputFD: FileDescriptor, outputFD: FileDescriptor) async throws {
        let asyncChannel = try await NIOPipeBootstrap(group: eventLoop)
            .takingOwnershipOfDescriptors(input: inputFD.rawValue, output: outputFD.rawValue) { ch in
                self.eventLoop.makeCompletedFuture {
                    try ProtocolWriter.addHandlerSync(to: ch)
                    try ProtocolReader.addHandlerSync(to: ch)
                    return try NIOAsyncChannel<InboundMessage, OutboundMessage>(wrappingChannelSynchronously: ch)
                }
            }

        try? await asyncChannel.executeThenClose { inbound, outbound in
            defer { self.outbound = nil }
            setOutbound(outbound)

            do {
                for try await message in inbound {
                    receive(message: message)
                }
            } catch is CancellationError {
                // Assume everything is being cancelled, nothing more to do here (?) XXX
                debug("AsyncCH cancelled, doing nothing?")
            } catch {
                // Called from NIO up the stack if our binary protocol reader has a problem, which
                // indicates some kind of bad state ultimately due to rubbish from the compiler
                stopInstance(error: ProtocolError("NIO read from Sass compiler failed: \(error)"))
            }
        }
    }

    // Message Sequence Control

    func startSequence(for request: any Request, message: ProtobufBytes) throws {
        // Actor concurrency window, compiler just reset or something
        if let stopError {
            request.debug("CI::startSequence already stopping, rethrowing \(stopError)")
            throw stopError
        }

        // precondition !quiescing?
        precondition(requestSequences[request.compilationID] == nil, "Duplicate compilation IDs?")

        // cannot throw from here after committing to track the sequence
        requestSequences[request.compilationID] = request

        send(for: request, message: message)
    }

    func stopSequence(for request: any Request) {
        precondition(requestSequences[request.compilationID] != nil, "Duplicate compilation IDs?")
        requestSequences[request.compilationID] = nil
        kickQuiesce()
    }

    func send(for request: any Request, message: ProtobufBytes) {
        guard !isStopping else {
            request.debug("CI::send while stopping, ignoring message")
            return
        }

        do {
            // try await outbound.write(message) // == writeAndFlush
        } catch {
            // historically tough to reliably hit this error.  if we kill the process while trying
            // to write to it we get this on Darwin maybe 20% of the time vs. the write working,
            // leaving the sigchld handler to clean up.  The test suite forces us down here by
            // calling the mysterious 'finish' method on the async writer.
            stopInstance(error: ProtocolError("Write to Sass compiler failed: \(error)"))
        }
    }

    private func receive(message: InboundMessage) {
        let compilationID = message.compilationID

        if let request = requestSequences[compilationID] {
            request.send(message.sassOutboundMessage)
        } else if compilationID == .max {
            preconditionFailure("Got ProtocolError or something .max ID")
        } else {
            // XXX try to decode the thing
            stopInstance(error: ProtocolError("Received message for unknown compilationID \(compilationID), resetting"))
        }
    }
}

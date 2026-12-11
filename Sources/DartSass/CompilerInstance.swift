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

    func stop(error: ProtocolError) {
        if let stopError {
            debug("CompilerInstance double stop. Old: \(stopError.description) New: \(error.description)")
        } else {
            self.stopError = error
            debug("CompilerInstance stop: \(error.description)")
            taskGroup?.cancelAll()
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

    func waitUntilReady() async -> Bool {
        if isStopping { return false }
        if outbound != nil { return true }
        debug("CompilerInstance WaitUntilReady: waiting")
        await withCheckedContinuation { cont in
            waitUntilReadyContinuation = cont
        }
        debug("CompilerInstance WaitUntilReady: resuming")
        return await waitUntilReady()
    }

    private func kickWaitUntilReady() {
        if let waitUntilReadyContinuation {
            debug("CompilerInstance WaitUntilReady: kicking")
            self.waitUntilReadyContinuation = nil
            waitUntilReadyContinuation.resume()
        }
    }

    init(eventLoop: EventLoop) {
        self.eventLoop = eventLoop
    }

    /// Run the compiler.  Throw an error if it couldn't start.  Return if it started and
    /// then stopped - task may have been cancelled or there was some error.
    /// (unclear if ctrl needs to know what the error was)
    func run() async throws {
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
            stop(error: ProtocolError("Compiler setup error: \(error)"))
            throw error
        }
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
            stop(error: ProtocolError("Compiler process exitted unexpectedly: \(ts)"))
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

            // This right here is the message receive loop
            do {
                for try await message in inbound {
                    debug("AsyncCH got MSG")// await receive(message: message)
                }
            } catch is CancellationError {
                // Assume everything is being cancelled, nothing more to do here
                debug("AsyncCH cancelled, doing nothing")
            } catch {
                // Called from NIO up the stack if our binary protocol reader has a problem, which
                // indicates some kind of bad state ultimately due to rubbish from the compiler
                stop(error: ProtocolError("NIO read from Sass compiler failed: \(error)"))
            }
        }
    }

    // Send a message to the compiler.
    // Somehow gives completion - probably through a higher-level type that wraps the message
    // Caller is responsible for not getting here until the compiler is ready.
    // So if it's not ready then it just crashed.
    // - not-ready (stopping) -> fail(retry(stop-error))
    // - not-ready (!stopping && !outbound) -> panic (wtf)
    // - store in hash, write down the pipe, start timer
    // - if the pipe-send fails then this means we are screwed, it's not the message's fault
    //   so issue a stop with the fault and do fail(retry(error))

    // Do the version-request thing from scratch, the current stuff is beyond understanding.
    // Capturing a continuation is good, then an ephemeral task to go async is fine - needs to
    // be tracked at both levels so that quiesce will work as well as response-finding [I think
    // merging those two things is a big source of confusion in the current].
    // So the Instance's job is to give it the result, detach or not from the Instance - this is just
    // racy, the request object can receive 'quiesce-abort' type stuff after the 'done' it has to ignore.
    //
    // this might be overengineering but: I want to track at least the count of I/Os in the instance
    // at Ctrl, and have everything complete through there.  Maybe the timer is at this level. This way
    // we can put retry at this control-point.  Will need a double quiesce, first the instance then the
    // control.
    func send(message: OutboundMessage) async {
    }
}

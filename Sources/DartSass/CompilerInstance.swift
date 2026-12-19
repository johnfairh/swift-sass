//
//  CompilerInstance.swift
//  swift-sass
//
//  Licensed under MIT (https://github.com/johnfairh/swift-sass/blob/main/LICENSE
//

import Subprocess
import System
import Foundation
import protocol NIOCore.EventLoop
import class NIOPosix.NIOPipeBootstrap

/// An instance of the Sass compiler
///
/// Runs the child process with a NIO channel attached to it.
/// Tracks active request sequences.
/// Monitors for errors.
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
            activeWork.values.forEach { $0.abandon(error) }
            kickWaitUntilReady()
        }
    }

    // Channels
    private(set) var outbound: ProtocolChannelWriter?

    private func setOutbound(_ outbound: ProtocolChannelWriter) {
        self.outbound = outbound
        kickWaitUntilReady()
    }

    // WaitUntilReady
    private var waitUntilReadyContinuation: CheckedContinuation<Void,Never>?

    func waitUntilReady() async throws {
        precondition(waitUntilReadyContinuation == nil)

        while true {
            if let stopError { throw stopError }
            if outbound != nil { break }

            await withCheckedContinuation { cont in
                waitUntilReadyContinuation = cont
            }
        }
    }

    private func kickWaitUntilReady() {
        if let waitUntilReadyContinuation {
            self.waitUntilReadyContinuation = nil
            waitUntilReadyContinuation.resume()
        }
    }

    // Tracked work
    private var activeWork: [CompilationID : any Work] = [:]

    // Quiesce
    private var quiesceContinuation: CheckedContinuation<Void, Never>?

    func quiesce() async {
        precondition(quiesceContinuation == nil, "Overlapping quiesce requests")

        while !activeWork.isEmpty {
            debug("Waiting for outstanding requests: \(activeWork.count)")
            // XXX Compiler.onStuckQuiesce?()

            await withCheckedContinuation {
                quiesceContinuation = $0
            }
        }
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
    }

    /// Run the compiler.   Report errors via stopInstance if anything goes wrong.
    /// Does its best to return an error if things break but task cancellation is a bit unknowable.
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
    private func runChildProcess(inputFD: FileDescriptor, outputFD: FileDescriptor) async throws {
        let (url, args) = try DartSassEmbedded.getURLAndArgs()

        let ts = try await Subprocess.run(
            .path(FilePath(url.path(percentEncoded: false))),
            arguments: .init(args),
            input: .fileDescriptor(inputFD, closeAfterSpawningProcess: true),
            output: .fileDescriptor(outputFD, closeAfterSpawningProcess: true),
            error: .discarded) { execution in
                processID = execution.processIdentifier
            }.terminationStatus

        stopInstance(error: ProtocolError("Compiler process exitted unexpectedly: \(ts)"))
    }

    /// Throws only if the NIO setup gorp goes wrong
    private func manageNIOChannel(inputFD: FileDescriptor, outputFD: FileDescriptor) async throws {
        let asyncChannel = try await NIOPipeBootstrap(group: eventLoop)
            .takingOwnershipOfDescriptors(input: inputFD.rawValue, output: outputFD.rawValue) { ch in
                self.eventLoop.makeCompletedFuture {
                    try ProtocolWriter.addHandlerSync(to: ch)
                    try ProtocolReader.addHandlerSync(to: ch)
                    return try ProtocolChannel(wrappingChannelSynchronously: ch)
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

    func startWork(_ work: any Work, message: OutboundMessage) async throws {
        // Actor concurrency window, compiler just reset or something
        if let stopError {
            work.debug("CI::startSequence already stopping, rethrowing \(stopError)")
            throw stopError
        }

        // precondition !quiescing?
        precondition(activeWork[message.compilationID] == nil, "Duplicate compilation IDs?")

        // cannot throw from here after committing to track the sequence
        activeWork[work.compilationID] = work

        await send(message: message)
    }

    func stopWork(_ work: any Work) {
        precondition(activeWork[work.compilationID] != nil, "Duplicate compilation IDs?")
        activeWork[work.compilationID] = nil
        kickQuiesce()
    }

    // Message send and receive

    func send(message: OutboundMessage) async {
        guard !isStopping else {
            debug("CI::send while stopping, ignoring message for CID \(message.compilationID)")
            return
        }

        do {
            try await outbound?.write(message) // == writeAndFlush
        } catch {
            // historically tough to reliably hit this error.  if we kill the process while trying
            // to write to it we get this on Darwin maybe 20% of the time vs. the write working,
            // leaving the sigchld handler to clean up.  The test suite forces us down here by
            // calling the mysterious 'finish' method on the async writer.
            stopInstance(error: ProtocolError("Write to Sass compiler failed: \(error)"))
        }
    }

    private func receive(message: RawInboundMessage) {
        let compilationID = message.compilationID

        if let work = activeWork[compilationID] {
            work.receive(message)
        } else if compilationID == .protocolError {
            preconditionFailure("Got ProtocolError or something .max ID")
        } else {
            // XXX try to decode the thing
            stopInstance(error: ProtocolError("Received message for unknown compilationID \(compilationID), resetting"))
        }
    }
}

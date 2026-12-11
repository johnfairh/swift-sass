//
//  Compiler2.swift
//  swift-sass
//
//  Licensed under MIT (https://github.com/johnfairh/swift-sass/blob/main/LICENSE
//

import Subprocess
import System
import Foundation
import Logging
import struct NIOCore.NIOAsyncChannel
import protocol NIOCore.EventLoop
import protocol NIOCore.EventLoopGroup
import NIOPosix

/// A reliable Sass compiler
///
/// Creates instances of the Sass compiler, checks they are working, provides user
/// info services.
///
/// Deals with work submission and retry over compiler resets and startups.
actor CompilerControl: CompilerClient {
    private let eventLoop: any EventLoop

    enum State {
        /// No instance, new jobs wait for state change.
        case initializing
        /// Instance up, checking it's working before accepting compilations.
        case checking(CompilerInstance)
        /// Instance is running and accepting compilation jobs.
        case running(CompilerInstance)
        /// Child is broken.  Fail new jobs with the error.  Reinit permitted.
        case broken(any Error)
        /// Child is stopping in order to be restarted or shut down.
        case quiescing(CompilerInstance, any Error)
        /// Compiler is shut down.  Fail new jobs.
        case shutdown(Date)

//        var instance: CompilerInstance? {
//            switch self {
//            case .checking(let i), .running(let i), .quiescing(let i, _): return i
//            case .initializing, .broken, .shutdown: return nil
//            }
//        }
    }

    /// Compiler process state.  Internal for test access.
    private(set) var state: State

    /// Jobs waiting on compiler state change.
    private let stateWaitingQueue = ContinuationQueue()

    /// Change the compiler state and resume anyone waiting.
    private func setState(_ state: State, fn: String = #function) {
        debug("\(fn): \(self.state) -> \(state)")
        self.state = state
        Task.detached { await self.stateWaitingQueue.kick() } // XXX ???
    }

    // MARK: Logger

    nonisolated static let logger = Logger(label: "dart-sass")

    static func debug(_ msg: @autoclosure () -> String) {
        CompilerControl.logger.debug(.init(stringLiteral: msg()))
    }

    func debug(_ msg: @autoclosure () -> String) {
        CompilerControl.debug(msg())
    }

    /// Suspend the current task until the compiler state changes
    private func waitForStateChange() async {
        await stateWaitingQueue.wait()
    }

    init(eventLoopGroup: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton) {
        self.eventLoop = eventLoopGroup.any()
        self.state = .initializing // XXX need to understand the service-lifecyle thing
    }

    /// Run the Sass compiler service
    func run() async {
        precondition(state.isInitializing, "CompilerControl.run while \(state)")

//        while !Task.isCancelled {
            do {
                setState(.initializing)

//                startCount += 1

                let instance = CompilerInstance(eventLoop: eventLoop)

                async let instanceResult = instance.run()
                debug("Compiler is starting, waiting for ready")
                let ready = await instance.waitUntilReady()
                precondition(ready)

                debug("Compiler is started, starting healthcheck")
                setState(.checking(instance))

                try! await Task.sleep(for: .milliseconds(200))

                debug("Compiler is fine, we hope, stopping it...")
                await instance.stop(error: ProtocolError("Time To Stop"))
//
//                let versions = try await sendVersionRequest(to: child)
//                try versions.check()
//                self.versions = versions
//
//                // Might already be quiescing here, race with msgloop task
//                if state.isChecking {
//                    setState(.running(child))
//                    await waitForStateChange()
//                }
//
//                await messageLoopTask
//                precondition(state.isQuiescing, "Expected quiescing, is \(state)")
//
//                debug("Quiescing work for \(Task.isCancelled ? "shutdown" : "restart")")
//                await quiesce()
//                debug("Quiesce complete, no outstanding compilations")

                try await instanceResult

            } catch is CancellationError {
                // means we got cancelled waiting for the version query - go straight to shutdown.
            } catch {
                setState(.broken(error))
//                debug("Can't start the compiler at all: \(error)")
//                await stopAndCancelWork(with: error)
//                while state.isBroken {
//                    await waitForStateChange()
//                }
//            }
        }

        setState(.shutdown(Date()))
        debug("Compiler is shutdown")
    }

    func sendVersionRequest() async throws -> Versions {

        try await CompilerRequests.getVersions(compiler: self)

        // timer goes as a concurrent task in a group that I suppose resets the compiler if it fires

        // no retry for version
    }

    // MARK: Request APIs

    func startSequence(for request: any Request, message: ProtobufBytes) async throws {
        while true {
            switch state {
            case .broken(let error):
                throw LifecycleError("Can't start request, compiler failed to start: \(error)")
            case .shutdown(let date):
                throw LifecycleError("Can't start request, no recovery: subsystem was shut down at \(date)")
            case .quiescing(_, let error):
                if request.isChecking {
                    request.debug("Checking-phase request caught by quiesce")
                    throw error
                }
            case .initializing:
                precondition(!request.isChecking, "Checking-phase request escaped to .initializing: \(request.debugPrefix)")
            case .checking(let instance):
                if request.isChecking {
                    fallthrough
                }
            case .running(let instance):
                // try await instance.startSequence()
                return
            }
            // WAIT-FOR-STATECHANGE
        }
    }

    func send(for request: any Request, message: ProtobufBytes) async {
        switch state {
        case .checking(let instance), .running(let instance):
            // await instance.send()
        case .broken, .shutdown, .initializing, .quiescing:
            // log and drop it
        }
    }

    func stopSequence(for request: any Request) async {
        switch state {
        case .checking(let instance), .running(let instance), .quiescing(let instance, _):
            // await instance.stopSequence()
        case .broken, .shutdown, .initializing:
            // panic - how did we get out of a running state without stopping the sequence
        }
    }

    func reportProtocolError(_ error: ProtocolError) async {
        switch state {
        case .checking(let instance), .running(let instance), .quiescing(let instance, _):
            // await instance.forceStop(error)
        case .broken, .shutdown, .initializing:
            // panic - have a started sequence
        }
    }
}


/// Dumb enum helpers
extension CompilerControl.State {
    var isBroken: Bool {
        if case .broken = self {
            return true
        }
        return false
    }

    var isChecking: Bool {
        if case .checking = self {
            return true
        }
        return false
    }

    var isInitializing: Bool {
        if case .initializing = self {
            return true
        }
        return false
    }

    var isQuiescing: Bool {
        if case .quiescing = self {
            return true
        }
        return false
    }

    var isRunning: Bool {
        if case .running = self {
            return true
        }
        return false
    }

    var isShutdown: Bool {
        if case .shutdown = self {
            return true
        }
        return false
    }
}

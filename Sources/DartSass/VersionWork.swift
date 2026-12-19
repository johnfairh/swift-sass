//
//  VersionWork.swift
//  swift-sass
//
//  Licensed under MIT (https://github.com/johnfairh/swift-sass/blob/main/LICENSE
//

enum CompilerWork {
    /// Do the work to get the compiler version numbers
    static func getVersions(compiler: CompilerWorkService) async throws -> Versions {
        let requestID = RequestID.next

        let workQueue = WorkQueue(compilationID: .version, debugPrefix: "VerID=\(requestID)", isChecking: true)

        let versionRequest = OutboundMessage.versionRequest {
            $0.id = requestID
        }
        try await compiler.startWork(workQueue, message: versionRequest)
        defer { await compiler.stopWork(workQueue) }

        return try await workQueue.pump { msg in
            switch msg.message.message {
            case .versionResponse(let rsp):
                return Versions(rsp)

            default:
                await compiler.reportProtocolError(
                    for: workQueue,
                    error: ProtocolError("Unexpected response to Version-Req: \(msg)")
                )
                return nil
            }
        }
    }
}

//
//  TestV4.swift
//  swift-sass
//
//  Licensed under MIT (https://github.com/johnfairh/swift-sass/blob/main/LICENSE
//

import Testing
@testable import DartSass

class TestV4 {
    @Test
    func testRun() async throws {
        LoggerBackend.setup()
        let cc = CompilerControl()

        let task = Task {
            await cc.run()
        }

        try? await Task.sleep(for: .seconds(1))
        task.cancel()
        await task.value
    }
}


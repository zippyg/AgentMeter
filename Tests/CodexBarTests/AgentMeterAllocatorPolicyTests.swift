import Foundation
import Testing
@testable import AgentMeter

@Suite(.serialized)
struct AgentMeterAllocatorPolicyTests {
    @Test @MainActor func `the allocator setting is not passed on to tools the app starts`() throws {
        let key = AgentMeterApp.allocatorEnvironmentKey
        let original = getenv(key).map { String(cString: $0) }
        defer {
            if let original { setenv(key, original, 1) } else { unsetenv(key) }
        }
        setenv(key, "1", 1)
        #expect(ProcessInfo.processInfo.environment[key] == "1")

        AgentMeterApp.removeAllocatorEnvironmentOverride()

        #expect(ProcessInfo.processInfo.environment[key] == nil)
    }
}

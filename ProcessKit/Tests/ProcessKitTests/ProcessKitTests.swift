import Testing

@testable import ProcessKit

// Phase 0 placeholder. Its only job is to prove the `swift test` loop runs;
// real tests start with the environment parser in Phase 1.
@Test func packageBuildsAndTestsRun() {
    #expect(Bool(true))
}

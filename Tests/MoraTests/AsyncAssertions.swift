import XCTest

func expectTrue(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(value, file: file, line: line)
}
func expectFalse(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertFalse(value, file: file, line: line)
}

/// Wait for observable completion instead of assuming a shared CI runner meets a fixed delay.
@MainActor
func expectEventually(_ message: String, timeout: Duration = .seconds(5),
                      file: StaticString = #filePath, line: UInt = #line,
                      _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !condition() {
        guard ContinuousClock.now < deadline else {
            XCTFail(message, file: file, line: line)
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

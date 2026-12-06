#if os(Linux)
import XCTest
@testable import RevueCoreTests

XCTMain([
    testCase(RevueCoreTests.allTests),
])
#endif

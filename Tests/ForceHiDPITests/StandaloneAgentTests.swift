import XCTest
@testable import ForceHiDPI

final class StandaloneAgentTests: XCTestCase {
    func testOwnershipChecksLabelAndExecutable() throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(StandaloneAgent.label + ".plist")
        func write(_ label: String, _ program: String) throws {
            let job: [String: Any] = ["Label": label, "ProgramArguments": [program]]
            try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: file)
        }
        try write("com.force-hidpi", "/usr/local/bin/force-hidpi")
        XCTAssertFalse(StandaloneAgent.owns(file))
        try write(StandaloneAgent.label, "/usr/local/bin/force-hidpi")
        XCTAssertThrowsError(try StandaloneAgent.disable(file) { _ in XCTFail() })
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try write(StandaloneAgent.label, "/usr/local/bin/force-hidpi-multi")
        XCTAssertTrue(StandaloneAgent.owns(file))
    }
}

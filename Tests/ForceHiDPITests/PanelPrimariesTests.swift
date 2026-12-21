import CoreGraphics
import XCTest
@testable import ForceHiDPI

final class PanelPrimariesTests: XCTestCase {
    private let selector = DisplaySelector(vendorID: 1, productID: 2, unit: .serial(3))

    private func panel(_ serial: UInt32 = 3) -> [String: Any] {
        [
            "ProductAttributes": ["LegacyManufacturerID": 1, "ProductID": 2, "SerialNumber": serial],
            "Chromaticity": [
                "Red": ["X": 44000, "Y": 20000],
                "Green": ["X": 19072, "Y": 41536],
                "Blue": ["X": 9792, "Y": 3392],
            ],
            "DefaultWhitePoint": ["X": 20544, "Y": 21568],
        ]
    }

    func testSelectsPanelBySerialAndDecodesFixedPoint() throws {
        let result = try XCTUnwrap(PanelPrimaries.match(selector, records: [panel(4), panel()]))
        XCTAssertEqual(result.red, CGPoint(x: 44000.0 / 65536, y: 20000.0 / 65536))
        XCTAssertEqual(result.white, CGPoint(x: 20544.0 / 65536, y: 21568.0 / 65536))
    }

    func testRejectsMissingAndAmbiguousPanels() {
        XCTAssertNil(PanelPrimaries.match(selector, records: [panel(4)]))
        XCTAssertNil(PanelPrimaries.match(selector, records: [panel(), panel()]))
        let model = DisplaySelector(vendorID: 1, productID: 2)
        XCTAssertNil(PanelPrimaries.match(model, records: [panel(), panel(4)]))
    }

    func testRejectsInvalidGamut() {
        var record = panel()
        for x in [0, 100, 60000] {
            record["DefaultWhitePoint"] = ["X": x, "Y": 21568]
            XCTAssertNil(PanelPrimaries.match(selector, records: [record]))
        }
        record = panel()
        let point = ["X": 20000, "Y": 20000]
        record["Chromaticity"] = ["Red": point, "Green": point, "Blue": point]
        XCTAssertNil(PanelPrimaries.match(selector, records: [record]))
        record.removeValue(forKey: "Chromaticity")
        XCTAssertNil(PanelPrimaries.match(selector, records: [record]))
    }
}

import XCTest
@testable import ForceHiDPI

final class BrightnessControllerTests: XCTestCase {
    private let port = "IOService:/display/dispext1@0/IOMobileFramebufferShim"
    private let proxy = "IOService:/other/dispext1:dcpav-service-epic:0/DCPAVServiceProxy"

    func testRequiresExactPortEvenWhenEnumerationOrderChanges() {
        let other = proxy.replacingOccurrences(of: "dispext1:", with: "dispext10:")
        XCTAssertEqual(BrightnessController.serviceIndex(framebuffer: port, proxies: [other, proxy]), 1)
        XCTAssertEqual(BrightnessController.serviceIndex(framebuffer: port, proxies: [proxy, other]), 0)
        XCTAssertNil(BrightnessController.serviceIndex(framebuffer: port, proxies: [other]))
    }

    func testAmbiguousOrUnknownPortsNeverReceiveBrightness() {
        XCTAssertNil(BrightnessController.serviceIndex(framebuffer: port, proxies: []))
        XCTAssertNil(BrightnessController.serviceIndex(framebuffer: port, proxies: [proxy, proxy]))
        XCTAssertNil(BrightnessController.serviceIndex(framebuffer: "unknown", proxies: [proxy]))
    }
}

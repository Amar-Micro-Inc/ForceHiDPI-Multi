import XCTest
@testable import ForceHiDPI

final class DisplayMemoryTests: XCTestCase {
    private typealias Screen = DisplayMemory.Screen
    private typealias Position = WindowPlacement.Position
    private let size = CGSize(width: 3840, height: 2160)

    private func screen(_ key: String, _ x: CGFloat, _ y: CGFloat = 0, size: CGSize? = nil) -> Screen {
        Screen(key: key, frame: CGRect(origin: CGPoint(x: x, y: y), size: size ?? self.size))
    }

    func testEachCombinationKeepsItsOwnArrangement() {
        var memory = DisplayMemory()
        memory.remember([screen("a", 0), screen("b", 3840), screen("c", -3840)])
        memory.remember([screen("a", 0), screen("b", 0, -2160)])

        // The same monitors in any order, wherever macOS first puts them.
        let pair = memory.origins(for: [screen("b", 3840), screen("a", 0)])
        XCTAssertEqual(pair, ["a": .zero, "b": CGPoint(x: 0, y: -2160)])
        let all = memory.origins(for: [screen("c", 7680), screen("a", 0), screen("b", 3840)])
        XCTAssertEqual(all?["c"], CGPoint(x: -3840, y: 0))
    }

    func testNothingToMoveOrNothingSafeToApply() {
        var memory = DisplayMemory()
        let saved = [screen("a", 0), screen("b", 3840)]
        memory.remember(saved)
        XCTAssertNil(memory.origins(for: saved))
        XCTAssertNil(memory.origins(for: [screen("a", 0), screen("c", 3840)]))
        XCTAssertNil(memory.origins(for: [screen("a", 0)]))
        // A different scale changes the desktop size, so old origins could overlap.
        XCTAssertNil(memory.origins(for: [screen("a", 0), screen("b", -3360, size: CGSize(width: 3360, height: 1890))]))
        // Identical keys cannot name one desktop.
        memory.remember([screen("d", 0), screen("d", 3840)])
        XCTAssertNil(memory.origins(for: [screen("d", 3840), screen("d", 0)]))

        memory.forget(saved)
        XCTAssertNil(memory.origins(for: [screen("a", 3840), screen("b", 0)]))
    }

    func testOldestCombinationsAreDropped() {
        var memory = DisplayMemory()
        for index in 0...DisplayMemory.limit {
            memory.remember([screen("a", 0), screen("panel\(index)", 3840)])
        }
        XCTAssertEqual(memory.layouts.count, DisplayMemory.limit)
        XCTAssertNil(memory.origins(for: [screen("a", 3840), screen("panel0", 0)]))
        XCTAssertNotNil(memory.origins(for: [screen("a", 3840), screen("panel1", 0)]))
    }

    func testHDRBelongsToOneIdentifiablePanel() {
        let panel = DisplaySelector("0x1:0x2:0x3")!
        let model = DisplaySelector("0x1:0x2")!
        var memory = DisplayMemory()
        memory.rememberHDR(true, for: panel)
        memory.rememberHDR(true, for: model)
        XCTAssertEqual(memory.savedHDR(for: [panel, model, DisplaySelector("0x1:0x2:0x4")!]), [panel: true])
    }

    func testSurvivesPreferences() {
        var stored: [String: Any] = [:]
        let prefs = Preferences(readDomain: { _, _, keys in stored.filter { keys.contains($0.key) } },
                                writeDomain: { _, _, values in stored.merge(values) { _, new in new }; return true })
        var memory = DisplayMemory()
        memory.remember([screen("a", 0), screen("b", -3840, 120)])
        memory.rememberHDR(false, for: DisplaySelector("0x1:0x2:0x3")!)
        XCTAssertTrue(prefs.saveDisplayMemory(memory))
        XCTAssertEqual(prefs.displayMemory(), memory)
    }

    // MARK: - Windows

    private func id(_ number: UInt32) -> WindowPlacement.WindowID {
        .init(pid: 1, appLaunchDate: Date(timeIntervalSince1970: 0), windowID: number)
    }

    private func at(_ panel: String, _ x: CGFloat) -> Position {
        Position(physicalKey: panel, offset: CGPoint(x: x, y: 100), size: CGSize(width: 800, height: 600),
                 usable: CGRect(origin: .zero, size: size))
    }

    /// A changed set of displays only counts once it repeats.
    private func settle(_ memory: inout WindowPlacement.Memory, _ panels: Set<String>,
                        _ windows: [WindowPlacement.WindowID: Position]) -> [WindowPlacement.WindowID: Position] {
        XCTAssertTrue(memory.observe(panels: panels, windows: windows).isEmpty)
        XCTAssertTrue(memory.needsConfirmation)
        return memory.observe(panels: panels, windows: windows)
    }

    func testWindowsReturnWithTheirDisplayUnlessTheUserMovedThem() {
        var memory = WindowPlacement.Memory()
        let before = [id(1): at("a", 10), id(2): at("c", 20), id(3): at("c", 30)]
        XCTAssertTrue(memory.observe(panels: ["a", "c"], windows: before).isEmpty)
        XCTAssertFalse(memory.needsConfirmation)

        // The monitor leaves and macOS moves its windows.
        var now = [id(1): at("a", 10), id(2): at("a", 50), id(3): at("a", 60)]
        XCTAssertTrue(settle(&memory, ["a"], now).isEmpty)
        // The user places one of them deliberately.
        now[id(3)] = at("a", 900)
        XCTAssertTrue(memory.observe(panels: ["a"], windows: now).isEmpty)

        let returning = settle(&memory, ["a", "c"], now)
        XCTAssertEqual(Array(returning.keys), [id(2)])
        XCTAssertEqual(returning[id(2)]?.offset, CGPoint(x: 20, y: 100))
        XCTAssertEqual(returning[id(2)]?.physicalKey, "c")
        // Each return happens once.
        XCTAssertTrue(settle(&memory, ["a"], now).isEmpty)
        XCTAssertTrue(settle(&memory, ["a", "c"], now).isEmpty)
    }

    func testBriefDisplayChangeIsIgnored() {
        var memory = WindowPlacement.Memory()
        let windows = [id(1): at("c", 20)]
        _ = memory.observe(panels: ["a", "c"], windows: windows)
        XCTAssertTrue(memory.observe(panels: ["a"], windows: [id(1): at("a", 50)]).isEmpty)
        XCTAssertTrue(memory.observe(panels: ["a", "c"], windows: windows).isEmpty)
        XCTAssertFalse(memory.needsConfirmation)
    }

    func testWindowKeepsItsFirstHomeAcrossSeveralLosses() {
        var memory = WindowPlacement.Memory()
        _ = memory.observe(panels: ["a", "b", "c"], windows: [id(1): at("c", 20)])
        XCTAssertTrue(settle(&memory, ["a", "b"], [id(1): at("b", 50)]).isEmpty)
        XCTAssertTrue(settle(&memory, ["a"], [id(1): at("a", 70)]).isEmpty)
        // The middle display returns first. The window's home is still away.
        XCTAssertTrue(settle(&memory, ["a", "b"], [id(1): at("a", 70)]).isEmpty)
        let returning = settle(&memory, ["a", "b", "c"], [id(1): at("a", 70)])
        XCTAssertEqual(returning[id(1)]?.physicalKey, "c")
    }
}

import CoreGraphics
import XCTest

// MARK: - Fakes

struct FakeError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

enum FakeEvent: Equatable {
    case virtualCreated(VirtualDisplayRequest)
    case virtualReleased
    case guardStarted
    case guardRecorded(Set<CGDirectDisplayID>)
    case guardShutdown
    case enabled(CGDirectDisplayID)
    case disabled(CGDirectDisplayID)
    case activated(CGDirectDisplayID)
    case powerAcquired
    case powerReleased
}

/// Simulated display hardware. Conforms to every protocol the controller
/// depends on so tests never touch real displays, processes or assertions.
///
/// It mirrors the live system: a disable keeps the display remembered and
/// attached, a successful enable keeps it remembered and offline until it is
/// actually active, and a refused enable keeps it until `forget`.
final class FakeDisplayHardware: DisplaySystem, VirtualDisplaySystem, RestoreGuardControlling, PowerAsserting {
    struct Display {
        var id: CGDirectDisplayID
        var name: String
        var pointWidth: Int
        var pointHeight: Int
        var isHiDPI: Bool
        var sizeInMillimeters: CGSize
        var isVirtual: Bool
        var isAttached: Bool
        var isOnline: Bool
        var isActive: Bool
        var pollsUntilActive: Int?
    }

    private(set) var displays: [CGDirectDisplayID: Display] = [:]
    private var order: [CGDirectDisplayID] = []
    private(set) var log: [FakeEvent] = []
    private var onChange: (() -> Void)?
    /// Displays disabled by Lumoff or waiting to come back active.
    private var remembered: Set<CGDirectDisplayID> = []

    // Failure injection.
    var observeFailure = false
    var virtualCreateError: Error?
    var guardStartError: Error?
    var guardRecordError: Error?
    var disableError: Error?
    var enableError: Error?
    /// Number of enables to refuse before they work again.
    var refuseEnables = 0
    var powerError: Error?

    // Behaviour knobs.
    /// Polls before a new virtual display is active. 0 means right away, nil means never.
    var virtualActivationPolls: Int? = 0
    /// Polls before an enabled display is active. 0 means right away.
    var enableActivationPolls: Int = 0
    /// Displays that never become active after enable.
    var neverActivateOnEnable: Set<CGDirectDisplayID> = []

    private(set) var virtualID: CGDirectDisplayID?
    private var nextVirtualID: CGDirectDisplayID = 900
    private(set) var guardRunning = false
    private(set) var guardSet: Set<CGDirectDisplayID> = []
    private(set) var powerHeld = false

    // MARK: Setup helpers

    func addDisplay(
        id: CGDirectDisplayID,
        name: String? = nil,
        active: Bool = true,
        virtual: Bool = false,
        pointWidth: Int = 2560,
        pointHeight: Int = 1440,
        isHiDPI: Bool = true,
        size: CGSize = CGSize(width: 597, height: 336)
    ) {
        displays[id] = Display(
            id: id,
            name: name ?? "Display \(id)",
            pointWidth: pointWidth,
            pointHeight: pointHeight,
            isHiDPI: isHiDPI,
            sizeInMillimeters: size,
            isVirtual: virtual,
            isAttached: true,
            isOnline: true,
            isActive: active,
            pollsUntilActive: nil
        )
        if !order.contains(id) {
            order.append(id)
        }
    }

    /// Physically removes the display. A remembered off display keeps its
    /// remembered entry, like the live cache that a remove callback cannot clear.
    func unplug(_ id: CGDirectDisplayID) {
        guard var display = displays[id] else { return }
        display.isAttached = false
        display.isOnline = false
        display.isActive = false
        display.pollsUntilActive = nil
        displays[id] = display
    }

    /// A disabled display becomes active again on its own.
    func returnByItself(_ id: CGDirectDisplayID) {
        guard var display = displays[id] else { return }
        display.isAttached = true
        display.isOnline = true
        display.isActive = true
        display.pollsUntilActive = nil
        displays[id] = display
        remembered.remove(id)
    }

    func isOn(_ id: CGDirectDisplayID) -> Bool {
        displays[id]?.isActive ?? false
    }

    func firstIndex(of event: FakeEvent) -> Int? {
        log.firstIndex(of: event)
    }

    func count(of event: FakeEvent) -> Int {
        log.filter { $0 == event }.count
    }

    // MARK: DisplaySystem

    func onlineDisplays() -> [DisplaySnapshot] {
        order.compactMap { id in
            guard let display = displays[id], display.isOnline else { return nil }
            return DisplaySnapshot(
                id: display.id,
                name: display.name,
                isActive: display.isActive,
                isVirtual: display.isVirtual,
                pointWidth: display.pointWidth,
                pointHeight: display.pointHeight,
                isHiDPI: display.isHiDPI,
                sizeInMillimeters: display.sizeInMillimeters
            )
        }
    }

    func isAttached(_ id: CGDirectDisplayID) -> Bool {
        if remembered.contains(id) { return true }
        return displays[id]?.isAttached ?? false
    }

    func isActive(_ id: CGDirectDisplayID) -> Bool {
        guard var display = displays[id], display.isAttached else { return false }
        if let remaining = display.pollsUntilActive {
            if remaining <= 0 {
                display.isActive = true
                display.isOnline = true
                display.pollsUntilActive = nil
                displays[id] = display
                remembered.remove(id)
                log.append(.activated(id))
                return true
            }
            display.pollsUntilActive = remaining - 1
            displays[id] = display
            return false
        }
        if display.isActive {
            remembered.remove(id)
            return true
        }
        return false
    }

    func forget(_ id: CGDirectDisplayID) {
        remembered.remove(id)
    }

    func setEnabled(_ id: CGDirectDisplayID, _ enabled: Bool) -> Error? {
        guard let display = displays[id] else {
            return FakeError("unknown display \(id)")
        }
        if enabled {
            if refuseEnables > 0 {
                refuseEnables -= 1
                return FakeError("refused")
            }
            if let enableError {
                return enableError
            }
            guard display.isAttached else {
                return FakeError("display \(id) is not attached")
            }
            var updated = display
            remembered.insert(id)
            log.append(.enabled(id))
            if neverActivateOnEnable.contains(id) {
                updated.isOnline = false
                updated.isActive = false
                updated.pollsUntilActive = nil
            } else if enableActivationPolls > 0 {
                // Still offline and inactive until the polls see it come back.
                updated.isOnline = false
                updated.isActive = false
                updated.pollsUntilActive = enableActivationPolls
            } else {
                updated.isOnline = true
                updated.isActive = true
                updated.pollsUntilActive = nil
                remembered.remove(id)
                log.append(.activated(id))
            }
            displays[id] = updated
            return nil
        }
        if let disableError { return disableError }
        guard display.isAttached else {
            remembered.remove(id)
            return FakeError("display \(id) is not attached")
        }
        var updated = display
        updated.isOnline = false
        updated.isActive = false
        updated.pollsUntilActive = nil
        displays[id] = updated
        remembered.insert(id)
        log.append(.disabled(id))
        return nil
    }

    @discardableResult
    func startObserving(_ onChange: @escaping () -> Void) -> Bool {
        if observeFailure { return false }
        self.onChange = onChange
        return true
    }

    func stopObserving() {
        onChange = nil
    }

    // MARK: VirtualDisplaySystem

    func create(_ request: VirtualDisplayRequest) throws -> CGDirectDisplayID {
        if let virtualCreateError { throw virtualCreateError }
        let id = nextVirtualID
        nextVirtualID += 1
        var display = Display(
            id: id,
            name: "Virtual Display",
            pointWidth: request.pointWidth,
            pointHeight: request.pointHeight,
            isHiDPI: request.isHiDPI,
            sizeInMillimeters: request.sizeInMillimeters,
            isVirtual: true,
            isAttached: true,
            isOnline: true,
            isActive: false,
            pollsUntilActive: nil
        )
        if let polls = virtualActivationPolls {
            if polls == 0 {
                display.isActive = true
            } else {
                display.pollsUntilActive = polls
            }
        }
        displays[id] = display
        order.append(id)
        virtualID = id
        log.append(.virtualCreated(request))
        return id
    }

    func destroy() {
        guard let id = virtualID else { return }
        displays[id] = nil
        order.removeAll { $0 == id }
        virtualID = nil
        log.append(.virtualReleased)
    }

    // MARK: RestoreGuardControlling

    var isRunning: Bool { guardRunning }

    func start() throws {
        if let guardStartError { throw guardStartError }
        if !guardRunning {
            guardRunning = true
            log.append(.guardStarted)
        }
    }

    func record(disabledIDs: Set<CGDirectDisplayID>) throws {
        if let guardRecordError { throw guardRecordError }
        try start()
        guardSet = disabledIDs
        log.append(.guardRecorded(disabledIDs))
    }

    func shutdown() {
        guard guardRunning else { return }
        guardRunning = false
        log.append(.guardShutdown)
    }

    // MARK: PowerAsserting

    func acquire() -> Error? {
        if let powerError { return powerError }
        if !powerHeld {
            powerHeld = true
            log.append(.powerAcquired)
        }
        return nil
    }

    func release() {
        guard powerHeld else { return }
        powerHeld = false
        log.append(.powerReleased)
    }
}

final class FakeClock {
    var now: TimeInterval = 0
    var yieldOnSleep = false

    func makeClock() -> TransitionClock {
        TransitionClock(
            now: { [weak self] in self?.now ?? 0 },
            sleep: { [weak self] interval in
                guard let self else { return }
                self.now += interval
                if self.yieldOnSleep {
                    await Task.yield()
                }
            }
        )
    }
}

// MARK: - Tests

@MainActor
final class DisplayControllerTests: XCTestCase {
    private struct Harness {
        let fake: FakeDisplayHardware
        let clock: FakeClock
        let controller: DisplayController
    }

    private func makeHarness(
        displayIDs: [(CGDirectDisplayID, Bool)] = [(1, true)],
        virtualActivationPolls: Int? = 0
    ) -> Harness {
        let fake = FakeDisplayHardware()
        for (id, active) in displayIDs {
            fake.addDisplay(id: id, active: active)
        }
        fake.virtualActivationPolls = virtualActivationPolls
        let clock = FakeClock()
        let controller = DisplayController(
            displaySystem: fake,
            virtualSystem: fake,
            restoreGuard: fake,
            power: fake,
            clock: clock.makeClock()
        )
        return Harness(fake: fake, clock: clock, controller: controller)
    }

    // MARK: Turn off

    func testTurningOffOnlyDisplayCreatesVirtualDisplayFirst() async {
        let harness = makeHarness()
        await harness.controller.perform(.turnAllOff)

        guard case .virtualCreated(let request)? = harness.fake.log.first else {
            return XCTFail("the virtual display must be created first")
        }
        XCTAssertEqual(request.pointWidth, 2560)
        XCTAssertEqual(request.pointHeight, 1440)
        XCTAssertTrue(request.isHiDPI)
        XCTAssertEqual(request.refreshRate, 60)
        XCTAssertEqual(request.sizeInMillimeters, CGSize(width: 597, height: 336))

        let created = harness.fake.firstIndex(of: .virtualCreated(request))
        let disabled = harness.fake.firstIndex(of: .disabled(1))
        XCTAssertNotNil(created)
        XCTAssertNotNil(disabled)
        XCTAssertLessThan(created!, disabled!)
        XCTAssertLessThan(harness.fake.firstIndex(of: .guardStarted)!, disabled!)
        XCTAssertLessThan(harness.fake.firstIndex(of: .guardRecorded([1]))!, disabled!)

        XCTAssertEqual(harness.controller.offIDs, [1])
        XCTAssertEqual(harness.controller.virtualDisplayID, 900)
        XCTAssertTrue(harness.fake.isOn(900))
        XCTAssertFalse(harness.fake.isOn(1))
        XCTAssertTrue(harness.controller.powerHeld)
        XCTAssertTrue(harness.fake.powerHeld)
        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: false)])
        XCTAssertNil(harness.controller.errorMessage)
    }

    func testVirtualDisplayCopiesReplacedDisplayMode() async {
        let fake = FakeDisplayHardware()
        fake.addDisplay(
            id: 7,
            active: true,
            pointWidth: 1920,
            pointHeight: 1200,
            isHiDPI: false,
            size: CGSize(width: 500, height: 320)
        )
        let clock = FakeClock()
        let controller = DisplayController(
            displaySystem: fake,
            virtualSystem: fake,
            restoreGuard: fake,
            power: fake,
            clock: clock.makeClock()
        )
        await controller.perform(.turnAllOff)

        guard case .virtualCreated(let request)? = fake.log.first else {
            return XCTFail("expected a virtual display request")
        }
        XCTAssertEqual(request.pointWidth, 1920)
        XCTAssertEqual(request.pointHeight, 1200)
        XCTAssertFalse(request.isHiDPI)
        XCTAssertEqual(request.refreshRate, 60)
        XCTAssertEqual(request.sizeInMillimeters, CGSize(width: 500, height: 320))
    }

    func testVirtualDisplayCreateFailureLeavesPhysicalOn() async {
        let harness = makeHarness()
        harness.fake.virtualCreateError = FakeError("virtual display unavailable")
        await harness.controller.perform(.turnAllOff)

        XCTAssertTrue(harness.fake.isOn(1))
        XCTAssertTrue(harness.controller.offIDs.isEmpty)
        XCTAssertNil(harness.controller.virtualDisplayID)
        XCTAssertNil(harness.fake.firstIndex(of: .disabled(1)))
        XCTAssertNil(harness.fake.firstIndex(of: .guardStarted))
        XCTAssertFalse(harness.controller.powerHeld)
        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: true)])
    }

    func testVirtualDisplayTimeoutLeavesPhysicalOn() async {
        let harness = makeHarness(displayIDs: [(1, true)], virtualActivationPolls: nil)
        await harness.controller.perform(.turnAllOff)

        XCTAssertTrue(harness.fake.isOn(1))
        XCTAssertTrue(harness.controller.offIDs.isEmpty)
        XCTAssertNil(harness.controller.virtualDisplayID)
        XCTAssertNotNil(harness.fake.firstIndex(of: .virtualReleased))
        XCTAssertNil(harness.fake.firstIndex(of: .disabled(1)))
        XCTAssertFalse(harness.controller.powerHeld)
        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertEqual(harness.clock.now, 5.0, accuracy: 0.02)
    }

    func testGuardStartFailureLeavesPhysicalOn() async {
        let harness = makeHarness()
        harness.fake.guardStartError = FakeError("guard refused")
        await harness.controller.perform(.turnAllOff)

        XCTAssertTrue(harness.fake.isOn(1))
        XCTAssertTrue(harness.controller.offIDs.isEmpty)
        XCTAssertNil(harness.controller.virtualDisplayID)
        XCTAssertNotNil(harness.fake.firstIndex(of: .virtualReleased))
        XCTAssertNil(harness.fake.firstIndex(of: .disabled(1)))
        XCTAssertFalse(harness.controller.powerHeld)
        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: true)])
    }

    func testGuardRecordFailureLeavesPhysicalOn() async {
        let harness = makeHarness()
        harness.fake.guardRecordError = FakeError("pipe closed")
        await harness.controller.perform(.turnAllOff)

        XCTAssertTrue(harness.fake.isOn(1))
        XCTAssertTrue(harness.controller.offIDs.isEmpty)
        XCTAssertNil(harness.controller.virtualDisplayID)
        XCTAssertNil(harness.fake.firstIndex(of: .disabled(1)))
        XCTAssertNotNil(harness.fake.firstIndex(of: .virtualReleased))
        XCTAssertNotNil(harness.controller.errorMessage)
    }

    func testDisableFailureReleasesVirtualDisplay() async {
        let harness = makeHarness()
        harness.fake.disableError = FakeError("CGError 1001")
        await harness.controller.perform(.turnAllOff)

        XCTAssertTrue(harness.fake.isOn(1))
        XCTAssertTrue(harness.controller.offIDs.isEmpty)
        XCTAssertNil(harness.controller.virtualDisplayID)
        XCTAssertNil(harness.fake.virtualID)
        XCTAssertNotNil(harness.fake.firstIndex(of: .virtualReleased))
        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertFalse(harness.controller.powerHeld)
        XCTAssertEqual(harness.fake.guardSet, [])
        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: true)])
    }

    func testSecondActiveDisplayMeansNoVirtualDisplay() async {
        let harness = makeHarness(displayIDs: [(1, true), (2, true)])
        await harness.controller.perform(.setDisplay(1, on: false))

        XCTAssertNil(harness.controller.virtualDisplayID)
        XCTAssertEqual(harness.fake.count(of: .virtualReleased), 0)
        XCTAssertNil(harness.fake.log.first { if case .virtualCreated = $0 { return true } else { return false } })
        XCTAssertFalse(harness.fake.isOn(1))
        XCTAssertTrue(harness.fake.isOn(2))
        XCTAssertEqual(harness.controller.offIDs, [1])
        XCTAssertEqual(harness.fake.guardSet, [1])
        XCTAssertTrue(harness.controller.powerHeld)
        XCTAssertEqual(
            harness.controller.rows,
            [DisplayRow(id: 1, name: "Display 1", isOn: false), DisplayRow(id: 2, name: "Display 2", isOn: true)]
        )

        // Turning off the last active display creates the virtual display right before it.
        await harness.controller.perform(.setDisplay(2, on: false))
        let created = harness.fake.log.firstIndex { if case .virtualCreated = $0 { return true } else { return false } }
        let disabledSecond = harness.fake.firstIndex(of: .disabled(2))
        XCTAssertNotNil(created)
        XCTAssertNotNil(disabledSecond)
        XCTAssertLessThan(created!, disabledSecond!)
        XCTAssertEqual(harness.controller.offIDs, [1, 2])
        XCTAssertEqual(harness.fake.guardSet, [1, 2])
        XCTAssertEqual(harness.controller.rows.map { $0.isOn }, [false, false])
    }

    func testPowerAssertionFailureIsReported() async {
        let harness = makeHarness()
        harness.fake.powerError = FakeError("IOReturn 1")
        await harness.controller.perform(.turnAllOff)

        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertFalse(harness.controller.powerHeld)
        XCTAssertFalse(harness.fake.isOn(1))
        XCTAssertEqual(harness.controller.offIDs, [1])
        harness.controller.dismissError()
        XCTAssertNil(harness.controller.errorMessage)
    }

    func testObservationFailureIsReportedAndBlocksTurnOff() async {
        let harness = makeHarness()
        harness.fake.observeFailure = true

        harness.controller.startObserving()
        XCTAssertNotNil(harness.controller.errorMessage)

        // Turning off is refused while display changes cannot be watched.
        await harness.controller.perform(.turnAllOff)
        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertTrue(harness.fake.isOn(1))
        XCTAssertTrue(harness.controller.offIDs.isEmpty)
        XCTAssertNil(harness.controller.virtualDisplayID)
        XCTAssertNil(harness.fake.firstIndex(of: .guardStarted))
        XCTAssertFalse(harness.controller.powerHeld)
        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: true)])

        // Once registration works, turning off is allowed again.
        harness.fake.observeFailure = false
        await harness.controller.perform(.turnAllOff)
        XCTAssertFalse(harness.fake.isOn(1))
        XCTAssertEqual(harness.controller.offIDs, [1])
        XCTAssertNil(harness.controller.errorMessage)
    }

    // MARK: Turn on

    func testTurnOnReleasesVirtualOnlyAfterPhysicalIsActive() async {
        let harness = makeHarness()
        await harness.controller.perform(.turnAllOff)
        harness.fake.enableActivationPolls = 3
        await harness.controller.perform(.turnAllOn)

        let enabled = harness.fake.firstIndex(of: .enabled(1))
        let activated = harness.fake.firstIndex(of: .activated(1))
        let guardCleared = harness.fake.firstIndex(of: .guardRecorded([]))
        let released = harness.fake.firstIndex(of: .virtualReleased)
        XCTAssertNotNil(enabled)
        XCTAssertNotNil(activated)
        XCTAssertNotNil(guardCleared)
        XCTAssertNotNil(released)
        XCTAssertLessThan(enabled!, activated!)
        XCTAssertLessThan(activated!, guardCleared!)
        XCTAssertLessThan(guardCleared!, released!)

        XCTAssertNil(harness.controller.virtualDisplayID)
        XCTAssertTrue(harness.controller.offIDs.isEmpty)
        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: true)])
        XCTAssertFalse(harness.controller.powerHeld)
        XCTAssertNil(harness.controller.errorMessage)
        XCTAssertEqual(harness.fake.guardSet, [])
    }

    func testRestoreTimeoutKeepsVirtualDisplayAndReportsError() async {
        let harness = makeHarness()
        await harness.controller.perform(.turnAllOff)
        harness.fake.neverActivateOnEnable = [1]
        let before = harness.clock.now
        await harness.controller.perform(.turnAllOn)

        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertEqual(harness.controller.virtualDisplayID, 900)
        XCTAssertTrue(harness.fake.isOn(900))
        XCTAssertEqual(harness.controller.offIDs, [1])
        XCTAssertNil(harness.fake.firstIndex(of: .virtualReleased))
        XCTAssertTrue(harness.controller.powerHeld)
        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: false)])
        XCTAssertEqual(harness.clock.now - before, 5.0, accuracy: 0.02)
        XCTAssertEqual(harness.fake.guardSet, [1])
    }

    func testSlowEnableKeepsRowAndRestoreSetUntilDisplayReturns() async {
        let harness = makeHarness()
        await harness.controller.perform(.turnAllOff)
        harness.fake.neverActivateOnEnable = [1]

        // Enable returned nil but the display did not come active: it is still
        // attached to the system and must stay off, remembered and guarded.
        await harness.controller.perform(.turnAllOn)
        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertTrue(harness.fake.isAttached(1))
        XCTAssertEqual(harness.controller.offIDs, [1])
        XCTAssertEqual(harness.fake.guardSet, [1])
        XCTAssertEqual(harness.controller.virtualDisplayID, 900)

        // A reconcile after the timeout must not drop the row, the off state or the guard set.
        await harness.controller.reconcile()
        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: false)])
        XCTAssertEqual(harness.controller.offIDs, [1])
        XCTAssertEqual(harness.fake.guardSet, [1])
        XCTAssertEqual(harness.controller.virtualDisplayID, 900)
        XCTAssertTrue(harness.controller.powerHeld)

        // Once the display can come back, on still enables it and releases the virtual display.
        harness.fake.neverActivateOnEnable = []
        await harness.controller.perform(.turnAllOn)
        XCTAssertTrue(harness.fake.isOn(1))
        XCTAssertTrue(harness.controller.offIDs.isEmpty)
        XCTAssertEqual(harness.fake.guardSet, [])
        XCTAssertNil(harness.controller.virtualDisplayID)
        XCTAssertNil(harness.controller.errorMessage)
    }

    func testEnableFailureKeepsVirtualDisplayAndReportsError() async {
        let harness = makeHarness()
        await harness.controller.perform(.turnAllOff)
        harness.fake.enableError = FakeError("CGError 1001")
        await harness.controller.perform(.turnAllOn)

        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertEqual(harness.controller.virtualDisplayID, 900)
        XCTAssertEqual(harness.controller.offIDs, [1])
        XCTAssertNil(harness.fake.firstIndex(of: .virtualReleased))
        XCTAssertTrue(harness.controller.powerHeld)
        XCTAssertEqual(harness.fake.guardSet, [1])
    }

    func testToggleAllBothWays() async {
        let harness = makeHarness()
        await harness.controller.perform(.toggleAll)

        XCTAssertFalse(harness.fake.isOn(1))
        XCTAssertEqual(harness.controller.offIDs, [1])
        XCTAssertEqual(harness.controller.virtualDisplayID, 900)
        XCTAssertTrue(harness.controller.anyDisplayOff)
        XCTAssertTrue(harness.controller.powerHeld)

        await harness.controller.perform(.toggleAll)
        XCTAssertTrue(harness.fake.isOn(1))
        XCTAssertTrue(harness.controller.offIDs.isEmpty)
        XCTAssertNil(harness.controller.virtualDisplayID)
        XCTAssertFalse(harness.controller.anyDisplayOff)
        XCTAssertFalse(harness.controller.powerHeld)
        XCTAssertNil(harness.controller.errorMessage)
    }

    func testSingleDisplaySwitchTurnsOnAndOff() async {
        let harness = makeHarness()
        await harness.controller.perform(.setDisplay(1, on: false))
        XCTAssertEqual(harness.controller.offIDs, [1])
        await harness.controller.perform(.setDisplay(1, on: true))
        XCTAssertTrue(harness.fake.isOn(1))
        XCTAssertTrue(harness.controller.offIDs.isEmpty)
        XCTAssertNil(harness.controller.virtualDisplayID)
    }

    // MARK: Reality changes

    func testDisplayReturningByItselfFollowsReality() async {
        let harness = makeHarness()
        await harness.controller.perform(.turnAllOff)
        XCTAssertEqual(harness.controller.offIDs, [1])

        harness.fake.returnByItself(1)
        await harness.controller.reconcile()

        XCTAssertTrue(harness.controller.offIDs.isEmpty)
        XCTAssertNil(harness.controller.virtualDisplayID)
        XCTAssertNil(harness.fake.virtualID)
        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: true)])
        XCTAssertFalse(harness.controller.powerHeld)
        XCTAssertNil(harness.controller.errorMessage)
    }

    func testUnpluggedOffDisplayKeepsRowAndRestoreSetUntilEnabled() async {
        let harness = makeHarness()
        await harness.controller.perform(.turnAllOff)

        // A remove event for a dark display cannot be told apart from our own
        // disable, so the row, the off state and the guard set are kept.
        harness.fake.unplug(1)
        await harness.controller.reconcile()

        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: false)])
        XCTAssertEqual(harness.controller.offIDs, [1])
        XCTAssertEqual(harness.fake.guardSet, [1])
        XCTAssertEqual(harness.controller.virtualDisplayID, 900)
        XCTAssertTrue(harness.fake.isOn(900))
        XCTAssertTrue(harness.controller.powerHeld)
        XCTAssertNil(harness.controller.errorMessage)

        // Turning it on is refused and no other physical display is usable, so
        // the display is never forgotten and the virtual display stays.
        await harness.controller.perform(.turnAllOn)
        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertEqual(harness.controller.offIDs, [1])
        XCTAssertEqual(harness.fake.guardSet, [1])
        XCTAssertEqual(harness.controller.virtualDisplayID, 900)
        XCTAssertTrue(harness.fake.isOn(900))
        XCTAssertTrue(harness.controller.powerHeld)
    }

    func testRefusedEnableNeverForgetsTheOnlyDisplay() async {
        let harness = makeHarness()
        await harness.controller.perform(.turnAllOff)
        harness.fake.enableError = FakeError("CGError 1001")

        await harness.controller.perform(.turnAllOn)
        await harness.controller.reconcile()
        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: false)])
        XCTAssertEqual(harness.fake.guardSet, [1])

        harness.fake.enableError = nil
        await harness.controller.perform(.turnAllOn)
        XCTAssertTrue(harness.fake.isOn(1))
        XCTAssertEqual(harness.fake.guardSet, [])
        XCTAssertNil(harness.controller.virtualDisplayID)
    }

    func testTransientRefusalIsRetriedWithoutAnError() async {
        let harness = makeHarness()
        await harness.controller.perform(.turnAllOff)
        harness.fake.refuseEnables = 2

        await harness.controller.perform(.turnAllOn)
        XCTAssertTrue(harness.fake.isOn(1))
        XCTAssertNil(harness.controller.errorMessage)
    }

    func testUnpluggedOffDisplayIsDroppedWhenAnotherDisplayIsUsable() async {
        let harness = makeHarness(displayIDs: [(1, true), (2, true)])
        await harness.controller.perform(.setDisplay(1, on: false))
        harness.fake.unplug(1)

        await harness.controller.perform(.turnAllOn)
        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 2, name: "Display 2", isOn: true)])
        XCTAssertEqual(harness.fake.guardSet, [])
    }

    func testUnpluggingLastActiveDisplayTurnsEverythingOn() async {
        let harness = makeHarness(displayIDs: [(1, true), (2, true)])
        await harness.controller.perform(.setDisplay(1, on: false))
        XCTAssertNil(harness.controller.virtualDisplayID)

        harness.fake.unplug(2)
        await harness.controller.reconcile()

        XCTAssertTrue(harness.controller.offIDs.isEmpty)
        XCTAssertTrue(harness.fake.isOn(1))
        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: true)])
        XCTAssertNil(harness.controller.virtualDisplayID)
        XCTAssertFalse(harness.controller.powerHeld)
        XCTAssertNil(harness.controller.errorMessage)
    }

    func testUnpluggingActiveDisplayAndEnableTimeoutCreatesVirtualFallback() async {
        let harness = makeHarness(displayIDs: [(1, true), (2, true)])
        await harness.controller.perform(.setDisplay(1, on: false))
        XCTAssertNil(harness.controller.virtualDisplayID)
        harness.fake.neverActivateOnEnable = [1]

        harness.fake.unplug(2)
        await harness.controller.reconcile()

        // Enabling the off display timed out and no virtual display existed:
        // a virtual display is created as a fallback and the error is shown.
        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertEqual(harness.controller.virtualDisplayID, 900)
        XCTAssertTrue(harness.fake.isOn(900))
        XCTAssertEqual(harness.controller.offIDs, [1])
        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: false)])
        XCTAssertEqual(harness.fake.guardSet, [1])
        XCTAssertTrue(harness.controller.powerHeld)

        // The display can still be turned on later; then the virtual display is released.
        harness.fake.neverActivateOnEnable = []
        await harness.controller.perform(.turnAllOn)
        XCTAssertTrue(harness.fake.isOn(1))
        XCTAssertNil(harness.controller.virtualDisplayID)
        XCTAssertTrue(harness.controller.offIDs.isEmpty)
        XCTAssertFalse(harness.controller.powerHeld)
    }

    func testUnpluggingActiveDisplayAndEnableFailureCreatesVirtualFallback() async {
        let harness = makeHarness(displayIDs: [(1, true), (2, true)])
        await harness.controller.perform(.setDisplay(1, on: false))
        harness.fake.enableError = FakeError("CGError 1001")

        harness.fake.unplug(2)
        await harness.controller.reconcile()

        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertEqual(harness.controller.virtualDisplayID, 900)
        XCTAssertTrue(harness.fake.isOn(900))
        XCTAssertEqual(harness.controller.offIDs, [1])
        XCTAssertEqual(harness.controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: false)])
        XCTAssertTrue(harness.controller.powerHeld)
    }

    func testVirtualDisplaysAreNeverListedAsPhysical() async {
        let fake = FakeDisplayHardware()
        fake.addDisplay(id: 1, active: true)
        fake.addDisplay(id: 500, name: "Other Virtual", active: true, virtual: true)
        let clock = FakeClock()
        let controller = DisplayController(
            displaySystem: fake,
            virtualSystem: fake,
            restoreGuard: fake,
            power: fake,
            clock: clock.makeClock()
        )
        XCTAssertEqual(controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: true)])

        await controller.reconcile()
        XCTAssertEqual(controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: true)])

        await controller.perform(.turnAllOff)
        XCTAssertEqual(controller.rows, [DisplayRow(id: 1, name: "Display 1", isOn: false)])
        XCTAssertEqual(controller.virtualDisplayID, 900)
        XCTAssertFalse(controller.rows.contains { $0.id == 500 || $0.id == 900 })
    }

    // MARK: Reconfiguration gate

    func testGateNotifiesExternalChangesImmediately() {
        let gate = ReconfigurationGate()
        let remove = CGDisplayChangeSummaryFlags(rawValue: 1 << 5)
        let begin = CGDisplayChangeSummaryFlags(rawValue: 1 << 0)
        XCTAssertEqual(gate.action(forDisplay: 1, flags: remove, at: 10), .notifyNow)
        XCTAssertEqual(gate.action(forDisplay: 1, flags: begin, at: 10.1), .ignore)
        XCTAssertEqual(gate.action(forDisplay: 1, flags: remove, at: 10.2), .notifyNow)
    }

    func testGateDefersAndCoalescesOwnChangeCallbacks() {
        let gate = ReconfigurationGate(settleWindow: 1.0)
        let remove = CGDisplayChangeSummaryFlags(rawValue: 1 << 5)

        // A change we drive: its callbacks are deferred, never dropped.
        gate.beginOwnChange(display: 1, at: 0)
        XCTAssertEqual(gate.action(forDisplay: 1, flags: remove, at: 0.01), .notifyDeferred)
        // A second callback in the same window, for another display, is coalesced.
        XCTAssertEqual(gate.action(forDisplay: 2, flags: remove, at: 0.02), .ignore)
        gate.endOwnChange(display: 1, at: 0.03)
        // Still coalesced while the deferred delivery is on its way.
        XCTAssertEqual(gate.deferralDelay, 1.05, accuracy: 0.0001)
        XCTAssertEqual(gate.action(forDisplay: 1, flags: remove, at: 0.5), .ignore)
        // The scheduled delivery fires and resets the coalescing flag.
        gate.deferredNotificationDelivered()
        // Another own callback inside the window schedules a fresh deferred reconcile.
        XCTAssertEqual(gate.action(forDisplay: 1, flags: remove, at: 0.6), .notifyDeferred)
        gate.deferredNotificationDelivered()
        // After the window, external changes go through immediately.
        XCTAssertEqual(gate.action(forDisplay: 1, flags: remove, at: 2.0), .notifyNow)
        // A display we just changed is still deferred; an untouched one is not.
        gate.beginOwnChange(display: 3, at: 3.0)
        gate.endOwnChange(display: 3, at: 3.01)
        XCTAssertEqual(gate.action(forDisplay: 3, flags: remove, at: 3.5), .notifyDeferred)
        gate.deferredNotificationDelivered()
        XCTAssertEqual(gate.action(forDisplay: 2, flags: remove, at: 3.6), .notifyNow)
    }

    // MARK: Quit

    func testQuitRestoresAllDisplays() async {
        let harness = makeHarness(displayIDs: [(1, true), (2, true)])
        await harness.controller.perform(.turnAllOff)
        XCTAssertEqual(harness.controller.offIDs, [1, 2])
        XCTAssertNotNil(harness.controller.virtualDisplayID)

        await harness.controller.restoreAllForQuit()

        XCTAssertTrue(harness.controller.offIDs.isEmpty)
        XCTAssertTrue(harness.fake.isOn(1))
        XCTAssertTrue(harness.fake.isOn(2))
        XCTAssertNil(harness.controller.virtualDisplayID)
        XCTAssertFalse(harness.controller.powerHeld)
        XCTAssertTrue(harness.fake.guardSet.isEmpty)
        XCTAssertNotNil(harness.fake.firstIndex(of: .guardShutdown))
        XCTAssertNotNil(harness.fake.firstIndex(of: .virtualReleased))
        XCTAssertNil(harness.controller.errorMessage)
    }

    func testQuitIsBoundedByFiveSeconds() async {
        let harness = makeHarness()
        await harness.controller.perform(.turnAllOff)
        harness.fake.neverActivateOnEnable = [1]
        let before = harness.clock.now

        await harness.controller.restoreAllForQuit()

        XCTAssertEqual(harness.clock.now - before, 5.0, accuracy: 0.02)
        XCTAssertEqual(harness.controller.offIDs, [1])
        XCTAssertEqual(harness.controller.virtualDisplayID, 900)
        XCTAssertNotNil(harness.controller.errorMessage)
        XCTAssertNotNil(harness.fake.firstIndex(of: .guardShutdown))

        // Commands after quitting has begun are ignored.
        await harness.controller.perform(.turnAllOn)
        XCTAssertEqual(harness.controller.offIDs, [1])
    }

    // MARK: Overlap, commands, errors

    func testOverlappingCommandsAreIgnoredDuringTransition() async {
        let harness = makeHarness(displayIDs: [(1, true)], virtualActivationPolls: 4)
        harness.clock.yieldOnSleep = true

        let first = Task { await harness.controller.perform(.turnAllOff) }
        var spins = 0
        while !harness.controller.isBusy && spins < 1000 {
            await Task.yield()
            spins += 1
        }
        XCTAssertTrue(harness.controller.isBusy)

        // These arrive while the first command waits for the virtual display.
        await harness.controller.perform(.toggleAll)
        await harness.controller.perform(.turnAllOn)
        harness.controller.enqueue(.turnAllOn)
        await first.value
        await Task.yield()

        XCTAssertEqual(harness.fake.count(of: .virtualCreated(VirtualDisplayRequest(pointWidth: 2560, pointHeight: 1440, isHiDPI: true, refreshRate: 60, sizeInMillimeters: CGSize(width: 597, height: 336)))), 1)
        XCTAssertEqual(harness.fake.count(of: .disabled(1)), 1)
        XCTAssertEqual(harness.fake.count(of: .enabled(1)), 0)
        XCTAssertEqual(harness.controller.offIDs, [1])
        XCTAssertFalse(harness.controller.isBusy)
        XCTAssertNil(harness.controller.errorMessage)
    }

    func testUnknownDisplayFlagIsNotTrue() {
        XCTAssertTrue(isTrueDisplayFlag(1))
        XCTAssertFalse(isTrueDisplayFlag(0))
        XCTAssertFalse(isTrueDisplayFlag(-1))
    }

    func testPlaceholderAndOwnDisplayAreVirtual() {
        XCTAssertTrue(isVirtualDisplay(vendor: 0x4C46, model: 1))
        XCTAssertTrue(isVirtualDisplay(vendor: 0x756E_6B6E, model: 0x7669_7274))
        XCTAssertFalse(isVirtualDisplay(vendor: 0x756E_6B6E, model: 1))
        XCTAssertFalse(isVirtualDisplay(vendor: 0x10AC, model: 0x42E2))
    }

    func testExactlyOneCopyIsFirst() {
        let early = Date(timeIntervalSince1970: 1)
        let late = Date(timeIntervalSince1970: 2)
        XCTAssertTrue(InstanceForwarder.startedEarlier((early, 9), than: (late, 1)))
        XCTAssertFalse(InstanceForwarder.startedEarlier((late, 1), than: (early, 9)))
        XCTAssertTrue(InstanceForwarder.startedEarlier((early, 1), than: (early, 2)))
        XCTAssertFalse(InstanceForwarder.startedEarlier((early, 2), than: (early, 1)))
        XCTAssertTrue(InstanceForwarder.startedEarlier((early, 9), than: (nil, 1)))
    }

    func testURLCommands() {
        XCTAssertEqual(LumoffCommand(url: URL(string: "lumoff://on")!), .turnAllOn)
        XCTAssertEqual(LumoffCommand(url: URL(string: "lumoff://off")!), .turnAllOff)
        XCTAssertEqual(LumoffCommand(url: URL(string: "lumoff://toggle")!), .toggleAll)
        XCTAssertEqual(LumoffCommand(url: URL(string: "lumoff://ON")!), .turnAllOn)
        XCTAssertNil(LumoffCommand(url: URL(string: "lumoff://unknown")!))
        XCTAssertNil(LumoffCommand(url: URL(string: "https://on")!))
    }

    func testEveryErrorHasAMessage() {
        let errors: [LumoffError] = [
            .privateAPIMissing,
            .beginConfiguration(.failure),
            .configureFailed(.failure),
            .completeConfiguration(.failure),
            .virtualDisplayUnavailable,
            .virtualDisplayRejected,
            .powerAssertion(1),
            .guardExecutableMissing,
            .guardLaunchFailed("launch failed"),
            .guardWriteFailed("write failed"),
            .guardNotRunning
        ]
        for error in errors {
            let description = error.errorDescription
            XCTAssertNotNil(description)
            XCTAssertFalse(description?.isEmpty ?? true)
        }
    }

    // MARK: Guard lines

    func testGuardLineEncodingAndParsing() {
        XCTAssertEqual(RestoreGuard.encode([3, 1, 2]), "1,2,3")
        XCTAssertEqual(RestoreGuard.encode([]), "")
        XCTAssertEqual(RestoreGuard.parse(line: "1,2,3"), [1, 2, 3])
        XCTAssertEqual(RestoreGuard.parse(line: " 4 , 7 "), [4, 7])
        XCTAssertEqual(RestoreGuard.parse(line: ""), [])
        XCTAssertEqual(RestoreGuard.parse(line: "   "), [])
        XCTAssertEqual(RestoreGuard.parse(line: ",,,"), [])
        XCTAssertEqual(RestoreGuard.parse(line: "abc,5,-1,6x"), [5])
        XCTAssertEqual(RestoreGuard.parse(line: "42\r"), [42])
    }

    func testGuardLineReaderKeepsOnlyFullLines() {
        var reader = GuardLineReader()
        XCTAssertEqual(reader.append(Data("1,2".utf8)), [])
        XCTAssertEqual(reader.append(Data("\n3".utf8)), ["1,2"])
        XCTAssertEqual(reader.append(Data("\n\n4\n5".utf8)), ["3", "", "4"])
        // "5" is a partial line and never counts as a complete line.
        XCTAssertEqual(reader.append(Data()), [])
    }
}

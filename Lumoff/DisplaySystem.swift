import AppKit
import CoreGraphics
import Darwin
import Foundation
import IOKit.pwr_mgt

// MARK: - Shared types and protocols

/// A display as CoreGraphics reports it at one moment.
struct DisplaySnapshot: Equatable, Sendable {
    let id: CGDirectDisplayID
    let name: String
    let isActive: Bool
    let isVirtual: Bool
    let pointWidth: Int
    let pointHeight: Int
    let isHiDPI: Bool
    let sizeInMillimeters: CGSize
}

enum LumoffError: LocalizedError {
    case privateAPIMissing
    case beginConfiguration(CGError)
    case configureFailed(CGError)
    case completeConfiguration(CGError)
    case virtualDisplayUnavailable
    case virtualDisplayRejected
    case powerAssertion(IOReturn)
    case guardExecutableMissing
    case guardLaunchFailed(String)
    case guardWriteFailed(String)
    case guardNotRunning

    var errorDescription: String? {
        switch self {
        case .privateAPIMissing:
            return String(localized: "CGSConfigureDisplayEnabled is not available")
        case .beginConfiguration(let code), .configureFailed(let code), .completeConfiguration(let code):
            return "CGError \(code.rawValue)"
        case .virtualDisplayUnavailable:
            return String(localized: "CGVirtualDisplay is not available")
        case .virtualDisplayRejected:
            return String(localized: "CGVirtualDisplay rejected the settings")
        case .powerAssertion(let code):
            return "IOReturn \(code)"
        case .guardExecutableMissing:
            return String(localized: "the app executable was not found")
        case .guardLaunchFailed(let message), .guardWriteFailed(let message):
            return message
        case .guardNotRunning:
            return String(localized: "the restore guard is not running")
        }
    }
}

/// Physical displays, their on/off state, and reconfiguration events.
protocol DisplaySystem: AnyObject {
    /// Displays CoreGraphics reports as online, including virtual displays
    /// flagged with `isVirtual`. Displays that are disabled can be absent;
    /// use `isAttached` to tell a disabled display from an unplugged one.
    func onlineDisplays() -> [DisplaySnapshot]
    /// True while the display is connected, including while it is disabled.
    func isAttached(_ id: CGDirectDisplayID) -> Bool
    func isActive(_ id: CGDirectDisplayID) -> Bool
    /// Turns one display off or on. Returns nil on success.
    func setEnabled(_ id: CGDirectDisplayID, _ enabled: Bool) -> Error?
    /// Stops treating a disabled display as attached.
    func forget(_ id: CGDirectDisplayID)
    /// Starts reporting display changes that `setEnabled` did not cause.
    /// Returns false when the system refuses the callback registration.
    @discardableResult
    func startObserving(_ onChange: @escaping () -> Void) -> Bool
    func stopObserving()
}

struct VirtualDisplayRequest: Equatable, Sendable {
    let pointWidth: Int
    let pointHeight: Int
    let isHiDPI: Bool
    let refreshRate: Double
    let sizeInMillimeters: CGSize
}

protocol VirtualDisplaySystem: AnyObject {
    /// Creates a virtual display and returns its display ID.
    func create(_ request: VirtualDisplayRequest) throws -> CGDirectDisplayID
    func isActive(_ id: CGDirectDisplayID) -> Bool
    /// Tears the virtual display down.
    func destroy()
}

protocol RestoreGuardControlling: AnyObject {
    var isRunning: Bool { get }
    /// Starts the guard process. Throws when it cannot start.
    func start() throws
    /// Writes the full set of disabled display IDs as one line.
    func record(disabledIDs: Set<CGDirectDisplayID>) throws
    /// Closes the guard's input so it sees EOF.
    func shutdown()
}

protocol PowerAsserting: AnyObject {
    /// Holds assertions against idle system sleep and idle display sleep.
    func acquire() -> Error?
    func release()
}

/// Reads the display predicates of CoreGraphics. For an ID the system no longer
/// knows they return -1, so only 1 means true.
func isTrueDisplayFlag(_ value: boolean_t) -> Bool {
    value == 1
}

/// True for the display Lumoff creates and for the placeholder macOS adds for a
/// moment when no display is left (vendor "unkn", model "virt").
func isVirtualDisplay(vendor: UInt32, model: UInt32) -> Bool {
    vendor == LiveDisplaySystem.virtualVendorID || (vendor == 0x756E_6B6E && model == 0x7669_7274)
}

// MARK: - Reconfiguration gate

/// Flag bits of CGDisplayChangeSummaryFlags (the C names are not imported into Swift).
private enum DisplayChangeFlag {
    static let beginConfiguration = CGDisplayChangeSummaryFlags(rawValue: 1 << 0)
}

/// Decides when a display reconfiguration callback reaches the app.
/// Callbacks caused by Lumoff's own configuration are deferred past the
/// settle window and coalesced, never dropped: a real change inside that
/// window (for example another display unplugged) still gets a reconcile.
final class ReconfigurationGate {
    enum Action: Equatable {
        case ignore
        case notifyNow
        case notifyDeferred
    }

    private let settleWindow: TimeInterval
    private var ownChangeDepth = 0
    private var lastOwnChange: [CGDirectDisplayID: TimeInterval] = [:]
    private var deferredPending = false

    init(settleWindow: TimeInterval = 1.0) {
        self.settleWindow = settleWindow
    }

    /// Delay after which a deferred notification should be delivered.
    var deferralDelay: TimeInterval {
        settleWindow + 0.05
    }

    func beginOwnChange(display: CGDirectDisplayID, at time: TimeInterval) {
        ownChangeDepth += 1
        lastOwnChange[display] = time
    }

    func endOwnChange(display: CGDirectDisplayID, at time: TimeInterval) {
        ownChangeDepth = max(0, ownChangeDepth - 1)
        lastOwnChange[display] = time
    }

    func action(forDisplay display: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags, at time: TimeInterval) -> Action {
        if flags.contains(DisplayChangeFlag.beginConfiguration) { return .ignore }
        let isOwnChange = ownChangeDepth > 0 || {
            guard let last = lastOwnChange[display] else { return false }
            return time - last < settleWindow
        }()
        guard isOwnChange else {
            deferredPending = false
            return .notifyNow
        }
        guard !deferredPending else { return .ignore }
        deferredPending = true
        return .notifyDeferred
    }

    /// The delayed delivery fired; the next own-change callback schedules again.
    func deferredNotificationDelivered() {
        deferredPending = false
    }
}

// MARK: - Live display system

private let lumoffReconfigurationCallback: CGDisplayReconfigurationCallBack = { display, flags, userInfo in
    guard let userInfo else { return }
    let system = Unmanaged<LiveDisplaySystem>.fromOpaque(userInfo).takeUnretainedValue()
    system.reconfigurationHappened(display: display, flags: flags)
}

final class LiveDisplaySystem: DisplaySystem {
    private typealias ConfigureEnabledFunction = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError

    /// Vendor ID of the virtual display Lumoff creates.
    static let virtualVendorID: UInt32 = 0x4C46

    private static let configureEnabled: ConfigureEnabledFunction? = {
        // Resolve from the loaded process image; nil means the private call is missing.
        guard let handle = dlopen(nil, RTLD_NOW),
              let symbol = dlsym(handle, "CGSConfigureDisplayEnabled") else { return nil }
        return unsafeBitCast(symbol, to: ConfigureEnabledFunction.self)
    }()

    private let lock = NSLock()
    /// Displays disabled by Lumoff, kept until they are seen active again.
    /// A remove callback cannot tell an unplug from a disable, so an entry
    /// stays attached and stays in the restore set until it returns.
    private var disabledSnapshots: [CGDirectDisplayID: DisplaySnapshot] = [:]
    private var gate = ReconfigurationGate()
    private var deferredScheduled = false
    private var onChange: (() -> Void)?
    private var observing = false

    deinit {
        stopObserving()
    }

    // MARK: DisplaySystem

    func onlineDisplays() -> [DisplaySnapshot] {
        Self.onlineIDs().compactMap { makeSnapshot($0) }
    }

    func isAttached(_ id: CGDirectDisplayID) -> Bool {
        if isTrueDisplayFlag(CGDisplayIsOnline(id)) { return true }
        lock.lock()
        defer { lock.unlock() }
        return disabledSnapshots[id] != nil
    }

    func isActive(_ id: CGDirectDisplayID) -> Bool {
        guard isTrueDisplayFlag(CGDisplayIsActive(id)) else { return false }
        // Clear the remembered entry only once the display really is active.
        lock.lock()
        disabledSnapshots[id] = nil
        lock.unlock()
        return true
    }

    func setEnabled(_ id: CGDirectDisplayID, _ enabled: Bool) -> Error? {
        guard let configure = Self.configureEnabled else { return LumoffError.privateAPIMissing }
        let snapshotBefore = enabled ? nil : makeSnapshot(id)

        lock.lock()
        gate.beginOwnChange(display: id, at: CFAbsoluteTimeGetCurrent())
        lock.unlock()

        var failure: Error?
        var rawConfiguration: CGDisplayConfigRef?
        let begin = CGBeginDisplayConfiguration(&rawConfiguration)
        if begin != .success || rawConfiguration == nil {
            failure = LumoffError.beginConfiguration(begin)
        } else if let configuration = rawConfiguration {
            let configureResult = configure(configuration, id, enabled)
            if configureResult != .success {
                CGCancelDisplayConfiguration(configuration)
                failure = LumoffError.configureFailed(configureResult)
            } else {
                let scope: CGConfigureOption = enabled ? .forSession : .forAppOnly
                let complete = CGCompleteDisplayConfiguration(configuration, scope)
                if complete != .success {
                    failure = LumoffError.completeConfiguration(complete)
                }
            }
        }

        lock.lock()
        gate.endOwnChange(display: id, at: CFAbsoluteTimeGetCurrent())
        // An enable, successful or refused, keeps the entry until isActive sees the
        // display active or the controller decides to forget it.
        if failure == nil, !enabled, let snapshotBefore {
            disabledSnapshots[id] = snapshotBefore
        }
        lock.unlock()
        return failure
    }

    func forget(_ id: CGDirectDisplayID) {
        lock.lock()
        disabledSnapshots[id] = nil
        lock.unlock()
    }

    @discardableResult
    func startObserving(_ onChange: @escaping () -> Void) -> Bool {
        lock.lock()
        self.onChange = onChange
        let alreadyObserving = observing
        gate = ReconfigurationGate()
        observing = true
        lock.unlock()
        guard !alreadyObserving else { return true }
        let registered = CGDisplayRegisterReconfigurationCallback(
            lumoffReconfigurationCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
        guard registered == .success else {
            lock.lock()
            observing = false
            self.onChange = nil
            lock.unlock()
            return false
        }
        return true
    }

    func stopObserving() {
        lock.lock()
        let wasObserving = observing
        observing = false
        onChange = nil
        gate = ReconfigurationGate()
        lock.unlock()
        if wasObserving {
            CGDisplayRemoveReconfigurationCallback(
                lumoffReconfigurationCallback,
                Unmanaged.passUnretained(self).toOpaque()
            )
        }
    }

    // MARK: Reconfiguration

    func reconfigurationHappened(display: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let action = gate.action(forDisplay: display, flags: flags, at: now)
        let handler = onChange
        lock.unlock()

        switch action {
        case .ignore:
            return
        case .notifyNow:
            guard let handler else { return }
            DispatchQueue.main.async {
                handler()
            }
        case .notifyDeferred:
            scheduleDeferredNotification()
        }
    }

    /// Delivers a coalesced reconcile after the settle window of our own change.
    private func scheduleDeferredNotification() {
        lock.lock()
        if deferredScheduled || onChange == nil {
            lock.unlock()
            return
        }
        deferredScheduled = true
        let delay = gate.deferralDelay
        lock.unlock()

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.deferredScheduled = false
            self.gate.deferredNotificationDelivered()
            let handler = self.onChange
            self.lock.unlock()
            handler?()
        }
    }

    // MARK: Snapshots

    private func makeSnapshot(_ id: CGDirectDisplayID) -> DisplaySnapshot? {
        guard isTrueDisplayFlag(CGDisplayIsOnline(id)) else { return nil }
        var pointWidth = 0
        var pointHeight = 0
        var pixelWidth = 0
        if let mode = CGDisplayCopyDisplayMode(id) {
            pointWidth = mode.width
            pointHeight = mode.height
            pixelWidth = mode.pixelWidth
        } else {
            // CGDisplayCopyDisplayMode returns NULL for virtual displays.
            pointWidth = CGDisplayPixelsWide(id)
            pointHeight = CGDisplayPixelsHigh(id)
            pixelWidth = pointWidth
        }
        let isHiDPI = pointWidth > 0 && pixelWidth > pointWidth
        let millimeters = CGDisplayScreenSize(id)
        let isActive = isTrueDisplayFlag(CGDisplayIsActive(id))
        if isActive {
            lock.lock()
            disabledSnapshots[id] = nil
            lock.unlock()
        }
        return DisplaySnapshot(
            id: id,
            name: displayName(for: id),
            isActive: isActive,
            isVirtual: isVirtualDisplay(vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id)),
            pointWidth: pointWidth,
            pointHeight: pointHeight,
            isHiDPI: isHiDPI,
            sizeInMillimeters: CGSize(width: millimeters.width, height: millimeters.height)
        )
    }

    private func displayName(for id: CGDirectDisplayID) -> String {
        if Thread.isMainThread {
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            if let screen = NSScreen.screens.first(where: { ($0.deviceDescription[key] as? NSNumber)?.uint32Value == id }),
               !screen.localizedName.isEmpty {
                return screen.localizedName
            }
        }
        return String(localized: "Display") + " \(id)"
    }

    private static func onlineIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }
}

// MARK: - Live virtual display

final class LiveVirtualDisplaySystem: VirtualDisplaySystem {
    private var display: CGVirtualDisplay?

    func create(_ request: VirtualDisplayRequest) throws -> CGDirectDisplayID {
        destroy()
        guard let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? CGVirtualDisplayDescriptor.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? CGVirtualDisplayMode.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? CGVirtualDisplaySettings.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? CGVirtualDisplay.Type
        else {
            throw LumoffError.virtualDisplayUnavailable
        }

        let scale = request.isHiDPI ? 2 : 1
        let descriptor = (descriptorClass as NSObject.Type).init() as! CGVirtualDisplayDescriptor
        descriptor.queue = DispatchQueue.main
        descriptor.name = "Lumoff Virtual Display"
        descriptor.maxPixelsWide = UInt32(max(request.pointWidth, 1) * scale)
        descriptor.maxPixelsHigh = UInt32(max(request.pointHeight, 1) * scale)
        descriptor.vendorID = LiveDisplaySystem.virtualVendorID
        descriptor.productID = 1
        descriptor.serialNum = 1
        let pointWidth = max(request.pointWidth, 1)
        let pointHeight = max(request.pointHeight, 1)
        let millimeters = request.sizeInMillimeters
        descriptor.sizeInMillimeters = CGSize(
            width: millimeters.width > 0 ? millimeters.width : CGFloat(pointWidth) * 25.4 / 72.0,
            height: millimeters.height > 0 ? millimeters.height : CGFloat(pointHeight) * 25.4 / 72.0
        )

        let mode = modeClass.init(
            width: UInt32(pointWidth),
            height: UInt32(pointHeight),
            refreshRate: request.refreshRate
        )
        let settings = (settingsClass as NSObject.Type).init() as! CGVirtualDisplaySettings
        settings.hiDPI = request.isHiDPI ? 1 : 0
        settings.modes = [mode]

        guard let virtual = displayClass.init(descriptor: descriptor) else {
            throw LumoffError.virtualDisplayUnavailable
        }
        guard virtual.apply(settings) else {
            throw LumoffError.virtualDisplayRejected
        }
        display = virtual
        return virtual.displayID
    }

    func isActive(_ id: CGDirectDisplayID) -> Bool {
        isTrueDisplayFlag(CGDisplayIsActive(id))
    }

    func destroy() {
        display = nil
    }
}

// MARK: - Live power assertions

final class LivePowerAssertions: PowerAsserting {
    private var systemAssertion: IOPMAssertionID = 0
    private var displayAssertion: IOPMAssertionID = 0
    private var held = false

    func acquire() -> Error? {
        guard !held else { return nil }
        let reason = "Lumoff keeps the Mac reachable while a display is off" as CFString
        var systemID: IOPMAssertionID = 0
        let systemResult = IOPMAssertionCreateWithName(
            "NoIdleSleepAssertion" as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &systemID
        )
        guard systemResult == kIOReturnSuccess else {
            return LumoffError.powerAssertion(systemResult)
        }
        var displayID: IOPMAssertionID = 0
        let displayResult = IOPMAssertionCreateWithName(
            "NoDisplaySleepAssertion" as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &displayID
        )
        guard displayResult == kIOReturnSuccess else {
            IOPMAssertionRelease(systemID)
            return LumoffError.powerAssertion(displayResult)
        }
        systemAssertion = systemID
        displayAssertion = displayID
        held = true
        return nil
    }

    func release() {
        guard held else { return }
        IOPMAssertionRelease(systemAssertion)
        IOPMAssertionRelease(displayAssertion)
        systemAssertion = 0
        displayAssertion = 0
        held = false
    }
}

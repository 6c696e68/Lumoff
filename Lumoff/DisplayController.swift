import Combine
import CoreGraphics
import Foundation

// MARK: - Commands and rows

enum LumoffCommand: Equatable, Sendable {
    case turnAllOn
    case turnAllOff
    case toggleAll
    case setDisplay(CGDirectDisplayID, on: Bool)
    case toggleDisplay(CGDirectDisplayID)

    /// Maps lumoff://on, lumoff://off and lumoff://toggle to a command.
    init?(url: URL) {
        guard url.scheme?.lowercased() == "lumoff" else { return nil }
        switch url.host?.lowercased() {
        case "on": self = .turnAllOn
        case "off": self = .turnAllOff
        case "toggle": self = .toggleAll
        default: return nil
        }
    }
}

struct DisplayRow: Identifiable, Equatable, Sendable {
    let id: CGDirectDisplayID
    let name: String
    let isOn: Bool
}

struct DisplayRecord: Equatable, Sendable {
    let id: CGDirectDisplayID
    let name: String
    let pointWidth: Int
    let pointHeight: Int
    let isHiDPI: Bool
    let sizeInMillimeters: CGSize

    init(snapshot: DisplaySnapshot) {
        id = snapshot.id
        name = snapshot.name
        pointWidth = snapshot.pointWidth
        pointHeight = snapshot.pointHeight
        isHiDPI = snapshot.isHiDPI
        sizeInMillimeters = snapshot.sizeInMillimeters
    }
}

/// Time source for the bounded waits, injectable so tests never sleep.
struct TransitionClock {
    var now: () -> TimeInterval
    var sleep: (TimeInterval) async -> Void

    static let live = TransitionClock(
        now: { CFAbsoluteTimeGetCurrent() },
        sleep: { interval in
            guard interval > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
    )
}

struct TransitionTimeouts {
    /// Limit for a virtual display or a physical display to become active.
    var activation: TimeInterval = 5.0
    /// Limit for restoring every display on quit.
    var quit: TimeInterval = 5.0
    var pollInterval: TimeInterval = 0.05
    /// Pause after the virtual display is active, before the physical one goes off.
    var virtualSettle: TimeInterval = 0.5
    /// Pause between enable attempts that the system refused.
    var enableRetry: TimeInterval = 0.3
    var enableAttempts = 3
}

// MARK: - Controller

@MainActor
final class DisplayController: ObservableObject {
    @Published private(set) var rows: [DisplayRow] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var isBusy = false

    private let displaySystem: DisplaySystem
    private let virtualSystem: VirtualDisplaySystem
    private let restoreGuard: RestoreGuardControlling
    private let power: PowerAsserting
    private let clock: TransitionClock
    private let timeouts: TransitionTimeouts

    private var records: [DisplayRecord] = []
    /// Displays that are off because Lumoff turned them off.
    private(set) var offIDs: Set<CGDirectDisplayID> = []
    private(set) var virtualDisplayID: CGDirectDisplayID?
    private(set) var powerHeld = false
    private var needsReconcile = false
    private var isObserving = false
    private var isQuitting = false

    init(
        displaySystem: DisplaySystem,
        virtualSystem: VirtualDisplaySystem,
        restoreGuard: RestoreGuardControlling,
        power: PowerAsserting,
        clock: TransitionClock = .live,
        timeouts: TransitionTimeouts = TransitionTimeouts()
    ) {
        self.displaySystem = displaySystem
        self.virtualSystem = virtualSystem
        self.restoreGuard = restoreGuard
        self.power = power
        self.clock = clock
        self.timeouts = timeouts

        for snapshot in displaySystem.onlineDisplays() where !snapshot.isVirtual {
            records.append(DisplayRecord(snapshot: snapshot))
        }
        rebuildRows()
    }

    var anyDisplayOff: Bool {
        rows.contains { !$0.isOn }
    }

    var needsRestoreOnQuit: Bool {
        isBusy || !offIDs.isEmpty || virtualDisplayID != nil
    }

    // MARK: Entry points

    func startObserving() {
        guard !isObserving else { return }
        if !ensureObservingLocked() {
            presentError(String(localized: "Lumoff could not watch for display changes, so displays stay on."))
        }
    }

    /// Registers the reconfiguration callback. Turning displays off is refused
    /// while this fails, because display changes could no longer be noticed.
    private func ensureObservingLocked() -> Bool {
        if isObserving { return true }
        let started = displaySystem.startObserving { [weak self] in
            Task { @MainActor [weak self] in
                await self?.reconcile()
            }
        }
        if started {
            isObserving = true
        }
        return started
    }

    /// Queues a command from the panel, the hotkey or a URL. Overlapping
    /// commands are ignored while a transition is running.
    func enqueue(_ command: LumoffCommand) {
        guard !isBusy, !isQuitting else { return }
        Task { @MainActor [weak self] in
            await self?.perform(command)
        }
    }

    func perform(_ command: LumoffCommand) async {
        guard !isBusy, !isQuitting else { return }
        isBusy = true
        errorMessage = nil
        await execute(command)
        isBusy = false
        await runPendingReconcileIfNeeded()
    }

    /// Brings the rows in line with what the displays really report.
    func reconcile() async {
        guard !isQuitting else { return }
        guard !isBusy else {
            needsReconcile = true
            return
        }
        isBusy = true
        await reconcileLocked()
        isBusy = false
        await runPendingReconcileIfNeeded()
    }

    /// Turns every display on before the app exits, bounded by the quit limit.
    func restoreAllForQuit() async {
        isQuitting = true
        let deadline = clock.now() + timeouts.quit
        while isBusy && clock.now() < deadline {
            let remaining = deadline - clock.now()
            await clock.sleep(min(timeouts.pollInterval, max(remaining, 0)))
        }
        if !isBusy {
            isBusy = true
            await turnAllOnLocked(deadline: deadline)
            isBusy = false
        }
        restoreGuard.shutdown()
    }

    func shutdown() {
        restoreGuard.shutdown()
    }

    func showError(_ message: String) {
        presentError(message)
    }

    func dismissError() {
        errorMessage = nil
    }

    // MARK: Command execution (isBusy is true)

    private func execute(_ command: LumoffCommand) async {
        switch command {
        case .turnAllOn:
            await turnAllOnLocked(deadline: clock.now() + timeouts.activation)
        case .turnAllOff:
            await turnAllOffLocked(ids: nil)
        case .toggleAll:
            if offIDs.isEmpty {
                await turnAllOffLocked(ids: nil)
            } else {
                await turnAllOnLocked(deadline: clock.now() + timeouts.activation)
            }
        case .setDisplay(let id, let on):
            if on {
                await turnAllOnLocked(ids: [id], deadline: clock.now() + timeouts.activation)
            } else {
                await turnAllOffLocked(ids: [id])
            }
        case .toggleDisplay(let id):
            if offIDs.contains(id) {
                await turnAllOnLocked(ids: [id], deadline: clock.now() + timeouts.activation)
            } else {
                await turnAllOffLocked(ids: [id])
            }
        }
    }

    private func runPendingReconcileIfNeeded() async {
        while needsReconcile && !isQuitting {
            needsReconcile = false
            isBusy = true
            await reconcileLocked()
            isBusy = false
        }
    }

    // MARK: Turn off

    private func turnAllOffLocked(ids: Set<CGDirectDisplayID>?) async {
        guard ensureObservingLocked() else {
            presentError(String(localized: "Lumoff could not watch for display changes, so displays stay on."))
            rebuildRows()
            return
        }
        let targets = records.filter { record in
            guard !offIDs.contains(record.id) else { return false }
            guard let ids else { return true }
            return ids.contains(record.id)
        }

        for record in targets {
            let id = record.id
            guard !offIDs.contains(id) else { continue }
            guard displaySystem.isAttached(id) else {
                records.removeAll { $0.id == id }
                continue
            }

            // Create the virtual display first when removing this display would
            // leave no other active display to keep the desktop usable.
            if !hasOtherActiveDisplay(excluding: id) {
                let ready = await ensureVirtualDisplayLocked(for: record)
                guard ready else { continue }
            }

            // The guard must know the new full set before the display goes off.
            let newOff = offIDs.union([id])
            do {
                try restoreGuard.start()
                try restoreGuard.record(disabledIDs: newOff)
            } catch {
                presentError(
                    String(localized: "The restore guard could not start, so no display was turned off."),
                    detail: error.localizedDescription
                )
                releaseVirtualIfUnneeded()
                releasePowerIfUnneeded()
                rebuildRows()
                return
            }

            if let error = displaySystem.setEnabled(id, false) {
                presentError(
                    String(localized: "Could not turn off the display."),
                    detail: "\(record.name): \(error.localizedDescription)"
                )
                // The guard line includes a display that is still on; rewrite the real set.
                recordGuardSet()
                releaseVirtualIfUnneeded()
                releasePowerIfUnneeded()
                continue
            }

            offIDs.insert(id)
            acquirePowerIfNeeded()
        }

        releaseVirtualIfUnneeded()
        releasePowerIfUnneeded()
        rebuildRows()
    }

    private func hasOtherActiveDisplay(excluding id: CGDirectDisplayID) -> Bool {
        if let virtualDisplayID, virtualSystem.isActive(virtualDisplayID) {
            return true
        }
        return hasOtherActivePhysical(excluding: id)
    }

    private func hasOtherActivePhysical(excluding id: CGDirectDisplayID) -> Bool {
        records.contains { other in
            other.id != id && !offIDs.contains(other.id) && displaySystem.isActive(other.id)
        }
    }

    private func ensureVirtualDisplayLocked(for record: DisplayRecord) async -> Bool {
        if let virtualDisplayID, virtualSystem.isActive(virtualDisplayID) {
            return true
        }
        if virtualDisplayID != nil {
            releaseVirtual()
        }

        let request = VirtualDisplayRequest(
            pointWidth: record.pointWidth,
            pointHeight: record.pointHeight,
            isHiDPI: record.isHiDPI,
            refreshRate: 60,
            sizeInMillimeters: record.sizeInMillimeters
        )
        let virtualID: CGDirectDisplayID
        do {
            virtualID = try virtualSystem.create(request)
        } catch {
            presentError(
                String(localized: "The virtual display could not be created, so the display stays on."),
                detail: error.localizedDescription
            )
            return false
        }

        let deadline = clock.now() + timeouts.activation
        let active = await waitUntil(deadline: deadline) {
            self.virtualSystem.isActive(virtualID)
        }
        if active {
            await clock.sleep(timeouts.virtualSettle)
        }
        guard active, virtualSystem.isActive(virtualID) else {
            virtualSystem.destroy()
            presentError(String(localized: "The virtual display did not become active in time, so the display stays on."))
            return false
        }
        virtualDisplayID = virtualID
        return true
    }

    // MARK: Turn on

    private func turnAllOnLocked(ids: Set<CGDirectDisplayID>? = nil, deadline: TimeInterval) async {
        let offBefore = offIDs
        let targets = (ids ?? offIDs).intersection(offIDs)
        guard !targets.isEmpty else {
            releaseVirtualIfUnneeded()
            releasePowerIfUnneeded()
            rebuildRows()
            return
        }

        var lastRecorded: Set<CGDirectDisplayID>?
        var attempted: [CGDirectDisplayID] = []
        for id in targets.sorted() {
            if let error = await enableWithRetry(id, deadline: deadline) {
                presentError(
                    String(localized: "Could not turn on the display."),
                    detail: "\(name(for: id)): \(error.localizedDescription)"
                )
                // A refused enable cannot tell an unplugged display from a dark one.
                // Drop it only while another physical display is usable; otherwise
                // keep the row and the restore entry so on, quit and the guard retry.
                if hasOtherActivePhysical(excluding: id) {
                    forgetDisplay(id)
                }
            } else {
                attempted.append(id)
            }
        }

        if !attempted.isEmpty {
            let waiting = attempted
            _ = await waitUntil(deadline: deadline) {
                waiting.allSatisfy { self.displaySystem.isActive($0) }
            }
            for id in attempted {
                if displaySystem.isActive(id) {
                    offIDs.remove(id)
                    // Write the reduced set only after an enable is confirmed.
                    lastRecorded = offIDs
                    recordGuardSet()
                } else {
                    presentError(
                        String(localized: "The display did not come back in time."),
                        detail: name(for: id)
                    )
                    // Keep the row and the restore entry; a later on or quit retries.
                }
            }
        }

        if offIDs != offBefore, restoreGuard.isRunning, lastRecorded != offIDs {
            recordGuardSet()
        }

        releaseVirtualIfUnneeded()
        releasePowerIfUnneeded()
        rebuildRows()
    }

    private func enableWithRetry(_ id: CGDirectDisplayID, deadline: TimeInterval) async -> Error? {
        var failure = displaySystem.setEnabled(id, true)
        var attempts = 1
        while failure != nil, attempts < timeouts.enableAttempts, clock.now() < deadline {
            await clock.sleep(timeouts.enableRetry)
            failure = displaySystem.setEnabled(id, true)
            attempts += 1
        }
        return failure
    }

    /// Drops a display that is off and no longer reachable.
    private func forgetDisplay(_ id: CGDirectDisplayID) {
        displaySystem.forget(id)
        offIDs.remove(id)
        records.removeAll { $0.id == id }
    }

    // MARK: Reconcile with reality

    private func reconcileLocked() async {
        let offBefore = offIDs
        let online = displaySystem.onlineDisplays().filter { !$0.isVirtual && $0.id != virtualDisplayID }
        let onlineIDs = Set(online.map { $0.id })

        // Displays that are no longer online and no longer attached were unplugged.
        for record in records where !onlineIDs.contains(record.id) && !displaySystem.isAttached(record.id) {
            records.removeAll { $0.id == record.id }
            offIDs.remove(record.id)
        }

        // Merge what is online now. Existing rows keep their place.
        for snapshot in online {
            let record = DisplayRecord(snapshot: snapshot)
            if let index = records.firstIndex(where: { $0.id == snapshot.id }) {
                records[index] = record
            } else {
                records.append(record)
            }
            if snapshot.isActive {
                // A disabled display became active by itself: state follows reality.
                offIDs.remove(snapshot.id)
            }
        }

        let detachedOff = offIDs.filter { !onlineIDs.contains($0) && !displaySystem.isAttached($0) }
        for id in detachedOff {
            offIDs.remove(id)
            records.removeAll { $0.id == id }
        }

        let activePhysical = records.filter { !offIDs.contains($0.id) && displaySystem.isActive($0.id) }.count
        let virtualActive = virtualDisplayID.map { virtualSystem.isActive($0) } ?? false

        if offIDs.isEmpty {
            if virtualDisplayID != nil {
                if activePhysical > 0 || !virtualActive {
                    releaseVirtual()
                    releasePowerIfUnneeded()
                } else {
                    // No physical display is active and none was unplugged while off
                    // requiring a turn-on: the virtual display is the usable display.
                    acquirePowerIfNeeded()
                }
            } else {
                releasePowerIfUnneeded()
            }
        } else if activePhysical == 0 && !virtualActive {
            // No usable display remains: turn everything on. If that brings no
            // display back, fall back to a virtual display so the Mac stays reachable.
            let fallbackRecord = records.first { offIDs.contains($0.id) } ?? records.first
            await turnAllOnLocked(deadline: clock.now() + timeouts.activation)
            let anyActivePhysical = records.contains { !offIDs.contains($0.id) && displaySystem.isActive($0.id) }
            let virtualNowActive = virtualDisplayID.map { virtualSystem.isActive($0) } ?? false
            if !anyActivePhysical && !virtualNowActive, let fallbackRecord {
                if await ensureVirtualDisplayLocked(for: fallbackRecord) {
                    acquirePowerIfNeeded()
                    if errorMessage == nil {
                        presentError(String(localized: "No usable display remained, so a virtual display kept the Mac reachable."))
                    }
                }
            }
        } else {
            acquirePowerIfNeeded()
        }

        // Keep the guard's last line equal to the real off set after reality changes.
        if offIDs != offBefore, restoreGuard.isRunning {
            recordGuardSet()
        }
        rebuildRows()
    }

    // MARK: Helpers

    private func waitUntil(deadline: TimeInterval, check: () -> Bool) async -> Bool {
        while true {
            if check() { return true }
            let remaining = deadline - clock.now()
            if remaining <= 0 { return false }
            await clock.sleep(min(timeouts.pollInterval, remaining))
            if Task.isCancelled { return false }
        }
    }

    private func releaseVirtualIfUnneeded() {
        guard virtualDisplayID != nil, offIDs.isEmpty else { return }
        let activePhysical = records.contains { !offIDs.contains($0.id) && displaySystem.isActive($0.id) }
        guard activePhysical else { return }
        releaseVirtual()
    }

    private func releaseVirtual() {
        virtualSystem.destroy()
        virtualDisplayID = nil
    }

    private func acquirePowerIfNeeded() {
        guard !powerHeld else { return }
        if let error = power.acquire() {
            presentError(String(localized: "Could not keep the Mac awake."), detail: error.localizedDescription)
        } else {
            powerHeld = true
        }
    }

    private func releasePowerIfUnneeded() {
        guard offIDs.isEmpty, virtualDisplayID == nil, powerHeld else { return }
        power.release()
        powerHeld = false
    }

    private func recordGuardSet() {
        do {
            try restoreGuard.record(disabledIDs: offIDs)
        } catch {
            presentError(String(localized: "The restore guard stopped responding."), detail: error.localizedDescription)
        }
    }

    private func name(for id: CGDirectDisplayID) -> String {
        records.first { $0.id == id }?.name ?? (String(localized: "Display") + " \(id)")
    }

    private func presentError(_ message: String, detail: String? = nil) {
        let full = detail.map { "\(message) (\($0))" } ?? message
        if let existing = errorMessage, !existing.isEmpty {
            if !existing.contains(full) {
                errorMessage = existing + "\n" + full
            }
        } else {
            errorMessage = full
        }
    }

    private func rebuildRows() {
        rows = records.map { DisplayRow(id: $0.id, name: $0.name, isOn: !offIDs.contains($0.id)) }
    }
}

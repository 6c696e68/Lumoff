import AppKit
import SwiftUI

@main
enum LumoffMain {
    static func main() {
        if CommandLine.arguments.contains("--guard") {
            RestoreGuard.runGuardProcess()
        }
        LumoffApp.main()
    }
}

struct LumoffApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuView(controller: appDelegate.controller)
        } label: {
            MenuBarLabel(controller: appDelegate.controller)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Template menu bar glyphs from the asset catalog: a monitor with an on/off
/// switch. Filled screen when all displays are on, outlined when any is off.
struct MenuBarLabel: View {
    @ObservedObject var controller: DisplayController

    var body: some View {
        Image(controller.anyDisplayOff ? "MenuBarOff" : "MenuBarOn")
            .renderingMode(.template)
            .accessibilityLabel(Text(controller.anyDisplayOff ? "Displays are off" : "Displays are on"))
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller: DisplayController
    private var hotKey: HotKey?
    private var isTerminating = false
    private lazy var forwarder = InstanceForwarder()

    override init() {
        controller = DisplayController(
            displaySystem: LiveDisplaySystem(),
            virtualSystem: LiveVirtualDisplaySystem(),
            restoreGuard: RestoreGuard(),
            power: LivePowerAssertions()
        )
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Only the first copy owns the displays. A later copy passes its URL on and
        // exits, so lumoff://on always reaches the copy that turned a display off.
        if forwarder.isSecondary {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                NSApp.terminate(nil)
            }
            return
        }
        forwarder.receive { [weak controller] command in
            controller?.enqueue(command)
        }
        controller.startObserving()

        let hotKey = HotKey.toggleAll { [weak controller] in
            controller?.enqueue(.toggleAll)
        }
        if hotKey.register() {
            self.hotKey = hotKey
        } else {
            controller.showError(String(localized: "The global hotkey could not be registered."))
        }

        Task { @MainActor in
            await controller.reconcile()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard let command = LumoffCommand(url: url) else { continue }
            if forwarder.isSecondary {
                forwarder.forward(url)
            } else {
                controller.enqueue(command)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isTerminating { return .terminateLater }
        guard controller.needsRestoreOnQuit else {
            controller.shutdown()
            return .terminateNow
        }
        isTerminating = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.controller.restoreAllForQuit()
            sender.reply(toApplicationShouldTerminate: true)
            self.isTerminating = false
        }
        return .terminateLater
    }
}

import AppKit
import ServiceManagement
import SwiftUI

/// Launch at login through SMAppService.mainApp.
@MainActor
final class LoginItemModel: ObservableObject {
    @Published var isEnabled: Bool
    @Published var errorMessage: String?

    init() {
        isEnabled = SMAppService.mainApp.status == .enabled
    }

    func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            isEnabled = SMAppService.mainApp.status == .enabled
            errorMessage = nil
        } catch {
            isEnabled = SMAppService.mainApp.status == .enabled
            errorMessage = String(localized: "Could not update launch at login.")
                + " (\(error.localizedDescription))"
        }
    }
}

struct MenuView: View {
    @ObservedObject var controller: DisplayController
    @StateObject private var loginItem = LoginItemModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            displaySection
            if let message = controller.errorMessage ?? loginItem.errorMessage {
                Divider()
                errorRow(message)
            }
            Divider()
            footerSection
        }
        .frame(width: 300)
    }

    private var displaySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if controller.rows.isEmpty {
                Text("No displays found")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(controller.rows) { row in
                    HStack(spacing: 10) {
                        Text(row.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 12)
                        Toggle(
                            row.name,
                            isOn: Binding(
                                get: { row.isOn },
                                set: { newValue in controller.enqueue(.setDisplay(row.id, on: newValue)) }
                            )
                        )
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .disabled(controller.isBusy)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func errorRow(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                controller.dismissError()
                loginItem.errorMessage = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Dismiss"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var footerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "keyboard")
                    .foregroundStyle(.secondary)
                Text("Toggle all: ⌃⌥⌘D")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Toggle(
                "Launch at login",
                isOn: Binding(
                    get: { loginItem.isEnabled },
                    set: { newValue in loginItem.setEnabled(newValue) }
                )
            )
            Button("Quit Lumoff") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

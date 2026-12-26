import SwiftUI
import AppKit

struct MenuBarView: View {
    @EnvironmentObject var session: DictationSession
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var permissions: PermissionsManager
    @EnvironmentObject var loginItem: LoginItemManager
    @EnvironmentObject var appDelegate: AppDelegate

    var body: some View {
        statusSection
        Divider()
        hotkeySection
        Divider()
        permissionsSection
        Divider()
        modelSection
        Divider()
        languageFilterSection
        Divider()
        loginItemSection
        Divider()
        actionsSection
        Divider()
        Text(versionText)
        Button("Quit sheeptun") {
            NSApplication.shared.terminate(nil)
        }
    }

    /// The git tag, e.g. `v0.3.1` or `v0.3.1-dirty`. It has its own Info.plist key because macOS
    /// allows only numbers in `CFBundleShortVersionString`. `build.sh` fills it in; Xcode does not.
    private var versionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "GitVersion") as? String ?? ""
        return version.isEmpty ? "Version: built in Xcode" : "Version \(version)"
    }

    @ViewBuilder
    private var statusSection: some View {
        // Just the state. No transcription preview and no error text: failures are reported
        // by notification, the menu is not a log.
        Label(session.state.displayName, systemImage: session.state.systemImageName)
    }

    @ViewBuilder
    private var hotkeySection: some View {
        Label("Hotkey: \(settings.hotkey.displayString)", systemImage: "keyboard")
        if appDelegate.hotkeyStatus != .active {
            Text("Hotkey listener: \(appDelegate.hotkeyStatus.displayLabel)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var permissionsSection: some View {
        Menu("Permissions") {
            permissionItem("Microphone", status: permissions.microphoneStatus) {
                permissions.openMicrophoneSettings()
            }

            accessibilityPermissionItem

            Divider()
            Button("Refresh Status") {
                permissions.checkAllPermissions()
                loginItem.refresh()
            }
        }
    }

    @ViewBuilder
    private var accessibilityPermissionItem: some View {
        let status = permissions.accessibilityStatus
        Menu("Accessibility: \(status.displayLabel)") {
            if status != .granted {
                // No "show the prompt" item: the app raises the system prompt itself at launch.
                Button("Open System Settings…") {
                    permissions.openAccessibilitySettings()
                }
                Divider()
                Text("The hotkey activates by itself once access is granted.")
                    .foregroundStyle(.secondary)
            } else if appDelegate.hotkeyStatus == .refused {
                Text("Granted, but the system refused the event tap.")
                    .foregroundStyle(.secondary)
                Button("Try Again") {
                    appDelegate.setupHotkey()
                }
            } else {
                Text("Granted ✓")
            }
        }
    }

    @ViewBuilder
    private func permissionItem(
        _ name: String,
        status: PermissionStatus,
        openSettings: @escaping () -> Void
    ) -> some View {
        Menu("\(name): \(status.displayLabel)") {
            // No "request" item: the permission is requested at launch. Once the user has
            // answered, System Settings is the only way back.
            if status != .granted {
                Button("Open System Settings…") { openSettings() }
            }
        }
    }

    @ViewBuilder
    private var modelSection: some View {
        Label(session.modelState.displayName, systemImage: session.modelState.systemImage)
        if case .failed(let message) = session.modelState {
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
            Button("Retry") {
                Task { await session.retryModelPreparation() }
            }
        }
    }

    @ViewBuilder
    private var languageFilterSection: some View {
        let currentName = settings.languageFilterCode
            .flatMap { code in AppSettings.availableLanguageFilters.first { $0.code == code }?.name }
            ?? "None"
        Menu("Language filter: \(currentName)") {
            Button("None (disabled)") {
                settings.languageFilterCode = nil
            }
            Divider()
            ForEach(AppSettings.availableLanguageFilters, id: \.code) { lang in
                Button(lang.name) {
                    settings.languageFilterCode = lang.code
                }
            }
        }
    }

    @ViewBuilder
    private var loginItemSection: some View {
        Button(loginItem.isEnabled ? "Launch at Login ✓" : "Launch at Login") {
            loginItem.setEnabled(!loginItem.isEnabled)
        }
        if loginItem.needsApproval {
            Text("Approve sheeptun under Login Items & Extensions to enable it")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Open Login Items…") {
                loginItem.openLoginItemsSettings()
            }
        } else if loginItem.isUnavailable {
            Text("Launch at login is unavailable for this build")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var actionsSection: some View {
        if session.state == .idle {
            // No "Start Dictation": dictation is push-to-talk, and the menu closes on click,
            // so a recording started here could only be stopped by reopening the menu.
            if permissions.accessibilityStatus == .granted {
                Button("Re-register Hotkey") {
                    appDelegate.setupHotkey()
                }
            }
        } else if session.state == .recording {
            Button("Stop Dictation") {
                Task { await session.stopDictation() }
            }
            Button("Cancel") {
                Task { await session.cancelDictation() }
            }
        } else {
            Button("Cancel") {
                Task { await session.cancelDictation() }
            }
        }
    }
}

extension PermissionStatus {
    var displayLabel: String {
        switch self {
        case .unknown: return "Not requested"
        case .granted: return "Granted ✓"
        case .denied: return "Denied ✗"
        case .restricted: return "Restricted"
        }
    }
}

struct MenuBarIconView: View {
    @ObservedObject var session: DictationSession

    var body: some View {
        if session.state == .idle {
            Image(nsImage: menuBarAppIcon)
        } else {
            Image(systemName: session.state.systemImageName)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(iconColor)
        }
    }

    private var menuBarAppIcon: NSImage {
        let size = NSSize(width: 18, height: 18)
        guard let original = NSImage(named: NSImage.applicationIconName) else {
            return NSImage(size: size)
        }
        let resized = NSImage(size: size)
        resized.lockFocus()
        original.draw(in: NSRect(origin: .zero, size: size),
                      from: .zero,
                      operation: .copy,
                      fraction: 1.0)
        resized.unlockFocus()
        return resized
    }

    private var iconColor: Color {
        switch session.state {
        case .idle: return .primary
        case .recording: return .red
        case .processing: return .orange
        case .inserting: return .blue
        case .error: return .yellow
        }
    }
}

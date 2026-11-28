import AppKit
import Combine
import CoreServices
import ServiceManagement
import SwiftUI

@main
struct AndroidFilesApp: App {
    @NSApplicationDelegateAdaptor private var delegate: ApplicationDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        let model = delegate.model
        let showBrowser = browserWindowAction
        let _ = delegate.setBrowserWindowAction(showBrowser)
        WindowGroup("安卓文件传输", id: BrowserWindow.id, for: BrowserWindow.self) { _ in
            BrowserView()
                .environmentObject(model)
                .alert("无法更改登录时启动设置", isPresented: Binding(
                    get: { delegate.loginError != nil },
                    set: { if !$0 { delegate.loginError = nil } }
                )) {
                    Button("好", role: .cancel) { delegate.loginError = nil }
                } message: {
                    Text(delegate.loginError ?? "")
                }
                .frame(minWidth: 680, minHeight: 380)
        } defaultValue: {
            .browser
        }
        .defaultSize(width: 900, height: 575)
        .defaultLaunchBehavior(delegate.launchedAtLogin ? .suppressed : .automatic)
        .restorationBehavior(.disabled)
        .commands {
            BrowserCommands(model: model, delegate: delegate, showBrowser: showBrowser)
        }
    }

    private var browserWindowAction: () -> Void {
        { [openWindow] in
            openWindow(id: BrowserWindow.id, value: BrowserWindow.browser)
            NSApp.activate()
        }
    }
}

private enum BrowserWindow: String, Codable {
    case browser

    static let id = "android-files-browser"
}

@MainActor
private final class ApplicationDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let model = BrowserModel()
    @Published private(set) var launchedAtLogin = false
    @Published private(set) var loginStatus = SMAppService.mainApp.status
    @Published var loginError: String?

    private var showBrowser: (() -> Void)?
    private var pendingBrowserRequest = false
    private var hasLaunched = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        launchedAtLogin = isLoginEvent
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        hasLaunched = true
        model.startMonitoring { [weak self] in self?.requestBrowserWindow() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        loginStatus = SMAppService.mainApp.status
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if hasVisibleWindows { return true }
        if hasLaunched { requestBrowserWindow() }
        return false
    }

    func setBrowserWindowAction(_ action: @escaping () -> Void) {
        showBrowser = action
        if pendingBrowserRequest {
            pendingBrowserRequest = false
            Task { @MainActor in action() }
        }
    }

    private func requestBrowserWindow() {
        if let showBrowser { showBrowser() } else { pendingBrowserRequest = true }
    }

    private var isLoginEvent: Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }

    func toggleLogin() {
        let service = SMAppService.mainApp
        defer { loginStatus = service.status }
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        } catch {
            loginError = error.localizedDescription
            requestBrowserWindow()
        }
    }
}

private struct BrowserCommands: Commands {
    @ObservedObject var model: BrowserModel
    @ObservedObject var delegate: ApplicationDelegate
    @FocusedValue(\.browserSearchPresented) private var search
    @FocusedValue(\.browserMoveAvailable) private var moveAvailable
    @FocusedValue(\.browserDeleteAvailable) private var deleteAvailable
    let showBrowser: () -> Void

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if delegate.loginStatus == .requiresApproval {
                Button("在系统设置中允许登录时启动…", action: delegate.toggleLogin)
            } else {
                Toggle("登录时在后台启动", isOn: Binding(
                    get: { delegate.loginStatus == .enabled },
                    set: { _ in delegate.toggleLogin() }
                ))
            }
        }

        CommandGroup(replacing: .newItem) {
            Button("显示浏览窗口", action: showBrowser)
            Divider()
            Button("打开所选项目") { model.open(model.selection) }
                .keyboardShortcut("o")
                .disabled(search == nil || !model.canOpenSelection)
            Button("上传文件…", action: model.chooseFiles)
                .keyboardShortcut("u")
                .disabled(search == nil || !model.canUpload)
            Button("下载所选项目…") { model.chooseDownloadLocation(for: model.selection) }
                .disabled(search == nil || !model.canManageItems(model.selection))
        }

        CommandGroup(after: .pasteboard) {
            Button("移动到当前文件夹", action: model.movePendingFiles)
                .keyboardShortcut("v", modifiers: [.command, .option])
                .disabled(moveAvailable != true)
            Button("删除", role: .destructive) { model.delete(model.selection) }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(deleteAvailable != true)
        }

        CommandGroup(after: .textEditing) {
            Button("搜索当前文件夹") { search?.wrappedValue = true }
                .keyboardShortcut("f")
                .disabled(search == nil || model.folder == nil)
        }

        CommandGroup(after: .toolbar) {
            Button("后退", action: model.goBack)
                .keyboardShortcut("[")
                .disabled(search == nil || !model.canGoBack)
            Button("前进", action: model.goForward)
                .keyboardShortcut("]")
                .disabled(search == nil || !model.canGoForward)
            Button("刷新文件夹", action: model.refresh)
                .keyboardShortcut("r")
                .disabled(search == nil || model.folder == nil)
        }
    }
}

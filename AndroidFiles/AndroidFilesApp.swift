import AppKit
import SwiftUI
import UserNotifications

@main
struct AndroidFilesApp: App {
    @NSApplicationDelegateAdaptor(TransferNotificationDelegate.self) private var notificationDelegate
    @StateObject private var model = BrowserModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup("安卓文件传输", id: BrowserWindow.id, for: BrowserWindow.self) { _ in
            BrowserView()
                .environmentObject(model)
                .task { await model.monitorDevices() }
                .frame(minWidth: 680, minHeight: 380)
        } defaultValue: {
            .browser
        }
        .defaultSize(width: 900, height: 575)
        .restorationBehavior(.disabled)
        .commands {
            BrowserCommands(model: model, showBrowser: browserWindowAction)
        }
    }

    private var browserWindowAction: () -> Void {
        { [openWindow] in
            openWindow(id: BrowserWindow.id, value: BrowserWindow.browser)
            NSApp.activate()
        }
    }
}

final class TransferNotificationDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    static func post(title: String, files: Int, size: String?) {
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            let total = size ?? String(localized: "大小未知")
            content.body = String(localized: "成功传输 \(files) 个文件 · \(total)")
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            try? await center.add(request)
        }
    }
}

private enum BrowserWindow: String, Codable {
    case browser

    static let id = "android-files-browser"
}

private struct BrowserCommands: Commands {
    @ObservedObject var model: BrowserModel
    @FocusedValue(\.browserSearchPresented) private var search
    @FocusedValue(\.browserMoveAvailable) private var moveAvailable
    @FocusedValue(\.browserDeleteAvailable) private var deleteAvailable
    let showBrowser: () -> Void

    var body: some Commands {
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

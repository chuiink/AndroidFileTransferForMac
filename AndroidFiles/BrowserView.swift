import AppKit
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers

extension FocusedValues {
    @Entry var browserSearchPresented: Binding<Bool>?
    @Entry var browserMoveAvailable: Bool?
    @Entry var browserDeleteAvailable: Bool?
}

struct BrowserView: View {
    @EnvironmentObject private var model: BrowserModel
    @State private var preferredColumn: NavigationSplitViewColumn = .detail
    @State private var isSearchPresented = false
    @State private var dropTargeted = false
    @State private var tableIsAtTop: Bool?
    @State private var previewKeyMonitor: Any?
    @State private var renameID: AndroidFile.ID?
    @State private var renameText = ""
    @State private var renameSelection: TextSelection?
    @FocusState private var renameFocused: Bool

    private var canMoveHere: Bool { model.canMove && renameID == nil }

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $preferredColumn) {
            sidebar
                .navigationSplitViewColumnWidth(min: 170, ideal: 205, max: 280)
        } detail: {
            NavigationStack(path: Binding(get: { model.navigationPath }, set: model.setNavigationPath)) {
                Group {
                    if let root = model.rootFolder {
                        folderPage(root)
                    } else {
                        connectionView
                            .navigationTitle("安卓文件传输")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationDestination(for: DeviceFolder.self) { folder in
                    folderPage(folder)
                }
            }
        }
        .searchable(text: $model.query, isPresented: $isSearchPresented, prompt: "搜索当前文件夹")
        .focusedSceneValue(\.browserSearchPresented, $isSearchPresented)
        .focusedSceneValue(\.browserMoveAvailable, canMoveHere)
        .onPasteCommand(of: [UTType.fileURL]) { providers in
            guard renameID == nil else { return }
            model.acceptPaste(providers)
        }
        .onChange(of: model.folder == nil) { _, disconnected in
            if disconnected { isSearchPresented = false }
        }
        .onChange(of: model.isPreviewing) { _, isPreviewing in
            updatePreviewKeyMonitor(isPreviewing: isPreviewing)
        }
        .onChange(of: model.folder) {
            cancelRename()
            tableIsAtTop = nil
        }
        .onChange(of: model.selection) { _, selection in
            if let renameID, !selection.contains(renameID) { cancelRename() }
        }
        .onDisappear {
            updatePreviewKeyMonitor(isPreviewing: false)
            model.dismissPreview()
        }
        .alert("无法完成设备项目操作", isPresented: Binding(
            get: { model.fileAccessError != nil },
            set: { if !$0 { model.fileAccessError = nil } }
        )) {
            Button("好", role: .cancel) { model.fileAccessError = nil }
        } message: {
            Text(model.fileAccessError ?? "")
        }
        .sheet(item: $model.conflict, onDismiss: model.finishConflict) { conflict in
            ConflictView(conflict: conflict, resolve: model.answerConflict)
        }
        .alert(model.transferErrorTitle, isPresented: Binding(
            get: { model.transferError != nil },
            set: { if !$0 { model.transferError = nil } }
        )) {
            Button("好", role: .cancel) { model.transferError = nil }
        } message: {
            Text(model.transferError ?? "")
        }
    }

    private var sidebar: some View {
        List(selection: Binding(get: { model.folder?.deviceID }, set: model.selectDevice)) {
            Section("设备") {
                if model.devices.isEmpty {
                    Label("未连接设备", systemImage: "iphone")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.devices) { device in
                    NavigationLink(value: device.id) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name).lineLimit(1)
                                if device.isReady, let bytes = model.availableStorageBytes[device.id] {
                                    let gigabytes = (Double(bytes) / 1_000_000_000).formatted(.number.precision(.fractionLength(2)))
                                    Text(String(localized: "剩余 \(gigabytes) GB"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else if !device.isReady {
                                    Text(device.status).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } icon: {
                            Image(systemName: "iphone")
                        }
                    }
                    .disabled(!device.isReady)
                    .help("\(device.id.serial) · \(device.status)")
                    .contextMenu {
                        if device.isReady {
                            Button("在访达中打开") { model.showInFinder(device) }
                        }
                    }
                }
            }
            if !model.favorites.isEmpty {
                Section("收藏") {
                    ForEach(model.favorites) { favorite in
                        favoriteRow(favorite)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func favoriteRow(_ favorite: BrowserModel.FavoriteFolder) -> some View {
        let device = model.favoriteDevice(favorite)
        return Button {
            model.openFavorite(favorite)
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(favorite.title)
                        .lineLimit(1)
                    Text(device?.name ?? String(localized: "\(favorite.deviceName) · 设备不可用"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(favorite.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } icon: {
                Image(systemName: "folder")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(favorite.deviceSerial) · \(favorite.path)")
        .contextMenu {
            Button("取消收藏", systemImage: "star.slash") {
                model.removeFavorite(favorite)
            }
        }
    }

    @ToolbarContentBuilder
    private var browserToolbar: some ToolbarContent {
        ToolbarSpacer(.flexible)
        
        ToolbarItemGroup {
            Button("移动", systemImage: "square.and.arrow.up.on.square", action: model.movePendingFiles)
                .help(model.pendingMoveCount == 0
                      ? String(localized: "选中文件后按 ⌘C，或在右键菜单中选择「移动至」")
                      : String(localized: "将 \(model.pendingMoveCount) 个待移动文件移到当前文件夹"))
                .disabled(!canMoveHere)
        }
        
        ToolbarSpacer(.fixed)

        ToolbarItemGroup {
            Button("新建文件夹", systemImage: "folder.badge.plus") {
                Task {
                    if let id = await model.createFolder() { _ = beginRename([id]) }
                }
            }
            .help("在当前文件夹中创建文件夹")
            .disabled(!model.canCreateFolder || renameID != nil)
//            Button("刷新", systemImage: "arrow.clockwise", action: model.refresh)
//                .help("刷新文件夹")
        }

        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            Button("上传文件", systemImage: "square.and.arrow.up", action: model.chooseFiles)
                .help("上传文件")
                .disabled(!model.canUpload)

            Button("下载", systemImage: "square.and.arrow.down") {
                model.chooseDownloadLocation(for: model.selection)
            }
            .help("下载所选文件和文件夹到 Mac")
            .disabled(renameID != nil || !model.canManageItems(model.selection))
        }

        ToolbarSpacer(.fixed)
    }

    @ViewBuilder private var connectionView: some View {
        if let error = model.connectionError {
            ContentUnavailableView("无法连接 ADB", systemImage: "exclamationmark.triangle", description: Text(error))
        } else if model.devices.contains(where: { $0.state == "unauthorized" }) {
            ContentUnavailableView("在 Android 设备上授权", systemImage: "lock.iphone", description: Text("解锁设备，并在屏幕上允许此 Mac 进行 USB 调试。"))
        } else if !model.devices.isEmpty {
            ContentUnavailableView("设备暂不可用", systemImage: "iphone.slash", description: Text("解锁设备或重新连接 USB 数据线。"))
        } else {
            ContentUnavailableView("连接 Android 设备", systemImage: "cable.connector", description: Text("通过 USB 数据线连接设备，并在 Android 上开启 USB 调试。"))
        }
    }

    private func folderPage(_ folder: DeviceFolder) -> some View {
        folderView(folder)
            .navigationTitle(folder.title)
            .toolbar { browserToolbar }
    }

    private func folderView(_ folder: DeviceFolder) -> some View {
        let rows = model.folder == folder ? model.rows : []
        return VStack(spacing: 0) {
            ScrollViewReader { proxy in
                table(rows)
                    .onScrollGeometryChange(for: Bool.self) { geometry in
                        geometry.contentOffset.y + geometry.contentInsets.top <= 1
                    } action: { _, isAtTop in
                        guard model.folder == folder else { return }
                        tableIsAtTop = isAtTop
                    }
                    .onChange(of: renameID) { _, id in
                        if model.folder == folder, let id { proxy.scrollTo(id) }
                    }
                    .onChange(of: model.uploadScrollRequest) {
                        guard model.folder == folder, tableIsAtTop != true, let first = rows.first else { return }
                        var transaction = Transaction(animation: nil)
                        transaction.disablesAnimations = true
                        withTransaction(transaction) { proxy.scrollTo(first.id, anchor: .top) }
                    }
            }
            .overlay {
                if model.loading && rows.isEmpty {
                    ProgressView("正在读取文件夹…")
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                } else if let error = model.listingError {
                    ContentUnavailableView {
                        Label("无法读取文件夹", systemImage: "exclamationmark.folder")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("重试", action: model.refresh)
                    }
                } else if rows.isEmpty {
                    if model.query.isEmpty {
                        ContentUnavailableView("此文件夹为空", systemImage: "folder", description: Text("将 Mac 上的文件拖到此处上传。"))
                    } else {
                        ContentUnavailableView.search(text: model.query)
                    }
                }
            }
            Divider()
            pathBar(folder)
            Divider()
            statusBar(count: rows.count)
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted, perform: model.acceptDrop)
        .overlay {
            if dropTargeted && model.canUpload {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(3)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private func table(_ rows: [AndroidFile]) -> some View {
        Table(rows, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("名称", sortUsing: FileSort(field: .name)) { file in
                Label {
                    if renameID == file.id {
                        TextField("名称", text: $renameText, selection: $renameSelection)
                            .focused($renameFocused)
                            .onAppear { renameFocused = true }
                            .onSubmit(commitRename)
                            .onExitCommand(perform: cancelRename)
                    } else {
                        Text(file.name).lineLimit(1).truncationMode(.middle)
                    }
                } icon: {
                    Image(systemName: file.symbol)
                        .foregroundStyle(file.kind == .folder ? Color.accentColor : Color.secondary)
                }
                .help(file.name)
            }
            .width(min: 175, ideal: 315)
            TableColumn("添加日期", sortUsing: FileSort(field: .added)) { file in
                if let date = file.added {
                    Text(date, format: .dateTime.year().month().day().hour().minute())
                        .lineLimit(1)
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            .width(min: 116, ideal: 144)
            TableColumn("大小", sortUsing: FileSort(field: .size)) { file in
                Text(file.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—")
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 55, ideal: 77)
            TableColumn("种类", sortUsing: FileSort(field: .kind)) { file in
                Text(file.typeName).lineLimit(1)
            }
            .width(min: 63, ideal: 100)
        }
        .tableStyle(.inset)
        .alternatingRowBackgrounds()
        .focusedValue(\.browserDeleteAvailable, renameID == nil && model.canManageItems(model.selection))
        .onCopyCommand {
            guard renameID == nil else { return [] }
            model.queueMove(model.selection)
            return []
        }
        .onKeyPress(.space, phases: .down) { key in
            guard NSApp.isActive, key.modifiers.isEmpty, renameID == nil else { return .ignored }
            return model.previewSelection() ? .handled : .ignored
        }
        .onKeyPress(.return, phases: .down) { key in
            guard key.modifiers.isEmpty, renameID == nil, !model.isPreviewing else { return .ignored }
            return beginRename(model.selection) ? .handled : .ignored
        }
        .contextMenu(forSelectionType: AndroidFile.ID.self) { ids in
            if !ids.isEmpty {
                Button("打开", systemImage: "arrow.up.forward.app") { model.open(ids) }
                    .disabled(!model.canOpen(ids))
                if let applications = model.applicationsForOpening(ids) {
                    Menu("打开方式") {
                        if applications.isEmpty {
                            Button("没有可用的应用") {}
                                .disabled(true)
                        }
                        ForEach(applications, id: \.self) { application in
                            Button(FileManager.default.displayName(atPath: application.path)) {
                                model.open(ids, with: application)
                            }
                        }
                    }
                    .disabled(!model.canOpen(ids))
                }
                Button("下载…", systemImage: "square.and.arrow.down") { model.chooseDownloadLocation(for: ids) }
                    .disabled(renameID != nil || !model.canManageItems(ids))
                Button("重命名", systemImage: "pencil") { _ = beginRename(ids) }
                    .disabled(model.renameableItem(ids) == nil)
                if let favorite = model.favoriteFolder(for: ids) {
                    let isFavorite = model.isFavorite(favorite)
                    Button(isFavorite ? String(localized: "取消收藏") : String(localized: "收藏此文件夹"),
                           systemImage: isFavorite ? "star.slash" : "star") {
                        model.toggleFavorite(favorite)
                    }
                }
                if model.containsOnlyFiles(ids) {
                    Button("移动至", systemImage: "arrow.right.to.line") { model.queueMove(ids) }
                        .disabled(!model.canUpload)
                }
                Divider()
                Button("删除", systemImage: "trash", role: .destructive) { model.delete(ids) }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(renameID != nil || !model.canManageItems(ids))
            }
        } primaryAction: { ids in
            model.open(ids)
        }
    }

    private func beginRename(_ ids: Set<AndroidFile.ID>) -> Bool {
        guard let file = model.renameableItem(ids) else { return false }
        model.selection = [file.id]
        renameText = file.name
        let baseNameEnd = file.kind == .file && !(file.name as NSString).pathExtension.isEmpty
            ? file.name.lastIndex(of: ".") ?? file.name.endIndex
            : file.name.endIndex
        renameSelection = TextSelection(range: file.name.startIndex..<baseNameEnd)
        renameID = file.id
        return true
    }

    private func cancelRename() {
        renameID = nil
        renameFocused = false
    }

    private func commitRename() {
        guard let renameID else { return }
        let name = renameText
        cancelRename()
        model.rename(renameID, to: name)
    }

    private func updatePreviewKeyMonitor(isPreviewing: Bool) {
        if let previewKeyMonitor {
            NSEvent.removeMonitor(previewKeyMonitor)
            self.previewKeyMonitor = nil
        }
        guard isPreviewing else { return }
        previewKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] event in
            guard NSApp.isActive, let model, model.isPreviewing,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  let direction = event.charactersIgnoringModifiers?.unicodeScalars.first?.value,
                  let window = event.window ?? NSApp.keyWindow,
                  window === NSApp.keyWindow else { return event }
            if !model.isPreviewWindow(window), !(window is QLPreviewPanel) {
                guard window === NSApp.mainWindow,
                      (window.firstResponder as? NSTextView)?.isFieldEditor != true else { return event }
            }
            switch direction {
            case 32, 27: model.dismissPreview()
            case UInt32(NSUpArrowFunctionKey): model.movePreview(by: -1, isRepeating: event.isARepeat)
            case UInt32(NSDownArrowFunctionKey): model.movePreview(by: 1, isRepeating: event.isARepeat)
            default: return event
            }
            return nil
        }
    }

    private func pathBar(_ folder: DeviceFolder) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                let root = DeviceFolder(deviceID: folder.deviceID)
                if folder == root {
                    Label(root.title, systemImage: "internaldrive")
                } else {
                    NavigationLink(value: root) {
                        Label(root.title, systemImage: "internaldrive")
                    }
                }
                ForEach(folder.components.indices, id: \.self) { index in
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    if index == folder.components.indices.last {
                        Text(folder.components[index]).foregroundStyle(.primary)
                    } else {
                        let ancestor = DeviceFolder(deviceID: folder.deviceID, components: Array(folder.components.prefix(index + 1)))
                        NavigationLink(folder.components[index], value: ancestor)
                    }
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .background(.bar)
        .accessibilityLabel("文件夹路径")
    }

    private func statusBar(count: Int) -> some View {
        HStack(spacing: 10) {
            let selected = model.selection.count
            Text(selected > 0
                 ? String(localized: "已选择 \(selected) 项（共 \(count) 项）")
                 : String(localized: "\(count) 项"))
            Spacer(minLength: 8)
            if let transfer = model.transfer {
                if transfer.showsByteProgress {
                    transferStatus(transfer)
                } else {
                    ProgressView(value: Double(transfer.completed), total: Double(transfer.total))
                        .progressViewStyle(.linear)
                        .frame(width: 85)
                        .accessibilityLabel("批次传输进度")
                    transferItem(transfer)
                }
            } else if model.receivingFiles {
                Text("正在读取待上传的文件…")
            } else if let summary = model.transferSummary, !model.preparingFiles {
                Text(summary)
            } else if let status = model.fileAccessStatus {
                if model.preparingFiles { ProgressView().controlSize(.small) }
                Text(status)
            } else if model.pendingMoveCount > 0 {
                Text("待移动 \(model.pendingMoveCount) 个文件")
            } else if model.canUpload {
                Text("拖入文件以上传")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private func transferStatus(_ transfer: BrowserModel.Transfer) -> some View {
        let totalBytes = transfer.totalBytes.map { max($0, transfer.transferredBytes) }
        let transferred = BrowserModel.Transfer.formattedSize(transfer.transferredBytes)
        let total = totalBytes.map(BrowserModel.Transfer.formattedSize) ?? String(localized: "—")
        return VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 12) {
                transferItem(transfer)
                Text(String(localized: "已传输 \(transferred) / \(total)"))
                    .monospacedDigit()
                    .fixedSize(horizontal: true, vertical: false)
            }
            Group {
                if let totalBytes, totalBytes > 0 {
                    ProgressView(value: Double(transfer.transferredBytes), total: Double(totalBytes))
                } else if totalBytes == nil {
                    ProgressView()
                } else {
                    ProgressView(value: Double(transfer.completed), total: Double(transfer.total))
                }
            }
            .progressViewStyle(.linear)
            .controlSize(.small)
            .accessibilityLabel("批次传输进度")
        }
        .frame(maxWidth: 420, alignment: .trailing)
    }

    private func transferItem(_ transfer: BrowserModel.Transfer) -> some View {
        let title = transfer.kind.progressTitle
        let current = transfer.completed + 1
        return Text(String(localized: "\(title) \(current)/\(transfer.total) · \(transfer.name)"))
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

private struct ConflictView: View {
    let conflict: BrowserModel.Conflict
    let resolve: (BrowserModel.Decision) -> Void
    @State private var renaming = false
    @State private var newName = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("已有同名项目", systemImage: "exclamationmark.circle")
                .font(.headline)
            Text("“\(conflict.folder)”中已有“\(conflict.name)”。")
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if renaming {
                TextField("新文件名", text: $newName)
                    .focused($nameFocused)
                    .onSubmit(confirmRename)
            }
            HStack {
                Button("跳过") { resolve(.skip) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if renaming {
                    Button("返回") { renaming = false }
                    Button("使用此名称", action: confirmRename)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!validRename)
                } else {
                    if conflict.canReplace {
                        Button("替换", role: .destructive) { resolve(.replace) }
                    }
                    Button("重命名…") {
                        newName = conflict.name
                        renaming = true
                    }
                    Button("保留两者") { resolve(.keepBoth) }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 455)
        .onChange(of: renaming) { _, active in nameFocused = active }
    }

    private var validRename: Bool {
        ADB.isValidName(newName) && Data(newName.utf8) != Data(conflict.name.utf8)
    }

    private func confirmRename() {
        guard validRename else { return }
        resolve(.rename(newName))
    }
}

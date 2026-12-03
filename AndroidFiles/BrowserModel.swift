import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct FileSort: SortComparator {
    enum Field: Hashable, CaseIterable { case name, added, size, kind }

    let field: Field
    var order: SortOrder = .forward

    func compare(_ lhs: AndroidFile, _ rhs: AndroidFile) -> ComparisonResult {
        let result: ComparisonResult
        switch field {
        case .name: result = lhs.name.localizedStandardCompare(rhs.name)
        case .added: result = compareValues(lhs.added ?? .distantPast, rhs.added ?? .distantPast)
        case .size: result = compareValues(lhs.size ?? -1, rhs.size ?? -1)
        case .kind: result = lhs.typeName.localizedStandardCompare(rhs.typeName)
        }
        if order == .forward || result == .orderedSame { return result }
        return result == .orderedAscending ? .orderedDescending : .orderedAscending
    }

    private func compareValues<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }
}

@MainActor
final class BrowserModel: ObservableObject {
    struct Conflict: Identifiable {
        let id = UUID()
        let name: String
        let folder: String
        let canReplace: Bool
    }

    enum Decision {
        case replace, skip, rename(String), keepBoth
    }

    struct Transfer {
        enum Kind: Equatable {
            case upload, move, download, delete

            var progressTitle: String {
                switch self {
                case .upload: String(localized: "正在上传")
                case .move: String(localized: "正在移动")
                case .download: String(localized: "正在下载")
                case .delete: String(localized: "正在删除")
                }
            }
        }

        let kind: Kind
        let completed: Int
        let total: Int
        let name: String
        var totalBytes: Int64? = nil
        var transferredBytes: Int64 = 0

        var showsByteProgress: Bool { kind == .upload || kind == .download }

        static func formattedSize(_ bytes: Int64) -> String {
            let gigabytes = bytes >= 1_000_000_000
            let value = Double(bytes) / (gigabytes ? 1_000_000_000 : 1_000_000)
            let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
            if bytes > 0, value < 0.01 {
                return String(localized: "< \(0.01.formatted(format)) MB")
            }
            let amount = value.formatted(format)
            return gigabytes ? String(localized: "\(amount) GB") : String(localized: "\(amount) MB")
        }

        static func batchSize(_ sizes: [Int64?]) -> Int64? {
            let knownSizes = sizes.compactMap { $0 }
            return knownSizes.count == sizes.count ? knownSizes.reduce(0, +) : nil
        }
    }

    private struct PendingMove {
        let source: DeviceFolder
        var files: [AndroidFile]
    }

    struct FavoriteFolder: Codable, Identifiable {
        struct ID: Hashable {
            let serial: String
            let path: Data
        }

        let deviceSerial: String
        let deviceName: String
        var components: [String]

        var id: ID { ID(serial: deviceSerial, path: Data(components.joined(separator: "/").utf8)) }
        var title: String { components.last ?? String(localized: "内部共享存储") }
        var path: String { (["/sdcard"] + components).joined(separator: "/") }

        func isInside(_ folder: DeviceFolder) -> Bool {
            deviceSerial == folder.deviceID.serial
                && components.starts(with: folder.components, by: { $0.utf8.elementsEqual($1.utf8) })
        }
    }

    private static let favoritesKey = "favoriteFolders"
    private let adb = ADB()
    private let finderProvider = FinderProvider()
    @Published private(set) var devices: [AndroidDevice] = []
    @Published private(set) var availableStorageBytes: [AndroidDevice.Connection: Int64] = [:]
    @Published private(set) var favorites: [FavoriteFolder] = []
    @Published private(set) var folder: DeviceFolder?
    @Published private(set) var listingError: String?
    @Published private(set) var connectionError: String?
    @Published private(set) var loading = false
    @Published private(set) var receivingFiles = false
    @Published private(set) var transfer: Transfer?
    @Published private(set) var transferSummary: String?
    @Published private(set) var uploadScrollRequest = 0
    @Published var transferError: String?
    @Published private(set) var transferErrorTitle = String(localized: "上传详情")
    @Published private var pendingMove: PendingMove?
    @Published var fileAccessError: String?
    @Published private(set) var isPreviewing = false
    @Published private(set) var fileAccessStatus: String?
    @Published private(set) var preparingFiles = false
    @Published var conflict: Conflict?
    @Published var query = "" {
        didSet {
            if query != oldValue { cachedRows = nil }
            selection.removeAll()
        }
    }
    @Published var selection: Set<AndroidFile.ID> = []
    @Published var sortOrder = [FileSort(field: .name)] {
        didSet { if sortOrder != oldValue { cachedRows = nil } }
    }
    @Published private var files: [AndroidFile] = [] {
        didSet {
            cachedRows = nil
            filesByID = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }
    @Published private(set) var navigationPath: [DeviceFolder] = []

    private var cachedRows: [AndroidFile]?
    private var filesByID: [AndroidFile.ID: AndroidFile] = [:]
    private var forwardHistory: [DeviceFolder] = []
    private var listingTask: Task<Void, Never>?
    private var storageQueries: [AndroidDevice.Connection: Task<Void, Never>] = [:]
    private enum FileChange {
        case remove, upsert(AndroidFile)
    }

    private var changesDuringListing: [AndroidFile.ID: FileChange]?
    private var previewTask: Task<Void, Never>?
    private var previewFiles: [AndroidFile.ID: URL] = [:]
    private lazy var previewController = VideoPreviewController { [weak self] in self?.dismissPreview() }
    private lazy var systemPreviewController = SystemPreviewController { [weak self] in self?.dismissPreview() }
    @Published private var renaming = false
    @Published private var creatingFolder = false
    @Published private var choosingDownloadFolder = false
    private var conflictContinuation: CheckedContinuation<Decision, Never>?
    private var pendingDecision: Decision = .skip

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.favoritesKey),
           let saved = try? JSONDecoder().decode([FavoriteFolder].self, from: data) {
            favorites = saved
        }
    }

    var canUpload: Bool {
        folder != nil && transfer == nil && !receivingFiles && !loading && listingError == nil
            && !renaming && !creatingFolder && !preparingFiles && !choosingDownloadFolder
    }
    var pendingMoveCount: Int { pendingMove?.files.count ?? 0 }
    var canMove: Bool {
        guard canUpload, !renaming, let folder, let pendingMove else { return false }
        return folder.deviceID == pendingMove.source.deviceID && folder != pendingMove.source && !pendingMove.files.isEmpty
    }
    var canOpenSelection: Bool { canOpen(selection) }
    var canCreateFolder: Bool { canUpload }
    var rootFolder: DeviceFolder? { folder.map { DeviceFolder(deviceID: $0.deviceID) } }
    var canGoBack: Bool { !navigationPath.isEmpty }
    var canGoForward: Bool { !forwardHistory.isEmpty }

    func canManageItems(_ ids: Set<AndroidFile.ID>) -> Bool {
        canUpload && !ids.isEmpty && ids.allSatisfy { id in
            guard let file = filesByID[id], file.kind == .file || file.kind == .folder else { return false }
            return query.isEmpty || file.name.localizedStandardContains(query)
        }
    }

    var rows: [AndroidFile] {
        if let cachedRows { return cachedRows }
        let matching = query.isEmpty ? files : files.filter { $0.name.localizedStandardContains(query) }
        let sortOrder = self.sortOrder
        let sorted = matching.sorted { lhs, rhs in
            for comparator in sortOrder {
                let result = comparator.compare(lhs, rhs)
                if result != .orderedSame { return result == .orderedAscending }
            }
            let comparison = lhs.name.localizedStandardCompare(rhs.name)
            return comparison == .orderedSame ? lhs.id.lexicographicallyPrecedes(rhs.id) : comparison == .orderedAscending
        }
        cachedRows = sorted
        return sorted
    }

    func monitorDevices() async {
        var previouslyReady: Set<AndroidDevice.Connection> = []
        var nextStorageRefresh = ContinuousClock.now
        while !Task.isCancelled {
            do {
                let current = try await adb.devices()
                guard !Task.isCancelled else { return }
                applyDevices(current)
                connectionError = nil
                let ready = current.filter(\.isReady)
                for device in ready where !previouslyReady.contains(device.id) {
                    Task { _ = try? await finderProvider.manager(for: device) }
                }
                let now = ContinuousClock.now
                for device in ready where now >= nextStorageRefresh || !previouslyReady.contains(device.id) {
                    refreshAvailableStorage(for: device.id)
                }
                if now >= nextStorageRefresh { nextStorageRefresh = now + .seconds(30) }
                previouslyReady = Set(ready.map(\.id))
            } catch {
                guard !Task.isCancelled else { return }
                connectionError = error.localizedDescription
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func applyDevices(_ current: [AndroidDevice]) {
        if devices != current {
            devices = current
            let ready = Set(current.filter(\.isReady).map(\.id))
            for id in Array(storageQueries.keys) where !ready.contains(id) {
                storageQueries.removeValue(forKey: id)?.cancel()
            }
            let connectedStorage = availableStorageBytes.filter { ready.contains($0.key) }
            if connectedStorage != availableStorageBytes { availableStorageBytes = connectedStorage }
        }
        if let pendingMove, transfer?.kind != .move,
           !current.contains(where: { $0.id == pendingMove.source.deviceID && $0.isReady }) {
            self.pendingMove = nil
        }
        if let folder, current.contains(where: { $0.id == folder.deviceID && $0.isReady }) { return }
        let root = current.first(where: \.isReady).map { DeviceFolder(deviceID: $0.id) }
        if root != folder { resetNavigation(to: root) }
    }

    private func refreshAvailableStorage(for id: AndroidDevice.Connection, afterMutation: Bool = false) {
        guard devices.contains(where: { $0.id == id && $0.isReady }) else { return }
        if let query = storageQueries[id] {
            guard afterMutation else { return }
            query.cancel()
        }
        storageQueries[id] = Task { [weak self, adb] in
            let bytes = try? await adb.availableStorageBytes(on: id)
            guard let self, !Task.isCancelled else { return }
            storageQueries[id] = nil
            if let bytes, availableStorageBytes[id] != bytes { availableStorageBytes[id] = bytes }
        }
    }

    func selectDevice(_ id: AndroidDevice.Connection?) {
        guard let id, folder?.deviceID != id, devices.contains(where: { $0.id == id && $0.isReady }) else { return }
        resetNavigation(to: DeviceFolder(deviceID: id))
    }

    private func resetNavigation(to destination: DeviceFolder?) {
        navigationPath = if let destination, !destination.components.isEmpty { [destination] } else { [] }
        forwardHistory.removeAll()
        show(destination)
    }

    func favoriteFolder(for ids: Set<AndroidFile.ID>) -> FavoriteFolder? {
        guard let folder, let item = singleItem(ids), item.kind == .folder,
              let device = devices.first(where: { $0.id == folder.deviceID }) else { return nil }
        return FavoriteFolder(deviceSerial: device.id.serial, deviceName: device.name, components: folder.components + [item.name])
    }

    func isFavorite(_ favorite: FavoriteFolder) -> Bool {
        favorites.contains { $0.id == favorite.id }
    }

    func toggleFavorite(_ favorite: FavoriteFolder) {
        if isFavorite(favorite) {
            removeFavorite(favorite)
        } else {
            saveFavorites(favorites + [favorite])
        }
    }

    func removeFavorite(_ favorite: FavoriteFolder) {
        saveFavorites(favorites.filter { $0.id != favorite.id })
    }

    func favoriteDevice(_ favorite: FavoriteFolder) -> AndroidDevice? {
        let matches = devices.filter { $0.id.serial == favorite.deviceSerial && $0.isReady }
        return matches.count == 1 ? matches.first : nil
    }

    func openFavorite(_ favorite: FavoriteFolder) {
        guard let device = favoriteDevice(favorite) else {
            fileAccessError = String(localized: "请确认设备“\(favorite.deviceName)”已连接并授权，且只有一台可用设备使用序列号 \(favorite.deviceSerial)。")
            return
        }
        let destination = DeviceFolder(deviceID: device.id, components: favorite.components)
        if destination == folder {
            if listingError != nil { refresh() }
        } else if folder?.deviceID == device.id {
            navigate(to: destination)
        } else {
            resetNavigation(to: destination)
        }
    }

    private func saveFavorites(_ updated: [FavoriteFolder]) {
        guard let data = try? JSONEncoder().encode(updated) else { return }
        UserDefaults.standard.set(data, forKey: Self.favoritesKey)
        favorites = updated
    }

    private func updateFavorites(inside oldFolder: DeviceFolder, movingTo newFolder: DeviceFolder? = nil) {
        guard favorites.contains(where: { $0.isInside(oldFolder) }) else { return }
        var seen: Set<FavoriteFolder.ID> = []
        let updated = favorites.compactMap { favorite -> FavoriteFolder? in
            var favorite = favorite
            if favorite.isInside(oldFolder) {
                guard let newFolder else { return nil }
                favorite.components = newFolder.components + favorite.components.dropFirst(oldFolder.components.count)
            }
            return seen.insert(favorite.id).inserted ? favorite : nil
        }
        saveFavorites(updated)
    }

    private func singleItem(_ ids: Set<AndroidFile.ID>) -> AndroidFile? {
        guard ids.count == 1, let id = ids.first, let file = filesByID[id],
              file.kind == .file || file.kind == .folder else { return nil }
        return file
    }

    func canOpen(_ ids: Set<AndroidFile.ID>) -> Bool {
        guard transfer?.kind != .delete else { return false }
        guard let item = singleItem(ids) else { return false }
        return item.kind == .folder || !preparingFiles
    }

    func applicationsForOpening(_ ids: Set<AndroidFile.ID>) -> [URL]? {
        guard let file = singleItem(ids), file.kind == .file else { return nil }
        let fileExtension = (file.name as NSString).pathExtension.lowercased()
        let contentType = UTType(filenameExtension: fileExtension) ?? .data
        return NSWorkspace.shared.urlsForApplications(toOpen: contentType)
    }

    func open(_ ids: Set<AndroidFile.ID>, with applicationURL: URL? = nil) {
        guard canOpen(ids), let folder, let file = singleItem(ids) else { return }
        if file.kind == .folder {
            if applicationURL == nil { navigate(to: folder.child(file.name)) }
            return
        }
        if applicationURL == nil, VideoPreviewSource.shouldStream(file) {
            selection = [file.id]
            loadPreview(file, in: folder)
            return
        }
        preparingFiles = true
        transferSummary = nil
        fileAccessStatus = String(localized: "正在打开“\(file.name)”…")
        Task {
            defer {
                preparingFiles = false
                fileAccessStatus = nil
            }
            do {
                guard let url = try await adb.stage([file], from: folder).first else {
                    throw ADBError.failed(String(localized: "系统无法打开“\(file.name)”。"))
                }
                let workspace = NSWorkspace.shared
                if let applicationURL {
                    _ = try await workspace.open([url], withApplicationAt: applicationURL, configuration: .init())
                } else if !workspace.open(url) {
                    throw ADBError.failed(String(localized: "系统无法打开“\(file.name)”。"))
                }
            } catch {
                fileAccessError = error.localizedDescription
            }
        }
    }

    func createFolder() async -> AndroidFile.ID? {
        guard canCreateFolder, let folder else { return nil }
        creatingFolder = true
        defer { creatingFolder = false }
        do {
            let name = try await adb.createFolder(in: folder)
            publishFinderChange(in: folder, updated: [name])
            guard self.folder == folder else { return nil }
            let item = AndroidFile(name: name, kind: .folder, size: nil, added: Date())
            if !query.isEmpty && !name.localizedStandardContains(query) { query = "" }
            applyFileChanges(upserting: [item])
            return item.id
        } catch {
            fileAccessError = error.localizedDescription
            return nil
        }
    }

    func renameableItem(_ ids: Set<AndroidFile.ID>) -> AndroidFile? {
        guard canUpload else { return nil }
        return singleItem(ids)
    }

    func rename(_ id: AndroidFile.ID, to name: String) {
        guard let folder, let file = renameableItem([id]), !file.name.utf8.elementsEqual(name.utf8) else { return }
        renaming = true
        Task {
            defer { renaming = false }
            do {
                try await adb.rename(file.name, to: name, in: folder)
                if file.kind == .folder {
                    updateFavorites(inside: folder.child(file.name), movingTo: folder.child(name))
                }
                publishFinderChange(in: folder, updated: name.hasPrefix(".") ? [] : [name], removed: [file.name])
                let renamed = AndroidFile(name: name, kind: file.kind, size: file.size, added: file.added)
                if pendingMove?.source == folder, let index = pendingMove?.files.firstIndex(where: { $0.id == id }) {
                    pendingMove?.files[index] = renamed
                }
                guard self.folder == folder else { return }
                let isVisible = !name.hasPrefix(".")
                applyFileChanges(removing: [id], upserting: isVisible ? [renamed] : [])
                if selection.contains(id) {
                    var updatedSelection = selection
                    updatedSelection.remove(id)
                    if isVisible && (query.isEmpty || renamed.name.localizedStandardContains(query)) {
                        updatedSelection.insert(renamed.id)
                    }
                    selection = updatedSelection
                }
            } catch {
                fileAccessError = error.localizedDescription
            }
        }
    }

    func navigate(to destination: DeviceFolder) {
        guard let folder, folder != destination, folder.deviceID == destination.deviceID else { return }
        setNavigationPath(navigationPath + [destination])
    }

    func setNavigationPath(_ path: [DeviceFolder]) {
        guard let rootFolder, path != navigationPath,
              path.allSatisfy({ $0.deviceID == rootFolder.deviceID }) else { return }
        if navigationPath.starts(with: path) {
            forwardHistory.append(contentsOf: navigationPath.dropFirst(path.count).reversed())
        } else {
            forwardHistory.removeAll()
        }
        navigationPath = path
        show(path.last ?? rootFolder)
    }

    func goBack() {
        setNavigationPath(Array(navigationPath.dropLast()))
    }

    func goForward() {
        guard let next = forwardHistory.popLast() else { return }
        navigationPath.append(next)
        show(next)
    }

    private func show(_ destination: DeviceFolder?) {
        if destination != folder, sortOrder.contains(where: { $0.field == .added }) {
            sortOrder = [FileSort(field: .name)]
        }
        folder = destination
        dismissPreview()
        if !preparingFiles { fileAccessStatus = nil }
        files = []
        query = ""
        refresh()
    }

    func refresh() {
        listingTask?.cancel()
        listingError = nil
        loading = folder != nil
        changesDuringListing = nil
        guard let folder else { return }
        changesDuringListing = [:]
        listingTask = Task {
            do {
                let result = try await adb.contents(of: folder)
                guard !Task.isCancelled else { return }
                // A read started before a confirmed edit can return an older directory snapshot.
                let changes = changesDuringListing ?? [:]
                changesDuringListing = nil
                files = merging(changes, into: result)
                selection.formIntersection(files.map(\.id))
                loading = false
                guard files.contains(where: { $0.added == nil }),
                      let dates = try? await adb.addedDates(in: folder), !Task.isCancelled,
                      files.contains(where: { $0.added == nil && dates[$0.id] != nil }) else { return }
                files = files.map { file in
                    var file = file
                    if file.added == nil { file.added = dates[file.id] }
                    return file
                }
            } catch {
                guard !Task.isCancelled else { return }
                let hasConfirmedChanges = changesDuringListing?.isEmpty == false
                changesDuringListing = nil
                loading = false
                guard !hasConfirmedChanges else { return }
                files = []
                selection.removeAll()
                listingError = error.localizedDescription
            }
        }
    }

    private func applyFileChanges(removing removedIDs: Set<AndroidFile.ID> = [], upserting updated: [AndroidFile]) {
        var changes = Dictionary(uniqueKeysWithValues: removedIDs.map { ($0, FileChange.remove) })
        for file in updated { changes[file.id] = .upsert(file) }
        changesDuringListing?.merge(changes, uniquingKeysWith: { _, newest in newest })
        files = merging(changes, into: files)
    }

    private func merging(_ changes: [AndroidFile.ID: FileChange], into snapshot: [AndroidFile]) -> [AndroidFile] {
        guard !changes.isEmpty else { return snapshot }
        var remaining = changes
        var result = snapshot.compactMap { file -> AndroidFile? in
            switch remaining.removeValue(forKey: file.id) {
            case .some(.upsert(let updated)): updated
            case .some(.remove): nil
            case .none: file
            }
        }
        result.append(contentsOf: remaining.values.compactMap { change in
            if case .upsert(let file) = change { return file }
            return nil
        })
        return result
    }

    private func selectedItems(_ ids: Set<AndroidFile.ID>) -> [AndroidFile] {
        rows.filter { ids.contains($0.id) && ($0.kind == .file || $0.kind == .folder) }
    }

    func showInFinder(_ device: AndroidDevice) {
        Task {
            do {
                let manager = try await finderProvider.manager(for: device)
                let root = try await manager.getUserVisibleURL(for: .rootContainer)
                guard NSWorkspace.shared.open(root) else { throw CocoaError(.fileNoSuchFile) }
            } catch {
                fileAccessError = error.localizedDescription
            }
        }
    }

    private func publishFinderChange(in folder: DeviceFolder, updated: [String], removed: [String] = []) {
        guard let device = devices.first(where: { $0.id == folder.deviceID && $0.isReady }) else { return }
        let change = ProviderJournal.Change(
            updated: updated.map { ProviderPath(components: folder.components + [$0]) },
            removed: removed.map { ProviderPath(components: folder.components + [$0]) }
        )
        Task { await finderProvider.publish(change, device: device) }
    }

    func chooseDownloadLocation(for ids: Set<AndroidFile.ID>) {
        guard canManageItems(ids), let folder, let window = NSApp.keyWindow else { return }
        let items = selectedItems(ids)
        let panel = NSOpenPanel()
        panel.title = String(localized: "选择下载保存位置")
        panel.prompt = String(localized: "下载")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        choosingDownloadFolder = true
        panel.beginSheetModal(for: window) { result in
            self.choosingDownloadFolder = false
            guard result == .OK, let destination = panel.url, self.transfer == nil else { return }
            self.beginDownload(items, from: folder, to: destination)
        }
    }

    private func beginDownload(_ items: [AndroidFile], from source: DeviceFolder, to destination: URL) {
        guard let first = items.first else { return }
        transfer = Transfer(kind: .download, completed: 0, total: items.count, name: first.name)
        transferSummary = nil
        transferErrorTitle = String(localized: "下载详情")
        Task {
            let accessing = destination.startAccessingSecurityScopedResource()
            defer { if accessing { destination.stopAccessingSecurityScopedResource() } }
            var sizes: [ADB.TransferSize?] = []
            for file in items {
                sizes.append(try? await adb.downloadSize(file, in: source))
            }
            let totalBytes = Transfer.batchSize(sizes.map { $0?.bytes })
            var downloaded = 0
            var downloadedSize = ADB.TransferSize()
            var hasUnknownSize = false
            var failures: [String] = []
            for (index, file) in items.enumerated() {
                let completedBytes = downloadedSize.bytes
                transfer = Transfer(kind: .download, completed: index, total: items.count, name: file.name,
                                    totalBytes: totalBytes, transferredBytes: completedBytes)
                do {
                    let size = try await adb.download(file, from: source, to: destination) { bytes in
                        self.transfer?.transferredBytes = completedBytes + bytes
                    }
                    if let size = size ?? sizes[index] {
                        downloadedSize += size
                    } else {
                        if file.kind == .file { downloadedSize.files += 1 }
                        hasUnknownSize = true
                    }
                    downloaded += 1
                } catch {
                    failures.append(String(localized: "\(file.name)：\(error.localizedDescription)"))
                }
            }
            transfer = nil
            transferSummary = String(localized: "已下载 \(downloaded) 项至“\(destination.lastPathComponent)” · 失败 \(failures.count) 项")
            if !failures.isEmpty { transferError = failures.joined(separator: "\n") }
            if downloaded > 0 {
                TransferNotificationDelegate.post(title: String(localized: "下载完成"), files: downloadedSize.files,
                                                  size: hasUnknownSize ? nil : Transfer.formattedSize(downloadedSize.bytes))
            }
        }
    }

    func delete(_ ids: Set<AndroidFile.ID>) {
        guard canManageItems(ids), let source = folder else { return }
        let items = selectedItems(ids)
        guard let first = items.first else { return }
        dismissPreview()
        transfer = Transfer(kind: .delete, completed: 0, total: items.count, name: first.name)
        transferSummary = nil
        transferErrorTitle = String(localized: "删除详情")
        Task {
            var removed: [String] = []
            var failures: [String] = []
            for (index, file) in items.enumerated() {
                transfer = Transfer(kind: .delete, completed: index, total: items.count, name: file.name)
                do {
                    try await adb.delete(file, in: source)
                    removed.append(file.name)
                    if file.kind == .folder {
                        updateFavorites(inside: source.child(file.name))
                    }
                    if self.folder == source {
                        applyFileChanges(removing: [file.id], upserting: [])
                        selection.remove(file.id)
                        previewFiles.removeValue(forKey: file.id)
                    }
                    if pendingMove?.source == source {
                        pendingMove?.files.removeAll { $0.id == file.id }
                        if pendingMove?.files.isEmpty == true { pendingMove = nil }
                    }
                } catch {
                    failures.append(String(localized: "\(file.name)：\(error.localizedDescription)"))
                }
            }
            if !removed.isEmpty { publishFinderChange(in: source, updated: [], removed: removed) }
            refreshAvailableStorage(for: source.deviceID, afterMutation: true)
            transfer = nil
            transferSummary = String(localized: "已删除 \(removed.count) 项 · 失败 \(failures.count) 项")
            if !failures.isEmpty { transferError = failures.joined(separator: "\n") }
        }
    }

    func previewSelection() -> Bool {
        guard NSApp.isActive else { return false }
        if isPreviewing {
            dismissPreview()
            return true
        }
        guard let folder, let file = singleItem(selection), file.kind == .file else { return false }
        loadPreview(file, in: folder)
        return true
    }

    func movePreview(by offset: Int, isRepeating: Bool) {
        guard NSApp.isActive, isPreviewing, !isRepeating || previewTask == nil,
              let folder, let selected = selection.first else { return }
        let previewable = rows.filter { $0.kind == .file }
        guard let index = previewable.firstIndex(where: { $0.id == selected }),
              previewable.indices.contains(index + offset) else { return }
        let file = previewable[index + offset]
        selection = [file.id]
        loadPreview(file, in: folder)
    }

    func dismissPreview() {
        previewTask?.cancel()
        previewTask = nil
        previewFiles.removeAll()
        isPreviewing = false
        systemPreviewController.close()
        previewController.close()
    }

    func isPreviewWindow(_ window: NSWindow) -> Bool { previewController.owns(window) }

    private func loadPreview(_ file: AndroidFile, in folder: DeviceFolder) {
        guard NSApp.isActive else { return }
        previewTask?.cancel()
        previewTask = nil
        isPreviewing = true
        let isVideo = VideoPreviewSource.shouldStream(file)
        if isVideo {
            systemPreviewController.close()
            previewController.showLoading(name: file.name)
        } else {
            previewController.close()
        }
        if let url = previewFiles[file.id] {
            do { try systemPreviewController.show(url) }
            catch { dismissPreview(); fileAccessError = error.localizedDescription }
            return
        }
        previewTask = Task {
            defer { if !Task.isCancelled { previewTask = nil } }
            do {
                if isVideo {
                    let source = try await VideoPreviewSource.open(file, in: folder)
                    guard !Task.isCancelled, isPreviewing, self.folder == folder, selection == [file.id] else { return }
                    guard NSApp.isActive else { dismissPreview(); return }
                    try previewController.showVideo(source)
                    return
                }
                guard let url = try await adb.stage([file], from: folder).first,
                      !Task.isCancelled, isPreviewing, self.folder == folder, selection == [file.id] else { return }
                guard NSApp.isActive else { dismissPreview(); return }
                previewFiles[file.id] = url
                try systemPreviewController.show(url)
            } catch {
                if !Task.isCancelled, isPreviewing, self.folder == folder, selection == [file.id] {
                    if isVideo {
                        previewController.showError(error.localizedDescription)
                    } else {
                        dismissPreview()
                        fileAccessError = error.localizedDescription
                    }
                }
            }
        }
    }

    func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        receiveLocalFiles(providers, fromPaste: false)
    }

    func acceptPaste(_ providers: [NSItemProvider]) {
        _ = receiveLocalFiles(providers, fromPaste: true)
    }

    private func receiveLocalFiles(_ providers: [NSItemProvider], fromPaste: Bool) -> Bool {
        guard canUpload, let folder else { return false }
        let candidates = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !candidates.isEmpty else { return false }
        receivingFiles = true
        let group = DispatchGroup()
        var urls: [Int: URL] = [:]
        for (index, provider) in candidates.enumerated() {
            group.enter()
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                let url = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                DispatchQueue.main.async {
                    if let url, url.isFileURL { urls[index] = url }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            self.receivingFiles = false
            let received = urls.keys.sorted().compactMap { urls[$0] }
            if fromPaste {
                let files = received.filter {
                    (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                }
                guard !files.isEmpty else { return }
                self.beginUpload(files, to: folder)
                return
            }
            self.beginUpload(received, to: folder, unreadableCount: providers.count - received.count)
        }
        return true
    }

    func chooseFiles() {
        guard canUpload, let folder, let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.title = String(localized: "选择要上传的文件")
        panel.prompt = String(localized: "上传")
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: window) { result in
            if result == .OK { self.beginUpload(panel.urls, to: folder) }
        }
    }

    func containsOnlyFiles(_ ids: Set<AndroidFile.ID>) -> Bool {
        !ids.isEmpty && ids.allSatisfy { filesByID[$0]?.kind == .file }
    }

    func queueMove(_ ids: Set<AndroidFile.ID>) {
        guard canUpload, let folder, containsOnlyFiles(ids) else { return }
        pendingMove = PendingMove(source: folder, files: files.filter { ids.contains($0.id) })
        transferSummary = nil
    }

    func movePendingFiles() {
        guard canMove, let target = folder, let queued = pendingMove, let first = queued.files.first else { return }
        transfer = Transfer(kind: .move, completed: 0, total: queued.files.count, name: first.name)
        transferSummary = nil
        Task {
            var moved: [(original: AndroidFile, destination: AndroidFile)] = []
            var skipped = 0
            var failed: [AndroidFile] = []
            var failures: [String] = []
            for (index, file) in queued.files.enumerated() {
                transfer = Transfer(kind: .move, completed: index, total: queued.files.count, name: file.name)
                do {
                    let name = try await resolvePlacement(named: file.name, in: target) { name, replacing in
                        try await self.adb.move(file, from: queued.source, named: name, to: target, replacing: replacing)
                    }
                    if let name {
                        let destination = AndroidFile(name: name, kind: .file, size: file.size, added: file.added)
                        moved.append((file, destination))
                    } else {
                        skipped += 1
                    }
                } catch {
                    failed.append(file)
                    failures.append(String(localized: "\(file.name)：\(error.localizedDescription)"))
                }
            }
            let visible = moved.map { $0.destination }.filter { !$0.name.hasPrefix(".") }
            if !moved.isEmpty { publishFinderChange(in: queued.source, updated: [], removed: moved.map { $0.original.name }) }
            if !visible.isEmpty { publishFinderChange(in: target, updated: visible.map(\.name)) }
            if !moved.isEmpty { refreshAvailableStorage(for: target.deviceID, afterMutation: true) }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if folder == queued.source && !moved.isEmpty {
                    let removed = Set(moved.map { $0.original.id })
                    applyFileChanges(removing: removed, upserting: [])
                    selection.subtract(removed)
                    for id in removed { previewFiles.removeValue(forKey: id) }
                } else if folder == target && !visible.isEmpty {
                    applyFileChanges(upserting: visible)
                    for file in visible { previewFiles.removeValue(forKey: file.id) }
                }
                pendingMove = !failed.isEmpty && devices.contains { $0.id == queued.source.deviceID && $0.isReady }
                    ? PendingMove(source: queued.source, files: failed) : nil
                transfer = nil
                transferSummary = String(localized: "已移动 \(moved.count) 项 · 跳过 \(skipped) 项 · 失败 \(failed.count) 项")
            }
            if !failures.isEmpty {
                transferErrorTitle = String(localized: "移动详情")
                transferError = failures.joined(separator: "\n")
            }
        }
    }

    private func beginUpload(_ urls: [URL], to target: DeviceFolder, unreadableCount: Int = 0) {
        guard transfer == nil else { return }
        transferErrorTitle = String(localized: "上传详情")
        guard !urls.isEmpty else {
            transferError = String(localized: "无法读取拖入的文件。")
            return
        }
        transfer = Transfer(kind: .upload, completed: 0, total: urls.count, name: urls[0].lastPathComponent)
        transferSummary = nil
        Task {
            let sizes: [Result<Int64?, Error>] = await Task.detached(priority: .utility) {
                urls.map { url in
                    Result {
                        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                        guard values.isRegularFile == true else { throw ADBError.unsupportedLocalFile }
                        return values.fileSize.map { Int64($0) }
                    }
                }
            }.value
            let totalBytes = Transfer.batchSize(sizes.map { try? $0.get() })
            var uploaded: [AndroidFile] = []
            var uploadedBytes: Int64 = 0
            var hasUnknownSize = false
            var skipped = 0
            var failed = unreadableCount
            var failures = unreadableCount == 0 ? [] : [String(localized: "\(unreadableCount) 个拖入的项目无法读取。")]
            for (index, url) in urls.enumerated() {
                let completedBytes = uploadedBytes
                transfer = Transfer(kind: .upload, completed: index, total: urls.count, name: url.lastPathComponent,
                                    totalBytes: totalBytes, transferredBytes: completedBytes)
                do {
                    let size = try sizes[index].get()
                    let name = try await resolvePlacement(named: url.lastPathComponent, in: target) { name, replacing in
                        self.transfer?.transferredBytes = completedBytes
                        return try await self.adb.upload(url, named: name, to: target, replacing: replacing) { bytes in
                            self.transfer?.transferredBytes = completedBytes + bytes
                        }
                    }
                    if let name {
                        uploaded.append(AndroidFile(name: name, kind: .file, size: size, added: Date()))
                        uploadedBytes += size ?? 0
                        hasUnknownSize = hasUnknownSize || size == nil
                    } else {
                        skipped += 1
                    }
                } catch {
                    failed += 1
                    failures.append(String(localized: "\(url.lastPathComponent)：\(error.localizedDescription)"))
                }
            }
            let visible = uploaded.filter { !$0.name.hasPrefix(".") }
            if !visible.isEmpty { publishFinderChange(in: target, updated: visible.map(\.name)) }
            refreshAvailableStorage(for: target.deviceID, afterMutation: true)
            let hidden = uploaded.count - visible.count
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            transaction.scrollContentOffsetAdjustmentBehavior = .disabled
            withTransaction(transaction) {
                if folder == target, !visible.isEmpty {
                    let newestFirst = [FileSort(field: .added, order: .reverse)]
                    if sortOrder != newestFirst { sortOrder = newestFirst }
                    if !query.isEmpty && visible.contains(where: { !$0.name.localizedStandardContains(query) }) {
                        query = ""
                    }
                    applyFileChanges(upserting: visible)
                    let uploadedIDs = Set(visible.map(\.id))
                    if selection != uploadedIDs { selection = uploadedIDs }
                    uploadScrollRequest &+= 1
                }
                transfer = nil
                let hiddenMessage = hidden > 0 ? String(localized: "（含 \(hidden) 个隐藏项目）") : ""
                transferSummary = String(localized: "已上传 \(uploaded.count) 项\(hiddenMessage) · 跳过 \(skipped) 项 · 失败 \(failed) 项")
            }
            if !failures.isEmpty { transferError = failures.joined(separator: "\n") }
            if !uploaded.isEmpty {
                TransferNotificationDelegate.post(title: String(localized: "上传完成"), files: uploaded.count,
                                                  size: hasUnknownSize ? nil : Transfer.formattedSize(uploadedBytes))
            }
        }
    }

    private func resolvePlacement(named originalName: String, in target: DeviceFolder,
                                  placing: (String, Bool) async throws -> ADB.FilePlacement) async throws -> String? {
        var name = originalName
        var state = try await adb.destination(named: name, in: target)
        var copyNumber: Int?
        while true {
            var replacing = false
            if state != .missing {
                if let number = copyNumber {
                    name = copyName(for: originalName, number: number)
                    copyNumber = number + 1
                    state = try await adb.destination(named: name, in: target)
                    continue
                }
                let decision = await withCheckedContinuation { continuation in
                    conflictContinuation = continuation
                    pendingDecision = .skip
                    conflict = Conflict(name: name, folder: target.title, canReplace: state == .file)
                }
                switch decision {
                case .skip: return nil
                case .replace: replacing = state == .file
                case .rename(let newName):
                    name = newName
                    state = try await adb.destination(named: name, in: target)
                    continue
                case .keepBoth:
                    copyNumber = 2
                    continue
                }
            }
            switch try await placing(name, replacing) {
            case .placed(let actualName): return actualName
            case .conflict(let existing): state = existing
            }
        }
    }

    private func copyName(for name: String, number: Int) -> String {
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        return ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)"
    }

    func answerConflict(_ answer: Decision) {
        pendingDecision = answer
        conflict = nil
    }

    func finishConflict() {
        let continuation = conflictContinuation
        conflictContinuation = nil
        continuation?.resume(returning: pendingDecision)
    }
}

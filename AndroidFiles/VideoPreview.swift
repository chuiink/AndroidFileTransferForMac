import AppKit
import AVFoundation
import AVKit
import OSLog
import QuickLookUI
import UniformTypeIdentifiers

/// Only used by the main app. File Provider never participates in this path.
struct VideoPreviewSource: Sendable {
    let folder: DeviceFolder
    let name: String
    let size: Int64
    let identity: String

    static func shouldStream(_ file: AndroidFile) -> Bool {
        guard file.kind == .file else { return false }
        let ext = (file.name as NSString).pathExtension.lowercased()
        if let type = UTType(filenameExtension: ext), type.conforms(to: .movie) || type.conforms(to: .video) {
            return true
        }
        // Try AVPlayer even for containers not registered with Launch Services.
        return ["mp4", "m4v", "mov", "3gp", "3g2", "avi", "mkv", "webm", "mpeg", "mpg",
                "ts", "mts", "m2ts", "wmv", "flv", "vob", "ogv"].contains(ext)
    }

    static func open(_ file: AndroidFile, in folder: DeviceFolder) async throws -> Self {
        guard ADB.isValidName(file.name) else { throw ADBError.invalidName }
        let data = try await command("""
        item=\(quote(folder.child(file.name).path))
        [ ! -L "$item" ] && [ -f "$item" ] && [ -r "$item" ] || exit 1
        stat -c '%s:%Y:%Z:%i' "$item"
        """, on: folder.deviceID)
        let identity = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = identity.split(separator: ":").first, let size = Int64(first), size > 0 else {
            throw ADBError.failed(String(localized: "无法读取视频大小。"))
        }
        return Self(folder: folder, name: file.name, size: size, identity: identity)
    }

    func read(offset: Int64, length: Int) async throws -> Data {
        guard offset >= 0, offset <= size, length > 0, Int64(length) <= size - offset else {
            throw ADBError.failed(String(localized: "视频读取范围无效。"))
        }
        // dd seeks on Android, so preceding bytes never cross USB. Checking both
        // sides prevents combining cached blocks from different file versions.
        let data = try await Self.command("""
        item=\(Self.quote(folder.child(name).path))
        expected=\(Self.quote(identity))
        [ ! -L "$item" ] && [ -f "$item" ] && [ -r "$item" ] || exit 1
        [ "$(stat -c '%s:%Y:%Z:%i' "$item")" = "$expected" ] || { printf '%s' \(Self.quote(String(localized: "视频已更改，请重新打开预览。"))) >&2; exit 1; }
        dd if="$item" bs=262144 skip=\(offset) count=\(length) iflag=skip_bytes,count_bytes status=none || exit 1
        [ "$(stat -c '%s:%Y:%Z:%i' "$item")" = "$expected" ] || { printf '%s' \(Self.quote(String(localized: "视频已更改，请重新打开预览。"))) >&2; exit 1; }
        """, on: folder.deviceID)
        guard data.count == length else { throw ADBError.failed(String(localized: "视频读取不完整，请检查设备连接后重试。")) }
        return data
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func command(_ script: String, on device: AndroidDevice.Connection) async throws -> Data {
        let command = VideoADBCommand()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await Task.detached(priority: .userInitiated) {
                try command.run(device.arguments + ["shell", "-n", "-T", script])
            }.value
        } onCancel: {
            command.cancel()
        }
    }
}

/// Process creation and cancellation share a lock, including cancellation before run().
private final class VideoADBCommand: @unchecked Sendable {
    private let lock = NSLock()
    private let process = Process()
    private var cancelled = false
    private var timedOut = false

    func cancel(timeout: Bool = false) {
        lock.lock()
        cancelled = true
        timedOut = timedOut || timeout
        if process.isRunning { process.terminate() }
        lock.unlock()
    }

    func run(_ arguments: [String]) throws -> Data {
        let candidates = ["/opt/homebrew/bin/adb", "\(NSHomeDirectory())/Library/Android/sdk/platform-tools/adb", "/usr/local/bin/adb"]
        guard let executable = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw ADBError.unavailable
        }
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw ADBError.failed(String(localized: "无法创建视频读取日志。"))
        }
        defer { try? FileManager.default.removeItem(at: log) }
        let stderr = try FileHandle(forWritingTo: log)
        defer { try? stderr.close() }
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        lock.lock()
        do {
            if cancelled { throw CancellationError() }
            try process.run()
            lock.unlock()
        } catch {
            lock.unlock()
            throw error
        }
        let timeout = DispatchWorkItem { [weak self] in self?.cancel(timeout: true) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 60, execute: timeout)
        defer { timeout.cancel() }
        let bytes = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        lock.lock()
        let wasCancelled = cancelled
        let didTimeOut = timedOut
        lock.unlock()
        if didTimeOut { throw ADBError.failed(String(localized: "视频读取超时，请检查设备连接后重试。")) }
        if wasCancelled { throw CancellationError() }
        guard process.terminationStatus == 0 else {
            let message = String(decoding: try Data(contentsOf: log), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ADBError.failed(message.isEmpty ? String(localized: "无法按范围读取视频，请检查设备连接和视频格式。") : message)
        }
        return bytes
    }
}

actor VideoChunkCache {
    static let blockSize = 4 * 1_024 * 1_024
    private static let blockLimit = 64
    private static let logger = Logger(subsystem: "com.kenan.androidfiles", category: "video-preview")
    private struct Flight {
        let id: UUID
        let task: Task<Data, Error>
        var readers: Set<UUID>
    }

    let source: VideoPreviewSource
    let directory: URL
    private var blocks: [Int64: UInt64] = [:]
    private var clock: UInt64 = 0
    private var flights: [Int64: Flight] = [:]
    private var closed = false

    init(source: VideoPreviewSource) throws {
        self.source = source
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AndroidFilesVideoPreview", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func read(offset: Int64, length: Int) async throws -> Data {
        try Task.checkCancellation()
        guard !closed, offset >= 0, offset < source.size, length > 0 else { throw CancellationError() }
        let index = offset / Int64(Self.blockSize)
        let blockStart = index * Int64(Self.blockSize)
        let count = Int(min(Int64(Self.blockSize), source.size - blockStart))
        let url = directory.appendingPathComponent(String(index))
        clock += 1
        let access = clock
        let bytes: Data
        if blocks[index] != nil {
            bytes = try Data(contentsOf: url)
            blocks[index] = access
            Self.logger.debug("Cache hit offset=\(blockStart) bytes=\(bytes.count)")
        } else {
            let reader = UUID()
            let flight: Flight
            if var existing = flights[index] {
                existing.readers.insert(reader)
                flights[index] = existing
                flight = existing
            } else {
                let source = source
                flight = Flight(id: UUID(), task: Task {
                    Self.logger.notice("Range requested offset=\(blockStart) bytes=\(count) total=\(source.size)")
                    return try await source.read(offset: blockStart, length: count)
                }, readers: [reader])
                flights[index] = flight
            }
            do {
                bytes = try await withTaskCancellationHandler {
                    let result = try await flight.task.value
                    try Task.checkCancellation()
                    return result
                } onCancel: {
                    Task { await self.cancelReader(reader, index: index, flightID: flight.id) }
                }
                guard !closed else { throw CancellationError() }
                if flights[index]?.id == flight.id {
                    // Evict before writing, so completed blocks never exceed 256 MiB.
                    if blocks.count >= Self.blockLimit, let oldest = blocks.min(by: { $0.value < $1.value })?.key {
                        try FileManager.default.removeItem(at: directory.appendingPathComponent(String(oldest)))
                        blocks.removeValue(forKey: oldest)
                    }
                    try bytes.write(to: url, options: .atomic)
                    blocks[index] = access
                    flights.removeValue(forKey: index)
                    Self.logger.notice("Range cached offset=\(blockStart) bytes=\(bytes.count) blocks=\(self.blocks.count)")
                }
            } catch {
                cancelReader(reader, index: index, flightID: flight.id)
                throw error
            }
        }
        try Task.checkCancellation()
        let start = Int(offset - blockStart)
        let end = start + min(length, bytes.count - start)
        return bytes.subdata(in: start..<end)
    }

    private func cancelReader(_ reader: UUID, index: Int64, flightID: UUID) {
        guard var flight = flights[index], flight.id == flightID else { return }
        flight.readers.remove(reader)
        if flight.readers.isEmpty {
            flight.task.cancel()
            flights.removeValue(forKey: index)
        } else {
            flights[index] = flight
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        for flight in flights.values { flight.task.cancel() }
        flights.removeAll()
        blocks.removeAll()
        try? FileManager.default.removeItem(at: directory)
        Self.logger.notice("Video cache closed")
    }
}

final class VideoResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.kenan.androidfiles.video-loader")
    let cache: VideoChunkCache
    private let source: VideoPreviewSource
    private struct Job {
        let request: AVAssetResourceLoadingRequest
        let task: Task<Void, Never>
    }
    private var jobs: [ObjectIdentifier: Job] = [:]
    private var stopped = false

    init(source: VideoPreviewSource) throws {
        self.source = source
        cache = try VideoChunkCache(source: source)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard !stopped else { return false }
        let key = ObjectIdentifier(request)
        if let information = request.contentInformationRequest {
            information.contentType = (UTType(filenameExtension: (source.name as NSString).pathExtension) ?? .movie).identifier
            information.contentLength = source.size
            information.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else {
            request.finishLoading()
            return true
        }
        let start = max(data.requestedOffset, data.currentOffset)
        guard data.requestedOffset >= 0, data.requestedOffset <= source.size,
              start >= 0, start <= source.size, data.requestedLength >= 0 else {
            request.finishLoading(with: ADBError.failed(String(localized: "播放器请求了无效的视频范围。")))
            return true
        }
        let end = data.requestsAllDataToEndOfResource ? source.size
            : data.requestedOffset + min(Int64(data.requestedLength), source.size - data.requestedOffset)
        let task = Task { [self] in
            do {
                var offset = start
                while offset < end {
                    try Task.checkCancellation()
                    let bytes = try await cache.read(offset: offset, length: Int(min(Int64(VideoChunkCache.blockSize), end - offset)))
                    guard !bytes.isEmpty, await deliver(bytes, to: request, key: key) else { throw CancellationError() }
                    offset += Int64(bytes.count)
                }
                finish(request, key: key, error: nil)
            } catch {
                finish(request, key: key, error: error)
            }
        }
        jobs[key] = Job(request: request, task: task)
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        jobs.removeValue(forKey: ObjectIdentifier(request))?.task.cancel()
    }

    private func deliver(_ bytes: Data, to request: AVAssetResourceLoadingRequest, key: ObjectIdentifier) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard !stopped, jobs[key] != nil, !request.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                request.dataRequest?.respond(with: bytes)
                continuation.resume(returning: true)
            }
        }
    }

    private func finish(_ request: AVAssetResourceLoadingRequest, key: ObjectIdentifier, error: Error?) {
        queue.async { [self] in
            guard jobs.removeValue(forKey: key) != nil, !request.isCancelled else { return }
            if let error { request.finishLoading(with: error) } else { request.finishLoading() }
        }
    }

    func close() {
        queue.async { [self] in
            stopped = true
            for job in jobs.values {
                job.task.cancel()
                if !job.request.isCancelled { job.request.finishLoading(with: CancellationError()) }
            }
            jobs.removeAll()
            Task { await cache.close() }
        }
    }
}

/// Offers the system panel's data source through the browser responder chain.
/// There is no custom window for non-video files.
@MainActor
final class SystemPreviewController: NSResponder, @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private var item: NSURL?
    private let onClose: () -> Void
    private weak var hostWindow: NSWindow?
    private weak var previousFirstResponder: NSResponder?

    override var acceptsFirstResponder: Bool { true }

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
        super.init()
    }

    required init?(coder: NSCoder) { return nil }

    func show(_ url: URL) throws {
        guard NSApp.isActive, let window = NSApp.mainWindow else { return }
        item = url as NSURL
        if hostWindow == nil {
            hostWindow = window
            previousFirstResponder = window.firstResponder
            nextResponder = window.firstResponder
            window.makeFirstResponder(self)
        }
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.makeKeyAndOrderFront(nil)
        panel.updateController()
        // Quick Look can retain the same controller while an ordered-out panel
        // is reused. Reattach its data source only when we still own control.
        if panel.currentController as AnyObject? === self {
            panel.dataSource = self
            panel.delegate = self
        }
        guard panel.dataSource === self else { throw ADBError.failed(String(localized: "无法打开系统预览面板。")) }
        panel.hidesOnDeactivate = true
        panel.reloadData()
        panel.currentPreviewItemIndex = 0
        panel.makeKeyAndOrderFront(nil)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { item != nil }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        if panel.dataSource === self { panel.dataSource = nil }
        if panel.delegate === self { panel.delegate = nil }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { item == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { item }

    func close() {
        guard item != nil else { return }
        item = nil
        if hostWindow?.firstResponder === self { hostWindow?.makeFirstResponder(previousFirstResponder) }
        hostWindow = nil
        previousFirstResponder = nil
        nextResponder = nil
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() else { return }
        // Detach before hiding. A previous system panel cannot subsequently
        // close a video or another file through an asynchronous binding write.
        if panel.dataSource === self {
            panel.dataSource = nil
            panel.delegate = nil
            panel.orderOut(nil)
        }
        panel.updateController()
    }

    func windowWillClose(_ notification: Notification) { onClose() }
}

/// Only videos use this panel; other files use the system Quick Look panel.
@MainActor
final class VideoPreviewController: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private let onClose: () -> Void
    private var player: AVPlayer?
    private var loader: VideoResourceLoader?
    private var observation: NSKeyValueObservation?
    private var generation = UUID()

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
                        styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                        backing: .buffered, defer: false)
        super.init()
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.isFloatingPanel = true
        panel.backgroundColor = .black
        panel.minSize = NSSize(width: 480, height: 300)
        panel.center()
        panel.setAccessibilityIdentifier("main-video-preview")
    }

    func owns(_ window: NSWindow) -> Bool { window === panel }

    func showLoading(name: String) {
        resetContent()
        panel.title = name
        showMessage(String(localized: "正在准备预览…"), spinning: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func showVideo(_ source: VideoPreviewSource) throws {
        let loader = try VideoResourceLoader(source: source)
        self.loader = loader
        let url = URL(string: "android-video://\(UUID().uuidString)/")!.appendingPathComponent(source.name)
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 3
        let player = AVPlayer(playerItem: item)
        self.player = player
        let view = AVPlayerView(frame: panel.contentView?.bounds ?? .zero)
        view.player = player
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = false
        panel.contentView = view
        let current = generation
        observation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let status = item.status
            let message = item.error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, generation == current else { return }
                if status == .failed {
                    self.showError(message ?? String(localized: "系统播放器不支持此视频格式。"))
                }
            }
        }
        player.play()
    }

    func showError(_ message: String) {
        resetContent()
        showMessage(String(localized: "无法预览视频\n\(message)\n可使用“下载”保存到 Mac 后打开。"), spinning: false)
    }

    private func showMessage(_ message: String, spinning: Bool) {
        let view = NSView(frame: panel.contentView?.bounds ?? .zero)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.appearance = NSAppearance(named: .darkAqua)
        let label = NSTextField(wrappingLabelWithString: message)
        label.alignment = .center
        label.textColor = .white
        label.setAccessibilityIdentifier("preview-status")
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 16
        if spinning {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.startAnimation(nil)
            stack.addArrangedSubview(spinner)
        }
        stack.addArrangedSubview(label)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -64)
        ])
        panel.contentView = view
    }

    private func resetContent() {
        generation = UUID()
        observation = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        loader?.close()
        loader = nil
    }

    func close() {
        resetContent()
        panel.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }
}

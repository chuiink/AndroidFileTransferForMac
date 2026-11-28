// Run against a disposable video already copied to an Android device:
// swiftc -parse-as-library AndroidFiles/ADB.swift AndroidFiles/VideoPreview.swift \
//   Tests/VideoPreviewValidation.swift -o /tmp/VideoPreviewValidation
// /tmp/VideoPreviewValidation SERIAL FOLDER_BELOW_SDCARD REMOTE_NAME LOCAL_VIDEO
// The video should exceed 272 MiB. This test only reads the device file.
import AVFoundation
import Foundation

@main
struct VideoPreviewValidation {
    static func require(_ condition: Bool, _ description: String) throws {
        guard condition else { throw ADBError.failed("FAIL: " + description) }
    }

    static func main() async throws {
        for size in [nil, 0, 32_724, 200_000_000, 200_000_001] as [Int64?] {
            try require(VideoPreviewSource.shouldStream(.init(name: "video.MP4", kind: .file, size: size)), "video classification ignores size")
        }
        try require(!VideoPreviewSource.shouldStream(.init(name: "folder.mp4", kind: .folder, size: nil)), "folder excluded")
        try require(VideoPreviewSource.shouldStream(.init(name: "video.mkv", kind: .file, size: 200_000_001)), "unregistered container")
        try require(!VideoPreviewSource.shouldStream(.init(name: "data.bin", kind: .file, size: 900_000_000)), "non-video uses Quick Look")
        if CommandLine.arguments.dropFirst() == ["--classification-only"] {
            print("PASS: all video sizes use AVPlayer; folders and non-video files excluded")
            return
        }
        guard CommandLine.arguments.count == 5 else {
            throw ADBError.failed("Usage: VideoPreviewValidation SERIAL FOLDER_BELOW_SDCARD REMOTE_NAME LOCAL_VIDEO (or --classification-only)")
        }
        let arguments = CommandLine.arguments
        let local = try FileHandle(forReadingFrom: URL(fileURLWithPath: arguments[4]))
        defer { try? local.close() }
        let folder = DeviceFolder(deviceID: .init(serial: arguments[1], transportID: nil),
                                  components: arguments[2].split(separator: "/").map(String.init))
        let file = AndroidFile(name: arguments[3], kind: .file, size: 300_000_000)
        let source = try await VideoPreviewSource.open(file, in: folder)
        let localSize = try local.seekToEnd()
        try require(source.size == Int64(localSize), "remote metadata")
        try require(source.size > Int64(66 * VideoChunkCache.blockSize), "fixture is large enough for eviction")
        let cache = try VideoChunkCache(source: source)
        let directory = cache.directory

        func expected(_ offset: Int64, _ count: Int) throws -> Data {
            try local.seek(toOffset: UInt64(offset))
            return try local.read(upToCount: count) ?? Data()
        }
        let block = Int64(VideoChunkCache.blockSize)
        for offset in [Int64(0), 91, block - 31, block + 119, source.size - 137] {
            let bytes = try await cache.read(offset: offset, length: 4096)
            let count = Int(min(4096, min(source.size - offset, block - offset % block)))
            try require(bytes == expected(offset, count), "byte-exact range at \(offset), including block boundary and EOF")
        }
        async let first = cache.read(offset: block * 4 + 33, length: 1024)
        async let second = cache.read(offset: block * 4 + 55, length: 1024)
        let (a, b) = try await (first, second)
        try require(a == expected(block * 4 + 33, 1024) && b == expected(block * 4 + 55, 1024), "overlapping requests")
        let cancelled = Task { try await cache.read(offset: block * 7, length: 1024) }
        async let survivor = cache.read(offset: block * 7, length: 1024)
        cancelled.cancel()
        do { _ = try await cancelled.value; throw ADBError.failed("FAIL: cancellation") }
        catch is CancellationError { }
        let survivorBytes = try await survivor
        try require(survivorBytes == expected(block * 7, 1024), "one cancellation preserves another reader")

        for index in 0..<66 {
            let offset = Int64(index) * block
            let bytes = try await cache.read(offset: offset, length: 1)
            try require(bytes == expected(offset, 1), "LRU block \(index)")
        }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        let cachedBytes = try files.reduce(0) { try $0 + $1.resourceValues(forKeys: [.fileSizeKey]).fileSize! }
        try require(files.count == 64 && cachedBytes <= 256 * 1_024 * 1_024, "256 MiB LRU cap")
        let refetched = try await cache.read(offset: 91, length: 512)
        try require(refetched == expected(91, 512), "evicted chunk can be fetched again")
        await cache.close()
        try require(!FileManager.default.fileExists(atPath: directory.path), "cache removed on close")
        do { _ = try await cache.read(offset: 0, length: 1); throw ADBError.failed("FAIL: closed cache") }
        catch is CancellationError { }

        let changed = VideoPreviewSource(folder: folder, name: source.name, size: source.size, identity: "stale-version")
        do { _ = try await changed.read(offset: 0, length: 100); throw ADBError.failed("FAIL: stale file accepted") }
        catch ADBError.failed(let message) { try require(message.contains("视频已更改"), "changed file rejected") }
        let cancelledRead = Task { try await source.read(offset: block * 90, length: VideoChunkCache.blockSize) }
        cancelledRead.cancel()
        do { _ = try await cancelledRead.value; throw ADBError.failed("FAIL: cancelled ADB read") }
        catch is CancellationError { }

        let activeRead = Task { try await source.read(offset: block * 100, length: 32 * VideoChunkCache.blockSize) }
        try await Task.sleep(for: .milliseconds(50))
        let cancellationStart = ContinuousClock.now
        activeRead.cancel()
        do { _ = try await activeRead.value; throw ADBError.failed("FAIL: running ADB process was not cancelled") }
        catch is CancellationError { }
        try require(cancellationStart.duration(to: .now) < .seconds(2), "running ADB process stops promptly")

        let loader = try VideoResourceLoader(source: source)
        let asset = AVURLAsset(url: URL(string: "android-video://validation/")!.appendingPathComponent(source.name))
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        let playable = try await asset.load(.isPlayable)
        let duration = try await asset.load(.duration)
        try require(playable && duration.seconds > 0, "AVURLAsset opens using resource loader")
        loader.close()
        print("PASS: video classification, exact bytes, block boundaries, EOF, concurrent reads, cancellation, LRU eviction, cleanup, version checks, AVURLAsset playable (\(duration.seconds)s)")
    }
}

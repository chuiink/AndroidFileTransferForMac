import Darwin
import FileProvider
import Foundation

struct ProviderEntry: Equatable {
    let path: ProviderPath
    let isDirectory: Bool
    let size: Int64
    let identity: String
    let modified: Date?

    var version: NSFileProviderItemVersion {
        let bytes = Data(identity.utf8)
        return NSFileProviderItemVersion(contentVersion: bytes, metadataVersion: bytes)
    }

    func matchesIdentity(of version: NSFileProviderItemVersion) -> Bool {
        version.contentVersion.split(separator: 32).first == self.version.contentVersion.split(separator: 32).first
    }
}

struct ProviderADB {
    let serial: String

    func entries(in folder: ProviderPath) throws -> [ProviderEntry] {
        let script = """
        dir=\(quote(folder.remotePath))
        if [ ! -d "$dir" ] || [ ! -r "$dir" ] || [ ! -x "$dir" ]; then exit 2; fi
        export LC_ALL=C
        if find /dev/null -maxdepth 0 -printf '%M %f %i %s %T@' >/dev/null 2>&1; then
            exec find -H "$dir" -mindepth 1 -maxdepth 1 ! -name '.androidfiles-*' \\
                -printf '%M\\000%f\\000%i %s %T@\\000'
        fi
        for entry in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
            case "${entry##*/}" in .androidfiles-*) continue;; esac
            if [ -L "$entry" ]; then continue
            elif [ -d "$entry" ]; then kind=d
            elif [ -f "$entry" ]; then kind=-
            else continue
            fi
            data=$(stat -c '%i %s %Y' "$entry") || exit 1
            printf '%s\\0%s\\0%s\\0' "$kind" "${entry##*/}" "$data"
        done
        """
        return try parse(shell(script), in: folder)
    }

    func item(at path: ProviderPath) throws -> ProviderEntry {
        if path.components.isEmpty {
            return ProviderEntry(path: path, isDirectory: true, size: 0, identity: "root", modified: nil)
        }
        let script = """
        item=\(quote(path.remotePath))
        if [ -L "$item" ] || [ ! -e "$item" ]; then exit 2; fi
        export LC_ALL=C
        if find /dev/null -maxdepth 0 -printf '%M %f %i %s %T@' >/dev/null 2>&1; then
            exec find "$item" -maxdepth 0 -printf '%M\\000%f\\000%i %s %T@\\000'
        fi
        if [ -d "$item" ]; then kind=d
        elif [ -f "$item" ]; then kind=-
        else exit 2
        fi
        data=$(stat -c '%i %s %Y' "$item") || exit 1
        printf '%s\\0%s\\0%s\\0' "$kind" "${item##*/}" "$data"
        """
        guard let item = try parse(shell(script), in: path.parent, fullPath: path).first else {
            throw NSFileProviderError(.noSuchItem)
        }
        return item
    }

    func descendants(of folder: ProviderPath) throws -> [ProviderPath] {
        let data = try shell("""
        find \(quote(folder.remotePath)) -mindepth 1 -name '.androidfiles-*' -prune -o \\
            -mindepth 1 \\( -type d -o -type f \\) -print0
        """)
        let prefix = folder.remotePath.utf8.count + 1
        return data.split(separator: 0).compactMap { bytes in
            guard let relative = String(bytes: bytes.dropFirst(prefix), encoding: .utf8) else { return nil }
            let parts = relative.components(separatedBy: "/")
            guard parts.allSatisfy(ProviderPath.isVisibleName) else { return nil }
            return ProviderPath(components: folder.components + parts)
        }
    }

    func install(at target: ProviderPath, replacing source: ProviderEntry? = nil,
                 directory: Bool = false, contents: URL? = nil, progress: Progress) throws {
        let parent = target.parent
        try checkCancellation(progress)
        if contents == nil, !directory, let source {
            try place(source: source, payload: nil, at: target)
            return
        }
        let stage = parent.remotePath + "/.androidfiles-" + UUID().uuidString
        let payload = stage + "/payload"
        _ = try shell("""
        \(checkDirectory(parent))
        mkdir \(quote(stage)) || exit 6
        """)
        defer { _ = try? shell("rm -f \(quote(payload)); rmdir \(quote(payload)) \(quote(stage)) 2>/dev/null || :") }
        if directory {
            _ = try shell("mkdir \(quote(payload)) || exit 6")
        } else if let contents {
            try push(contents, to: payload, progress: progress)
        } else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        try checkCancellation(progress)
        try place(source: source, payload: payload, at: target)
    }

    func trashDestination(named name: String) throws -> ProviderPath {
        let folder = ProviderPath(components: [".androidfiles-trash", UUID().uuidString])
        _ = try shell("""
        if [ -L /sdcard/.androidfiles-trash ]; then exit 6; fi
        mkdir -p \(quote(folder.remotePath)) || exit 6
        """)
        return ProviderPath(components: folder.components + [name])
    }

    func setModificationDate(_ date: Date, at path: ProviderPath) throws {
        _ = try shell("touch -m -d \(quote("@" + String(Int64(date.timeIntervalSince1970)))) \(quote(path.remotePath)) || exit 6")
    }

    private func place(source: ProviderEntry?, payload: String?, at target: ProviderPath) throws {
        let samePath = source?.path == target
        let sameParent = source?.path.parent == target.parent
        if let source {
            let current = try item(at: source.path)
            guard source.identity == current.identity else { throw NSFileProviderError(.versionNoLongerAvailable) }
        }
        _ = try shell("""
        \(checkDirectory(target.parent))
        \(source.map { checkDirectory($0.path.parent) } ?? "")
        src=\(quote(source?.path.remotePath ?? ""))
        dest=\(quote(target.remotePath))
        payload=\(quote(payload ?? ""))
        exists() { [ -e "$1" ] || [ -L "$1" ]; }
        move_new() { mv -nT "$1" "$2" && ! exists "$1"; }

        if [ -n "$src" ]; then
            [ ! -L "$src" ] && [ \(source?.isDirectory == true ? "-d" : "-f") "$src" ] || exit 2
        fi

        if [ \(samePath ? "1" : "0") = 1 ]; then
            [ -z "$payload" ] || { mv -T "$payload" "$dest" && ! exists "$payload"; } || exit 6
            exit 0
        fi

        case_alias=0
        if exists "$dest"; then
            [ \(sameParent ? "1" : "0") = 1 ] && [ "$src" -ef "$dest" ] || exit 3
            for entry in \(quote(target.parent.remotePath))/*; do
                if [ "$entry" = "$dest" ] && exists "$entry"; then exit 3; fi
            done
            case_alias=1
        fi

        backup=
        if [ "$case_alias" = 1 ] || { [ -n "$src" ] && [ -n "$payload" ]; }; then
            backup=$(mktemp -d \(quote((source?.path.parent ?? target.parent).remotePath + "/.androidfiles-rename.XXXXXX"))) || exit 6
            trap 'if exists "$backup/original"; then move_new "$backup/original" "$src"; fi
                  rmdir "$backup" 2>/dev/null || :' EXIT
            move_new "$src" "$backup/original" || exit 6
        fi

        if [ -n "$payload" ]; then from="$payload"
        elif [ -n "$backup" ]; then from="$backup/original"
        else from="$src"
        fi
        if ! move_new "$from" "$dest"; then
            if exists "$dest"; then exit 3; fi
            exit 6
        fi
        if [ -n "$backup" ]; then
            trap - EXIT
            rm -f "$backup/original"
            rmdir "$backup" 2>/dev/null || :
        fi
        """)
    }

    func delete(_ item: ProviderEntry, recursively: Bool) throws {
        let path = item.path
        guard !path.components.isEmpty else { throw NSFileProviderError(.deletionRejected) }
        guard try self.item(at: path).identity == item.identity else { throw NSFileProviderError(.deletionRejected) }
        _ = try shell("""
        \(checkDirectory(path.parent))
        item=\(quote(path.remotePath))
        if [ -L "$item" ]; then exit 5; fi
        if [ ! -e "$item" ]; then exit 0; fi
        if [ \(item.isDirectory ? "1" : "0") = 1 ]; then
            [ -d "$item" ] || exit 5
            if [ \(recursively ? "1" : "0") = 1 ]; then
                rm -r "$item" || exit 4
            elif ! rmdir "$item"; then
                for entry in "$item"/* "$item"/.[!.]* "$item"/..?*; do
                    if [ -e "$entry" ] || [ -L "$entry" ]; then exit 4; fi
                done
                exit 5
            fi
        else
            [ -f "$item" ] && rm -f "$item" || exit 5
        fi
        [ ! -e "$item" ] && [ ! -L "$item" ] || exit 5
        """)
    }

    private func checkDirectory(_ path: ProviderPath) -> String {
        let segments = path.components.indices.map { index in
            quote(ProviderPath(components: Array(path.components.prefix(index + 1))).remotePath)
        }.joined(separator: " ")
        return """
        [ -d /sdcard ] && [ -x /sdcard ] || exit 6
        for dir in \(segments); do
            [ ! -L "$dir" ] && [ -d "$dir" ] && [ -x "$dir" ] || exit 2
        done
        """
    }

    private func push(_ url: URL, to target: String, progress: Progress) throws {
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attributes.isRegularFile == true, let size = attributes.fileSize else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let path = Data((target + ",33206").utf8) // S_IFREG | 0666
        guard path.count <= 1024 else { throw CocoaError(.fileWriteInvalidFileName) }
        let socket = try ADBSocket(serial: serial, service: "sync:", progress: progress)
        try socket.writeSync("SEND", value: UInt32(path.count), payload: path)
        progress.totalUnitCount = Int64(max(size, 1))
        while let chunk = try file.read(upToCount: 65_536), !chunk.isEmpty {
            try socket.writeSync("DATA", value: UInt32(chunk.count), payload: chunk)
            progress.completedUnitCount += Int64(chunk.count)
        }
        guard progress.completedUnitCount == Int64(size) else { throw CocoaError(.fileReadUnknown) }
        // Use the upload time so new content has a fresh modification date on Android.
        try socket.writeSync("DONE", value: UInt32(clamping: Int64(Date().timeIntervalSince1970)))
        let result = try socket.read(4)
        let length = try socket.readLength()
        if result == Data("FAIL".utf8), length <= 65_536 {
            let description = String(decoding: try socket.read(length), as: UTF8.self)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: description])
        }
        guard result == Data("OKAY".utf8), length == 0 else { throw NSFileProviderError(.serverUnreachable) }
    }

    private func checkCancellation(_ progress: Progress) throws {
        if progress.isCancelled { throw CocoaError(.userCancelled) }
    }

    func pull(_ item: ProviderEntry, to target: URL, progress: Progress) throws {
        let socket = try ADBSocket(serial: serial, service: "sync:", progress: progress)
        let path = Data(item.path.remotePath.utf8)
        guard path.count <= 1024 else { throw CocoaError(.fileReadInvalidFileName) }
        try socket.writeSync("RECV", value: UInt32(path.count), payload: path)
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let destination = try FileHandle(forWritingTo: target)
        defer { try? destination.close() }
        progress.totalUnitCount = max(item.size, 1)
        while true {
            let command = try socket.read(4)
            let size = try socket.readLength()
            switch String(decoding: command, as: UTF8.self) {
            case "DONE":
                guard size == 0, progress.completedUnitCount == item.size else {
                    throw NSFileProviderError(.versionNoLongerAvailable)
                }
                progress.completedUnitCount = progress.totalUnitCount
                return
            case "DATA":
                guard size > 0, size <= 65_536, Int64(size) <= item.size - progress.completedUnitCount else {
                    throw NSFileProviderError(.versionNoLongerAvailable)
                }
                try destination.write(contentsOf: socket.read(size))
                progress.completedUnitCount += Int64(size)
            default:
                throw NSFileProviderError(.serverUnreachable)
            }
        }
    }

    private func shell(_ script: String) throws -> Data {
        let socket = try ADBSocket(serial: serial, service: "shell,v2,raw:" + script)
        var stdout = Data()
        while true {
            let channel = try socket.read(1).first
            let length = try socket.readLength()
            guard length <= 1_048_576 else { throw NSFileProviderError(.serverUnreachable) }
            let bytes = try socket.read(length)
            switch channel {
            case 1:
                guard stdout.count + length <= 64 * 1_048_576 else { throw CocoaError(.fileReadTooLarge) }
                stdout.append(bytes)
            case 3:
                switch bytes.first {
                case 0: return stdout
                case 2: throw NSFileProviderError(.noSuchItem)
                case 3: throw NSFileProviderError(.filenameCollision)
                case 4: throw NSFileProviderError(.directoryNotEmpty)
                case 5: throw NSFileProviderError(.deletionRejected)
                case 6: throw CocoaError(.fileWriteNoPermission)
                default: throw NSFileProviderError(.serverUnreachable)
                }
            default: break
            }
        }
    }

    private func parse(_ data: Data, in parent: ProviderPath, fullPath: ProviderPath? = nil) throws -> [ProviderEntry] {
        if data.isEmpty { return [] }
        let fields = data.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.last?.isEmpty == true, (fields.count - 1).isMultiple(of: 3) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return stride(from: 0, to: fields.count - 1, by: 3).compactMap { index in
            let kind = fields[index].first
            guard kind == 100 || kind == 45,
                  let rawName = String(bytes: fields[index + 1], encoding: .utf8) else { return nil }
            // Toybox returns the command-line path for %f at depth zero.
            let name = rawName == fullPath?.remotePath ? fullPath?.components.last ?? rawName : rawName
            guard ProviderPath.isVisibleName(name) else { return nil }
            let identity = String(decoding: fields[index + 2], as: UTF8.self)
            let parts = identity.split(separator: " ")
            guard parts.count == 3, let size = Int64(parts[1]), size >= 0 else { return nil }
            let modified = Double(parts[2]).map { Date(timeIntervalSince1970: $0) }
            return ProviderEntry(path: ProviderPath(components: parent.components + [name]), isDirectory: kind == 100,
                                 size: size, identity: identity, modified: modified)
        }
    }

    private func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// The extension uses the already-running local ADB server without executing an external binary inside its sandbox.
private final class ADBSocket {
    private var fd: Int32
    private let progress: Progress?

    init(serial: String, service: String, progress: Progress? = nil) throws {
        self.progress = progress
        fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSFileProviderError(.serverUnreachable) }
        do {
            var noSignal: Int32 = 1
            var timeout = timeval(tv_sec: 10, tv_usec: 0)
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                throw NSFileProviderError(.serverUnreachable)
            }
            var address = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                                      sin_port: UInt16(5037).bigEndian, sin_addr: in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian),
                                      sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard connected == 0 else { throw NSFileProviderError(.serverUnreachable) }
            try request("host:transport:" + serial)
            try request(service)
        } catch {
            Darwin.close(fd)
            fd = -1
            throw error
        }
    }

    deinit { if fd >= 0 { Darwin.close(fd) } }

    private func request(_ service: String) throws {
        let body = Data(service.utf8)
        guard body.count <= 0xffff else { throw CocoaError(.fileReadInvalidFileName) }
        try write(Data(String(format: "%04X", body.count).utf8) + body)
        guard try read(4) == Data("OKAY".utf8) else { throw NSFileProviderError(.serverUnreachable) }
    }

    func readLength() throws -> Int {
        let bytes = Array(try read(4))
        return Int(UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24)
    }

    func writeSync(_ command: String, value: UInt32, payload: Data = Data()) throws {
        var packet = Data(command.utf8)
        var value = value.littleEndian
        withUnsafeBytes(of: &value) { packet.append(contentsOf: $0) }
        packet.append(payload)
        try write(packet)
    }

    func read(_ count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            guard let start = buffer.baseAddress else { return }
            var offset = 0
            while offset < count {
                if progress?.isCancelled == true { throw CocoaError(.userCancelled) }
                let received = Darwin.recv(fd, start + offset, count - offset, 0)
                if received == -1 && errno == EINTR { continue }
                guard received > 0 else { throw NSFileProviderError(.serverUnreachable) }
                offset += received
            }
        }
        return data
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let start = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                if progress?.isCancelled == true { throw CocoaError(.userCancelled) }
                let sent = Darwin.send(fd, start + offset, buffer.count - offset, 0)
                if sent == -1 && errno == EINTR { continue }
                guard sent > 0 else { throw NSFileProviderError(.serverUnreachable) }
                offset += sent
            }
        }
    }
}

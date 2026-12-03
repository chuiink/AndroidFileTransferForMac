import Foundation

struct AndroidDevice: Identifiable, Equatable, Sendable {
    struct Connection: Hashable, Sendable {
        let serial: String
        let transportID: String?

        var arguments: [String] {
            if let transportID { return ["-t", transportID] }
            return ["-s", serial]
        }
    }

    let id: Connection
    let state: String
    let model: String?

    var name: String { model ?? id.serial }
    var isReady: Bool { state == "device" }
    var status: String {
        switch state {
        case "device": String(localized: "已连接")
        case "unauthorized": String(localized: "等待 USB 调试授权")
        case "offline": String(localized: "离线")
        case "no permissions": String(localized: "缺少连接权限")
        default: state
        }
    }
}

struct DeviceFolder: Hashable, Sendable {
    let deviceID: AndroidDevice.Connection
    var components: [String] = []

    var path: String { (["/sdcard"] + components).joined(separator: "/") }
    var title: String { components.last ?? String(localized: "内部共享存储") }

    static func == (lhs: DeviceFolder, rhs: DeviceFolder) -> Bool {
        lhs.deviceID == rhs.deviceID && lhs.path.utf8.elementsEqual(rhs.path.utf8)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(deviceID)
        for byte in path.utf8 {
            hasher.combine(byte)
        }
    }

    func child(_ name: String) -> DeviceFolder {
        DeviceFolder(deviceID: deviceID, components: components + [name])
    }
}

struct AndroidFile: Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        case folder, file, link, other
    }

    let name: String
    let kind: Kind
    let size: Int64?
    let id: Data
    var added: Date?

    init(name: String, kind: Kind, size: Int64?, added: Date? = nil) {
        self.name = name
        self.kind = kind
        self.size = size
        self.id = Data(name.utf8)
        self.added = added
    }

    var typeName: String {
        switch kind {
        case .folder: return String(localized: "文件夹")
        case .link: return String(localized: "符号链接")
        case .other: return String(localized: "其他")
        case .file:
            let ext = (name as NSString).pathExtension
            return ext.isEmpty ? String(localized: "文件") : String(localized: "\(ext.uppercased()) 文件")
        }
    }

    var symbol: String {
        switch kind {
        case .folder: "folder.fill"
        case .link: "link"
        default: "doc"
        }
    }
}

enum ADBError: LocalizedError {
    case unavailable
    case failed(String)
    case invalidListing
    case unsupportedLocalFile
    case invalidName

    var errorDescription: String? {
        switch self {
        case .unavailable: String(localized: "找不到 ADB。请安装 Android SDK Platform-Tools。")
        case .failed(let message): message
        case .invalidListing: String(localized: "无法读取设备返回的文件列表。")
        case .unsupportedLocalFile: String(localized: "请选择 Mac 上的普通文件。")
        case .invalidName: String(localized: "请输入有效的文件名。")
        }
    }
}

struct ADB: Sendable {
    enum Destination: String, Sendable { case missing, file, other }
    enum FilePlacement: Sendable { case placed(name: String), conflict(Destination) }
    typealias ByteProgress = @MainActor @Sendable (Int64) -> Void

    struct TransferSize: Sendable {
        var files = 0
        var bytes: Int64 = 0

        static func += (total: inout Self, item: Self) {
            total.files += item.files
            total.bytes += item.bytes
        }
    }

    func devices() async throws -> [AndroidDevice] {
        let data = try await run(["devices", "-l"])
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, !line.hasPrefix("List of devices attached") else { return nil }
            let attributes = fields.dropFirst(2)
            let model = attributes.first { $0.hasPrefix("model:") }
                .map { $0.dropFirst(6).replacingOccurrences(of: "_", with: " ") }
            let transportID = attributes.first { $0.hasPrefix("transport_id:") }
                .map { String($0.dropFirst(13)) }
            let state = fields[1] == "no" && fields.dropFirst(2).first == "permissions" ? "no permissions" : String(fields[1])
            let connection = AndroidDevice.Connection(serial: String(fields[0]), transportID: transportID)
            return AndroidDevice(id: connection, state: state, model: model)
        }
    }

    func availableStorageBytes(on device: AndroidDevice.Connection) async throws -> Int64 {
        let data = try await shell("LC_ALL=C df -Pk /sdcard", on: device)
        let rows = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard rows.count == 2 else { throw ADBError.invalidListing }
        let columns = rows[1].split(whereSeparator: \.isWhitespace)
        guard columns.count >= 6, columns[4].hasSuffix("%"), let blocks = Int64(columns[3]),
              blocks >= 0, blocks <= Int64.max / 1024 else { throw ADBError.invalidListing }
        return blocks * 1024
    }

    func contents(of folder: DeviceFolder) async throws -> [AndroidFile] {
        // NUL delimiters keep whitespace, tabs and newlines in filenames intact.
        let listEntries = """
        for item do
            if [ -L "$item" ]; then kind=l
            elif [ -d "$item" ]; then kind=d
            elif [ -f "$item" ]; then kind=-
            elif [ -e "$item" ]; then kind=o
            else continue
            fi
            size=$(stat -c '%s' "$item" 2>/dev/null) || size=-
            printf '%s\\0%s\\0%s\\0' "$kind" "${item##*/}" "$size"
        done
        """
        let listBatch = """
        printf 'batch\\0'
        if stat -c '%f %s' "$@" 2>/dev/null; then
            printf '\\0%s\\0' "$#"
            printf '%s\\0' "$@"
        else
            # Mark any partial metadata as unusable and retry each entry.
            printf '\\0%s\\0' 0
        \(listEntries)
        fi
        """
        let script = """
        dir=\(Self.quote(folder.path))
        if [ ! -d "$dir" ] || [ ! -r "$dir" ] || [ ! -x "$dir" ]; then
            printf '%s%s\\n' \(Self.quote(String(localized: "无法打开文件夹："))) "$dir" >&2
            exit 1
        fi
        export LC_ALL=C
        if find /dev/null -maxdepth 0 -printf '%M %f %s' >/dev/null 2>&1; then
            exec find -H "$dir" -mindepth 1 -maxdepth 1 ! -name '.*' -printf '%M\\000%f\\000%s\\000'
        fi
        # Older Android builds can often batch stat even when find lacks -printf.
        if find /dev/null -maxdepth 0 -exec sh -c 'exit 0' sh {} + >/dev/null 2>&1; then
            cd "$dir" || exit 1
            exec find . -mindepth 1 -maxdepth 1 ! -name '.*' -exec sh -c \(Self.quote(listBatch)) sh {} +
        fi
        set -- "$dir"/*
        \(listEntries)
        """
        let data = try await shell(script, on: folder.deviceID)
        return try parseListing(data)
    }

    private func parseListing(_ data: Data) throws -> [AndroidFile] {
        guard !data.isEmpty else { return [] }
        let fields = data.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.last?.isEmpty == true else { throw ADBError.invalidListing }
        var remaining = fields.dropLast()
        var files: [AndroidFile] = []
        let batchMarker = Data("batch".utf8)
        while let field = remaining.popFirst() {
            if field == batchMarker {
                try appendListingBatch(from: &remaining, to: &files)
                continue
            }
            guard let name = remaining.popFirst(), let size = remaining.popFirst(), !field.isEmpty else {
                throw ADBError.invalidListing
            }
            let kind: AndroidFile.Kind = switch String(decoding: field.prefix(1), as: UTF8.self) {
            case "d": .folder
            case "-": .file
            case "l": .link
            default: .other
            }
            files.append(try listedFile(name, kind: kind, size: Int64(String(decoding: size, as: UTF8.self))))
        }
        return files
    }

    private func appendListingBatch(from fields: inout ArraySlice<Data>, to files: inout [AndroidFile]) throws {
        guard let metadata = fields.popFirst(), let countField = fields.popFirst(),
              let count = Int(String(decoding: countField, as: UTF8.self)), count >= 0, count <= fields.count else {
            throw ADBError.invalidListing
        }
        if count == 0 { return }
        let rows = String(decoding: metadata, as: UTF8.self).split(separator: "\n")
        guard rows.count == count else { throw ADBError.invalidListing }
        let pathPrefix = Data("./".utf8)
        for row in rows {
            let values = row.split(separator: " ")
            guard values.count == 2, let mode = UInt32(values[0], radix: 16), let size = Int64(values[1]),
                  let path = fields.popFirst(), path.starts(with: pathPrefix) else {
                throw ADBError.invalidListing
            }
            let kind: AndroidFile.Kind = switch mode & 0xf000 {
            case 0x4000: .folder
            case 0x8000: .file
            case 0xa000: .link
            default: .other
            }
            files.append(try listedFile(path.dropFirst(pathPrefix.count), kind: kind, size: size))
        }
    }

    private func listedFile(_ bytes: Data, kind: AndroidFile.Kind, size: Int64?) throws -> AndroidFile {
        guard let name = String(bytes: bytes, encoding: .utf8), Self.isValidName(name) else {
            throw ADBError.invalidListing
        }
        return AndroidFile(name: name, kind: kind, size: kind == .file ? size : nil)
    }

    func addedDates(in folder: DeviceFolder) async throws -> [AndroidFile.ID: Date] {
        // MediaStore records when an item was added to the device's media index.
        let relativePath = folder.components.joined(separator: "/").replacingOccurrences(of: "'", with: "''")
        let filter = folder.components.isEmpty
            ? "relative_path IS NULL OR relative_path IN ('', '/')"
            : "relative_path = '\(relativePath)/'"
        let output = try await shell("""
        content query --uri content://media/external_primary/file --projection date_added:_display_name --where \(Self.quote(filter))
        """, on: folder.deviceID)
        let text = String(decoding: output, as: UTF8.self) as NSString
        let rowPrefix = try NSRegularExpression(pattern: "(?m)^Row: [0-9]+ date_added=([0-9]+|NULL), _display_name=")
        let rows = rowPrefix.matches(in: text as String, range: NSRange(location: 0, length: text.length))
        var dates: [AndroidFile.ID: Date] = [:]
        for (index, row) in rows.enumerated() {
            guard let seconds = Double(text.substring(with: row.range(at: 1))), seconds > 0 else { continue }
            let start = NSMaxRange(row.range)
            let end = index + 1 < rows.count ? rows[index + 1].range.location : text.length
            let rawName = text.substring(with: NSRange(location: start, length: end - start))
            let name = rawName.last == "\n" ? rawName.dropLast() : rawName[...]
            let id = Data(name.utf8)
            let date = Date(timeIntervalSince1970: seconds)
            dates[id] = max(dates[id] ?? date, date)
        }
        return dates
    }

    func stage(_ files: [AndroidFile], from folder: DeviceFolder) async throws -> [URL] {
        let fileManager = FileManager.default
        let batch = fileManager.temporaryDirectory
            .appending(path: "AndroidFiles", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fileManager.createDirectory(at: batch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            var urls: [URL] = []
            for (index, file) in files.enumerated() {
                try Task.checkCancellation()
                // Separate parents preserve names even if the Mac volume folds case or Unicode.
                let parent = batch.appending(path: String(index), directoryHint: .isDirectory)
                try fileManager.createDirectory(at: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let local = parent.appending(component: file.name, directoryHint: file.kind == .folder ? .isDirectory : .notDirectory)
                _ = try await run(folder.deviceID.arguments + ["pull", "-a", folder.child(file.name).path, local.path])
                try Task.checkCancellation()
                guard fileManager.fileExists(atPath: local.path) else {
                    throw ADBError.failed(String(localized: "未能下载“\(file.name)”。"))
                }
                urls.append(local)
            }
            return urls
        } catch {
            try? fileManager.removeItem(at: batch)
            throw error
        }
    }

    func downloadSize(_ file: AndroidFile, in folder: DeviceFolder) async throws -> TransferSize {
        if file.kind == .file, let size = file.size { return TransferSize(files: 1, bytes: size) }
        guard Self.isValidName(file.name) else { throw ADBError.invalidName }
        let path = Self.quote(folder.child(file.name).path)
        let command = file.kind == .folder
            ? "[ -d \(path) ] && [ ! -L \(path) ] && find -L \(path) -type f -exec stat -L -c %s {} +"
            : "stat -c %s \(path)"
        let data = try await shell(command, on: folder.deviceID)
        var size = TransferSize()
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            guard let bytes = Int64(line), bytes >= 0 else { throw ADBError.invalidListing }
            size += TransferSize(files: 1, bytes: bytes)
        }
        return size
    }

    private static func localTransferSize(at url: URL) -> TransferSize? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        guard let root = try? url.resourceValues(forKeys: keys) else { return nil }
        if root.isRegularFile == true, let bytes = root.fileSize {
            return TransferSize(files: 1, bytes: Int64(bytes))
        }
        var readFailed = false
        guard root.isDirectory == true,
              let children = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), errorHandler: { _, _ in
                  readFailed = true
                  return false
              }) else { return nil }
        var size = TransferSize()
        for case let child as URL in children {
            guard !Task.isCancelled, let values = try? child.resourceValues(forKeys: keys) else { return nil }
            if values.isRegularFile == true, let bytes = values.fileSize {
                size += TransferSize(files: 1, bytes: Int64(bytes))
            }
        }
        return readFailed ? nil : size
    }

    func download(_ file: AndroidFile, from folder: DeviceFolder, to directory: URL,
                  progress: @escaping ByteProgress) async throws -> TransferSize? {
        guard Self.isValidName(file.name), file.kind == .file || file.kind == .folder else {
            throw ADBError.invalidName
        }
        let manager = FileManager.default
        let stage = directory.appending(component: ".androidfiles-\(UUID().uuidString)")
        try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: stage) }
        let payload = stage.appending(component: file.name)
        try await runTransfer(folder.deviceID.arguments + ["pull", "-a", folder.child(file.name).path, payload.path],
                              progress: progress) {
            Self.localTransferSize(at: payload)?.bytes
        }
        try Task.checkCancellation()
        guard manager.fileExists(atPath: payload.path) else {
            throw ADBError.failed(String(localized: "未能下载“\(file.name)”。"))
        }
        let size = await Task.detached(priority: .utility) { Self.localTransferSize(at: payload) }.value
        let ext = file.kind == .file ? (file.name as NSString).pathExtension : ""
        let stem = ext.isEmpty ? file.name : (file.name as NSString).deletingPathExtension
        var number = 1
        while true {
            try Task.checkCancellation()
            let name = number == 1 ? file.name : stem + " \(number)" + (ext.isEmpty ? "" : ".\(ext)")
            let destination = directory.appending(component: name)
            let coordinator = NSFileCoordinator()
            var coordinationError: NSError?
            var moveError: Error?
            coordinator.coordinate(writingItemAt: destination, options: [], error: &coordinationError) { target in
                do { try manager.moveItem(at: payload, to: target) }
                catch { moveError = error }
            }
            if let error = (coordinationError as Error?) ?? moveError {
                if (error as NSError).domain == NSCocoaErrorDomain,
                   (error as NSError).code == CocoaError.fileWriteFileExists.rawValue {
                    number += 1
                    continue
                }
                throw error
            }
            return size
        }
    }

    func delete(_ file: AndroidFile, in folder: DeviceFolder) async throws {
        guard Self.isValidName(file.name), file.kind == .file || file.kind == .folder else {
            throw ADBError.invalidName
        }
        _ = try await shell("""
        item=\(Self.quote(folder.child(file.name).path))
        if [ -L "$item" ]; then
            printf '%s\\n' \(Self.quote(String(localized: "所选项目已变为符号链接，请刷新后重试。"))) >&2
            exit 1
        fi
        if [ ! -e "$item" ]; then exit 0; fi
        [ \(file.kind == .folder ? "-d" : "-f") "$item" ] || {
            printf '%s\\n' \(Self.quote(String(localized: "所选项目的类型已更改，请刷新后重试。"))) >&2
            exit 1
        }
        rm \(file.kind == .folder ? "-r" : "-f") "$item" || exit 1
        [ ! -e "$item" ] && [ ! -L "$item" ]
        """, on: folder.deviceID)
    }

    func createFolder(in folder: DeviceFolder) async throws -> String {
        let data = try await shell("""
        dir=\(Self.quote(folder.path))
        base=\(Self.quote(String(localized: "新建文件夹")))
        name="$base"
        number=1
        stage=$(mktemp -d "$dir/.androidfiles-folder.XXXXXX") || exit 1
        payload="$stage/folder"
        trap 'rmdir "$payload" "$stage" 2>/dev/null || :' EXIT
        mkdir "$payload" || exit 1
        # Some Android shared-storage implementations return success for mkdir on an existing directory.
        while :; do
            target="$dir/$name"
            if error=$(mv -nT "$payload" "$target" 2>&1) && [ ! -e "$payload" ]; then
                printf '%s' "$name"
                exit 0
            fi
            if [ ! -e "$target" ] && [ ! -L "$target" ]; then
                printf '%s\\n' "$error" >&2
                exit 1
            fi
            number=$((number + 1))
            name="$base $number"
        done
        """, on: folder.deviceID)
        guard let name = String(data: data, encoding: .utf8), Self.isValidName(name) else {
            throw ADBError.invalidListing
        }
        return name
    }

    func rename(_ oldName: String, to newName: String, in folder: DeviceFolder) async throws {
        guard Self.isValidName(oldName), Self.isValidName(newName) else { throw ADBError.invalidName }
        guard !oldName.utf8.elementsEqual(newName.utf8) else { return }
        _ = try await shell("""
        dir=\(Self.quote(folder.path))
        src=\(Self.quote(folder.child(oldName).path))
        dest=\(Self.quote(folder.child(newName).path))
        from="$src"
        temp=
        exists() { [ -e "$1" ] || [ -L "$1" ]; }
        conflict() { printf '%s\\n' \(Self.quote(String(localized: "该文件夹中已有同名项目。"))) >&2; exit 1; }

        if exists "$dest"; then
            [ "$src" -ef "$dest" ] || conflict
            # Case-insensitive storage can resolve the new spelling to the original item.
            for entry in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
                if [ "$entry" = "$dest" ] && exists "$entry"; then conflict; fi
            done
            temp=$(mktemp -d "$dir/.androidfiles-rename.XXXXXX") || exit 1
            from="$temp/item"
            if ! mv -nT "$src" "$from"; then rmdir "$temp"; exit 1; fi
        fi

        if mv -nT "$from" "$dest" && ! exists "$from"; then
            if [ -n "$temp" ]; then rmdir "$temp"; fi
            exit 0
        fi
        if [ -n "$temp" ]; then
            mv -nT "$from" "$src"
            if exists "$from"; then
                printf '%s%s\\n' \(Self.quote(String(localized: "无法恢复原名称，原项目仍在："))) "$from" >&2
                exit 1
            fi
            rmdir "$temp"
        fi
        if exists "$dest"; then conflict; fi
        printf '%s\\n' \(Self.quote(String(localized: "无法重命名所选项目。"))) >&2
        exit 1
        """, on: folder.deviceID)
    }

    func destination(named name: String, in folder: DeviceFolder) async throws -> Destination {
        guard Self.isValidName(name) else { throw ADBError.invalidName }
        let path = Self.quote(folder.child(name).path)
        let output = try await shell("""
        dest=\(path)
        \(Self.destinationScript)
        """, on: folder.deviceID)
        guard let state = Destination(rawValue: String(decoding: output, as: UTF8.self)) else {
            throw ADBError.invalidListing
        }
        return state
    }

    func upload(_ localURL: URL, named name: String, to folder: DeviceFolder, replacing: Bool,
                progress: @escaping ByteProgress) async throws -> FilePlacement {
        guard Self.isValidName(name) else { throw ADBError.invalidName }
        guard localURL.isFileURL, try localURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw ADBError.unsupportedLocalFile
        }
        let staging = folder.child(".androidfiles-\(UUID().uuidString)").path
        let payload = staging + "/upload"
        // Stage on the same volume so an interrupted push never truncates the destination.
        _ = try await shell("mkdir \(Self.quote(staging))", on: folder.deviceID)
        let cleanup = "rm -f \(Self.quote(payload)); rmdir \(Self.quote(staging))"
        let result: FilePlacement
        do {
            try await runTransfer(folder.deviceID.arguments + ["push", localURL.path, payload], progress: progress) {
                let data = try? await shell("stat -c %s \(Self.quote(payload))", on: folder.deviceID)
                return data.flatMap { Int64(String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
            result = try await placeFile(at: payload, named: name, in: folder, replacing: replacing, requireSameStorage: false)
        } catch {
            _ = try? await shell(cleanup, on: folder.deviceID)
            throw error
        }
        _ = try? await shell(cleanup, on: folder.deviceID)
        return result
    }

    func move(_ file: AndroidFile, from source: DeviceFolder, named name: String, to target: DeviceFolder, replacing: Bool) async throws -> FilePlacement {
        guard file.kind == .file, Self.isValidName(file.name), Self.isValidName(name) else { throw ADBError.invalidName }
        guard source.deviceID == target.deviceID, source != target else {
            throw ADBError.failed(String(localized: "请选择同一台设备上的其他文件夹。"))
        }
        return try await placeFile(at: source.child(file.name).path, named: name, in: target, replacing: replacing, requireSameStorage: true)
    }

    private func placeFile(at source: String, named name: String, in folder: DeviceFolder, replacing: Bool, requireSameStorage: Bool) async throws -> FilePlacement {
        let target = folder.child(name).path
        let output = try await shell("""
        src=\(Self.quote(source))
        dest=\(Self.quote(target))
        fail() { printf '%s\\n' "$1" >&2; exit 1; }
        [ -f "$src" ] && [ ! -L "$src" ] || fail \(Self.quote(String(localized: "源文件已不存在或不是普通文件。")))
        if [ \(requireSameStorage ? "1" : "0") = 1 ]; then
            [ "${src%/*}" -ef "${dest%/*}" ] && fail \(Self.quote(String(localized: "源文件夹和目标文件夹相同。")))
            # A mount ID also distinguishes bind mounts that share a device number.
            mount_id() {
                while read -r key value rest; do
                    if [ "$key" = mnt_id: ]; then printf '%s' "$value"; return 0; fi
                done < "/proc/self/fdinfo/$1"
                return 1
            }
            exec 3<"${src%/*}" 4<"${dest%/*}"
            source_mount=$(mount_id 3) && target_mount=$(mount_id 4) || fail \(Self.quote(String(localized: "无法确认源和目标位于同一存储区。")))
            exec 3<&- 4<&-
            [ -n "$source_mount" ] && [ "$source_mount" = "$target_mount" ] || fail \(Self.quote(String(localized: "只能在同一存储区内移动文件。")))
        fi
        state=$(\(Self.destinationScript))
        if [ "$state" = missing ]; then
            if mv -nT "$src" "$dest" 2>/dev/null && [ ! -e "$src" ] && [ ! -L "$src" ] && [ -f "$dest" ] && [ ! -L "$dest" ]; then
                printf placed
                exit 0
            fi
            state=$(\(Self.destinationScript))
            [ "$state" != missing ] || fail \(Self.quote(String(localized: "无法将文件移到目标位置。")))
        elif [ "$state" = file ] && [ \(replacing ? "1" : "0") = 1 ]; then
            mv -fT "$src" "$dest" || exit 1
            [ ! -e "$src" ] && [ ! -L "$src" ] && [ -f "$dest" ] && [ ! -L "$dest" ] || fail \(Self.quote(String(localized: "无法确认文件已移到目标位置。")))
            printf 'placed\\0'
            # Shared storage can keep the existing spelling of a replaced file.
            if inode=$(stat -c %i "$dest" 2>/dev/null); then
                find -H "${dest%/*}" -mindepth 1 -maxdepth 1 -inum "$inode" -print0 2>/dev/null || :
            fi
            exit 0
        fi
        printf '%s' "$state"
        """, on: folder.deviceID)
        let fields = output.split(separator: 0)
        let status = fields.first.map { String(decoding: $0, as: UTF8.self) }
        if status == "placed" {
            let names = fields.dropFirst().compactMap { path in
                String(bytes: path, encoding: .utf8)?.split(separator: "/").last.map(String.init)
            }
            let actualName = names.first { $0.utf8.elementsEqual(name.utf8) }
                ?? names.first { $0.caseInsensitiveCompare(name) == .orderedSame }
                ?? (names.count == 1 ? names.first : nil)
                ?? name
            return .placed(name: actualName)
        }
        if let status, let state = Destination(rawValue: status), state != .missing {
            return .conflict(state)
        }
        throw ADBError.invalidListing
    }

    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    private static let destinationScript = """
    if [ -L "$dest" ]; then printf other
    elif [ -f "$dest" ]; then printf file
    elif [ -e "$dest" ]; then printf other
    else printf missing
    fi
    """

    private static func quote(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func shell(_ script: String, on deviceID: AndroidDevice.Connection) async throws -> Data {
        try await run(deviceID.arguments + ["shell", "-n", "-T", script])
    }

    private func runTransfer(_ arguments: [String], progress: @escaping ByteProgress,
                             measure: @escaping @Sendable () async -> Int64?) async throws {
        // ADB may buffer progress when stdout is a pipe. The staging payload grows with the transfer.
        let monitor = Task.detached(priority: .utility) {
            var lastSize: Int64 = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(750)) }
                catch { return }
                if let size = await measure(), size > lastSize {
                    lastSize = size
                    await MainActor.run {
                        if !Task.isCancelled { progress(size) }
                    }
                }
            }
        }
        defer { monitor.cancel() }
        _ = try await run(arguments)
    }

    private func run(_ arguments: [String]) async throws -> Data {
        try await Task.detached(priority: .utility) {
            let candidates = ["/opt/homebrew/bin/adb", "\(NSHomeDirectory())/Library/Android/sdk/platform-tools/adb", "/usr/local/bin/adb"]
            guard let adb = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
                throw ADBError.unavailable
            }
            let process = Process()
            let stdout = Pipe()
            // Drain stdout while the process runs. A separate file keeps stderr from blocking a full pipe.
            let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            guard FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw ADBError.failed(String(localized: "无法创建 ADB 日志。"))
            }
            defer { try? FileManager.default.removeItem(at: log) }
            let stderr = try FileHandle(forWritingTo: log)
            defer { try? stderr.close() }
            process.executableURL = URL(fileURLWithPath: adb)
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = stdout
            process.standardError = stderr
            try process.run()
            // `adb devices` can start a server that normally redirects its own output.
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let errors = String(decoding: try Data(contentsOf: log), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let status = Int(process.terminationStatus)
                throw ADBError.failed(errors.isEmpty ? String(localized: "ADB 命令失败（\(status)）。") : errors)
            }
            return data
        }.value
    }
}

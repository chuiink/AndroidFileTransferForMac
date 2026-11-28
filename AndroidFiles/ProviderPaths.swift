import FileProvider
import Foundation

struct ProviderPath: Hashable, Codable, Sendable {
    let components: [String]

    var remotePath: String { (["/sdcard"] + components).joined(separator: "/") }
    var parent: Self { Self(components: Array(components.dropLast())) }
    var isTrashed: Bool { components.first == ".androidfiles-trash" }
    var isTrashRootItem: Bool { isTrashed && components.count == 3 }
    var identifier: NSFileProviderItemIdentifier {
        components.isEmpty ? .rootContainer : NSFileProviderItemIdentifier(Data(components.joined(separator: "/").utf8).base64EncodedString())
    }

    init(components: [String]) { self.components = components }

    static func isVisibleName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.hasPrefix(".androidfiles-")
            && !name.contains("/") && !name.utf8.contains(0)
    }

    func child(named name: String) throws -> Self {
        guard Self.isVisibleName(name) else { throw CocoaError(.fileWriteInvalidFileName) }
        return Self(components: components + [name])
    }

    func isAtOrBelow(_ ancestor: Self) -> Bool {
        components.starts(with: ancestor.components) { $0.utf8.elementsEqual($1.utf8) }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.remotePath.utf8.elementsEqual(rhs.remotePath.utf8)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(identifier.rawValue)
    }

    init(identifier: NSFileProviderItemIdentifier) throws {
        if identifier == .rootContainer {
            components = []
            return
        }
        guard let data = Data(base64Encoded: identifier.rawValue), let path = String(data: data, encoding: .utf8) else {
            throw NSFileProviderError(.noSuchItem)
        }
        let parts = path.components(separatedBy: "/")
        guard parts.allSatisfy(Self.isVisibleName) else {
            throw NSFileProviderError(.noSuchItem)
        }
        components = parts
    }

    static func domainID(serial: String) -> NSFileProviderDomainIdentifier {
        let encoded = Data(serial.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
        return NSFileProviderDomainIdentifier("android-" + encoded)
    }

    static func serial(in domain: NSFileProviderDomainIdentifier) -> String? {
        guard domain.rawValue.hasPrefix("android-") else { return nil }
        let value = domain.rawValue.dropFirst(8).replacingOccurrences(of: "_", with: "/").replacingOccurrences(of: "-", with: "+")
        guard let bytes = Data(base64Encoded: value), let serial = String(data: bytes, encoding: .utf8),
              !serial.isEmpty, serial.utf8.count <= 512, !serial.contains(where: { $0.isWhitespace || $0 == "\0" }) else { return nil }
        return serial
    }
}

// Keep the original path-based identifiers for items already shown in Finder.
// A reserved identifier is never assigned to another item after a move or deletion.
struct ProviderIdentifiers {
    struct Metadata: Codable {
        var creationDate: Date?
        var lastUsedDate: Date?
        var tagData: Data?
        var extendedAttributes: [String: Data]?
        var fileSystemFlags: UInt?
        var fileType: UInt32?
        var fileCreator: UInt32?
        var contentType: String?
    }

    private struct Record: Codable {
        var path: ProviderPath?
        var metadata: Metadata?
    }

    private let url: URL
    private var records: [String: Record]
    private var identifiers: [ProviderPath: String]
    private var dirty = false

    init(domain: NSFileProviderDomainIdentifier) throws {
        url = try ProviderJournal(domain: domain).directory.appending(component: "identifiers.state")
        do {
            records = try JSONDecoder().decode([String: Record].self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            records = [:]
        }
        identifiers = [:]
        for (id, record) in records {
            if let path = record.path { identifiers[path] = id }
        }
    }

    func path(for id: NSFileProviderItemIdentifier) throws -> ProviderPath {
        if let record = records[id.rawValue] {
            guard let path = record.path else { throw NSFileProviderError(.noSuchItem) }
            return path
        }
        let path = try ProviderPath(identifier: id)
        guard identifiers[path] == nil else { throw NSFileProviderError(.noSuchItem) }
        return path
    }

    func knownIdentifier(for path: ProviderPath) -> NSFileProviderItemIdentifier {
        identifiers[path].map { NSFileProviderItemIdentifier($0) } ?? path.identifier
    }

    var trashPaths: [ProviderPath] {
        identifiers.keys.filter(\.isTrashRootItem)
    }

    var knownPaths: [ProviderPath] { Array(identifiers.keys) }

    func metadata(for path: ProviderPath) -> Metadata {
        guard let id = identifiers[path] else { return Metadata() }
        return records[id]?.metadata ?? Metadata()
    }

    mutating func setMetadata(_ metadata: Metadata, for path: ProviderPath) {
        let id = register(path).rawValue
        records[id]?.metadata = metadata
        dirty = true
    }

    func identifierForRemoval(at path: ProviderPath) -> NSFileProviderItemIdentifier? {
        if let id = identifiers[path] { return NSFileProviderItemIdentifier(id) }
        if let activePath = records[path.identifier.rawValue]?.path, activePath != path { return nil }
        return path.identifier
    }

    mutating func register(_ path: ProviderPath, newIdentifier: String? = nil) -> NSFileProviderItemIdentifier {
        if path.components.isEmpty { return .rootContainer }
        if let id = identifiers[path] { return NSFileProviderItemIdentifier(id) }
        let preferred = newIdentifier ?? path.identifier.rawValue
        let id = records[preferred] == nil ? preferred : "item-" + UUID().uuidString
        identifiers[path] = id
        records[id] = Record(path: path, metadata: nil)
        dirty = true
        return NSFileProviderItemIdentifier(id)
    }

    mutating func relocate(_ source: ProviderPath, to destination: ProviderPath) {
        let moving = identifiers.filter { $0.key.isAtOrBelow(source) }
        _ = remove(destination)
        for (path, _) in moving { identifiers.removeValue(forKey: path) }
        for (path, id) in moving {
            let newPath = ProviderPath(components: destination.components + path.components.dropFirst(source.components.count))
            identifiers[newPath] = id
            records[id]?.path = newPath
            dirty = true
        }
    }

    mutating func remove(_ path: ProviderPath) -> [String] {
        let removed = identifiers.filter { $0.key.isAtOrBelow(path) }
        for (path, id) in removed {
            identifiers.removeValue(forKey: path)
            records[id]?.path = nil
            dirty = true
        }
        return Array(removed.values)
    }

    mutating func save() throws {
        guard dirty else { return }
        try JSONEncoder().encode(records).write(to: url, options: .atomic)
        dirty = false
    }
}

struct ProviderJournal {
    struct Change: Codable {
        let updated: [ProviderPath]
        let removed: [ProviderPath]
        var invalidatedPaths: [ProviderPath]? = nil
        var removedIdentifiers: [String]? = nil
    }

    fileprivate let directory: URL

    init(domain: NSFileProviderDomainIdentifier) throws {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "AndroidFilesProviderGroup") as? String,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw CocoaError(.fileNoSuchFile)
        }
        directory = container.appending(path: "FinderChanges", directoryHint: .isDirectory)
            .appending(component: domain.rawValue, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func record(_ change: Change) throws {
        let micros = Int64(Date().timeIntervalSince1970 * 1_000_000)
        let name = String(format: "%020lld", micros) + "-" + UUID().uuidString + ".json"
        try JSONEncoder().encode(change).write(to: directory.appending(component: name), options: .atomic)
    }

    func entries() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func read(_ url: URL) throws -> Change {
        try JSONDecoder().decode(Change.self, from: Data(contentsOf: url))
    }
}

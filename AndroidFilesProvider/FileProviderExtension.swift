import CryptoKit
import FileProvider
import Foundation
import OSLog
import UniformTypeIdentifiers

final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension {
    private static let logger = Logger(subsystem: "com.kenan.androidfiles.provider", category: "operations")
    private let domain: NSFileProviderDomain
    private let backend: ProviderADB?
    private let queue = DispatchQueue(label: "AndroidFiles.FileProvider", qos: .utility)

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        backend = ProviderPath.serial(in: domain.identifier).map(ProviderADB.init(serial:))
        super.init()
        queue.async {
            do {
                let root = ProviderPath(components: [])
                let paths = try ProviderIdentifiers(domain: domain.identifier).knownPaths
                try ProviderJournal(domain: domain.identifier).record(.init(updated: [root] + paths, removed: []))
                NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet) { _ in }
            } catch { Self.logger.error("Initial refresh failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    func invalidate() {}

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        queue.async { [backend, domain] in
            do {
                guard let backend else { throw NSFileProviderError(.serverUnreachable) }
                var identifiers = try ProviderIdentifiers(domain: domain.identifier)
                let path = try identifiers.path(for: identifier)
                let entry = try backend.item(at: path)
                let item = FinderDeviceItem(entry, identifiers: &identifiers)
                try identifiers.save()
                progress.completedUnitCount = 1
                completionHandler(item, nil)
            } catch {
                completionHandler(nil, error)
            }
        }
        return progress
    }

    func fetchContents(for identifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: -1)
        progress.isCancellable = true
        DispatchQueue.global(qos: .utility).async { [backend, domain, queue] in
            var partial: URL?
            do {
                guard let backend else { throw NSFileProviderError(.serverUnreachable) }
                guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
                let item = try queue.sync {
                    var identifiers = try ProviderIdentifiers(domain: domain.identifier)
                    let path = try identifiers.path(for: identifier)
                    let item = FinderDeviceItem(try backend.item(at: path), identifiers: &identifiers)
                    try identifiers.save()
                    return item
                }
                let entry = item.entry
                if progress.isCancelled { throw CocoaError(.userCancelled) }
                guard !entry.isDirectory else { throw CocoaError(.fileReadUnknown) }
                if let requestedVersion, requestedVersion.contentVersion != entry.version.contentVersion {
                    throw NSFileProviderError(.versionNoLongerAvailable)
                }
                let url = try manager.temporaryDirectoryURL().appending(component: UUID().uuidString)
                partial = url
                try backend.pull(entry, to: url, progress: progress)
                if progress.isCancelled { throw CocoaError(.userCancelled) }
                let current = try queue.sync {
                    var identifiers = try ProviderIdentifiers(domain: domain.identifier)
                    let path = try identifiers.path(for: identifier)
                    let item = FinderDeviceItem(try backend.item(at: path), identifiers: &identifiers)
                    try identifiers.save()
                    return item
                }
                guard current.entry.version.contentVersion == entry.version.contentVersion else {
                    throw NSFileProviderError(.versionNoLongerAvailable)
                }
                completionHandler(url, current, nil)
            } catch {
                Self.logger.error("Download failed: \(String(describing: error), privacy: .public)")
                if let partial { try? FileManager.default.removeItem(at: partial) }
                completionHandler(nil, nil, error)
            }
        }
        return progress
    }

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
                    options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        mutate { backend, identifiers, progress, change in
            let parent = try identifiers.path(for: itemTemplate.parentItemIdentifier)
            guard !itemTemplate.filename.hasPrefix(".androidfiles-") else { throw NSFileProviderError(.excludedFromSync) }
            let path = try parent.child(named: itemTemplate.filename)
            let type = itemTemplate.contentType ?? .data
            guard !type.conforms(to: .symbolicLink), !type.conforms(to: .package) else {
                throw NSFileProviderError(.excludedFromSync)
            }
            let directory = type.conforms(to: .directory)
            // Finder reuses the creation template identifier when replaying a request.
            let templateHash = SHA256.hash(data: Data(itemTemplate.itemIdentifier.rawValue.utf8))
            let replayID = "created-" + templateHash.map { String(format: "%02x", $0) }.joined()
            if let existing = try Self.existingItem(at: path, using: backend) {
                if identifiers.knownIdentifier(for: path).rawValue == replayID ||
                    (options.contains(.mayAlreadyExist) && url == nil && existing.isDirectory == directory) {
                    try Self.applyMetadata(from: itemTemplate, fields: fields, at: path, using: backend, identifiers: &identifiers)
                    return FinderDeviceItem(try backend.item(at: path), identifiers: &identifiers)
                }
                throw try Self.collision(at: path, using: backend, identifiers: &identifiers)
            }
            if !directory, url == nil {
                if options.contains(.mayAlreadyExist) { return nil }
                throw CocoaError(.fileReadNoSuchFile)
            }
            do {
                try backend.install(at: path, directory: directory, contents: url, progress: progress)
            } catch let error as NSFileProviderError where error.code == .filenameCollision {
                throw try Self.collision(at: path, using: backend, identifiers: &identifiers)
            }
            _ = identifiers.remove(path)
            _ = identifiers.register(path, newIdentifier: replayID)
            try identifiers.save()
            try Self.applyMetadata(from: itemTemplate, fields: fields, at: path, using: backend, identifiers: &identifiers)
            change = .init(updated: [path], removed: [])
            return FinderDeviceItem(try backend.item(at: path), identifiers: &identifiers)
        } completion: { item, error in
            completionHandler(item, [], false, error)
        }
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion,
                    changedFields: NSFileProviderItemFields, contents newContents: URL?, options: NSFileProviderModifyItemOptions,
                    request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        mutate { backend, identifiers, progress, change in
            let source = try identifiers.path(for: item.itemIdentifier)
            guard !source.components.isEmpty else { throw CocoaError(.fileWriteNoPermission) }
            let current = try backend.item(at: source)
            let trashing = changedFields.contains(.parentItemIdentifier) && item.parentItemIdentifier == .trashContainer
            let parent = changedFields.contains(.parentItemIdentifier) && !trashing
                ? try identifiers.path(for: item.parentItemIdentifier) : source.parent
            let name = changedFields.contains(.filename) ? item.filename : source.components[source.components.count - 1]
            let target = trashing ? try backend.trashDestination(named: name) : try parent.child(named: name)
            let hasContents = changedFields.contains(.contents) && !current.isDirectory
            if hasContents && newContents == nil { throw CocoaError(.fileReadNoSuchFile) }
            if current.isDirectory && parent.isAtOrBelow(source) { throw CocoaError(.fileWriteInvalidFileName) }
            if !current.matchesIdentity(of: version) ||
                (options.contains(.failOnConflict) || hasContents) && version.contentVersion != current.version.contentVersion {
                throw NSFileProviderError(.localVersionConflictingWithServer)
            }
            guard target != source || hasContents else {
                try Self.applyMetadata(from: item, fields: changedFields, at: source, using: backend, identifiers: &identifiers)
                change = .init(updated: [source], removed: [])
                return FinderDeviceItem(try backend.item(at: source), identifiers: &identifiers)
            }
            _ = identifiers.register(source)
            if current.isDirectory {
                for path in try backend.descendants(of: source) { _ = identifiers.register(path) }
            }
            do {
                try backend.install(at: target, replacing: current, contents: hasContents ? newContents : nil, progress: progress)
            } catch let error as NSFileProviderError where error.code == .filenameCollision {
                throw try Self.collision(at: target, using: backend, identifiers: &identifiers)
            }
            if target != source { identifiers.relocate(source, to: target) }
            try identifiers.save()
            try Self.applyMetadata(from: item, fields: changedFields, at: target, using: backend, identifiers: &identifiers)
            change = .init(updated: [target], removed: [], invalidatedPaths: target == source ? nil : [source])
            return FinderDeviceItem(try backend.item(at: target), identifiers: &identifiers)
        } completion: { item, error in
            completionHandler(item, [], false, error)
        }
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        mutate { backend, identifiers, _, change in
            let path: ProviderPath
            do {
                path = try identifiers.path(for: identifier)
            } catch let error as NSFileProviderError where error.code == .noSuchItem {
                return nil
            }
            guard !path.components.isEmpty else { throw NSFileProviderError(.deletionRejected) }
            _ = identifiers.register(path)
            if let entry = try Self.existingItem(at: path, using: backend) {
                let item = FinderDeviceItem(entry, identifiers: &identifiers)
                // File Provider can delete children before asking to delete their parent.
                guard entry.isDirectory ? entry.matchesIdentity(of: version) : version.contentVersion == entry.version.contentVersion else {
                    throw NSError.fileProviderErrorForRejectedDeletion(of: item)
                }
                let recursive = options.contains(.recursive)
                if entry.isDirectory && recursive {
                    for child in try backend.descendants(of: path) { _ = identifiers.register(child) }
                }
                try backend.delete(entry, recursively: recursive)
            }
            let removed = identifiers.remove(path)
            change = .init(updated: [], removed: [], invalidatedPaths: [path], removedIdentifiers: removed)
            return nil
        } completion: { _, error in
            completionHandler(error)
        }
    }

    private func mutate(_ operation: @escaping (ProviderADB, inout ProviderIdentifiers, Progress, inout ProviderJournal.Change?) throws -> FinderDeviceItem?,
                        completion: @escaping (FinderDeviceItem?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        progress.isCancellable = true
        queue.async { [backend, domain] in
            do {
                if progress.isCancelled { throw CocoaError(.userCancelled) }
                guard let backend else { throw NSFileProviderError(.serverUnreachable) }
                var identifiers = try ProviderIdentifiers(domain: domain.identifier)
                var change: ProviderJournal.Change?
                let item = try operation(backend, &identifiers, progress, &change)
                try identifiers.save()
                progress.completedUnitCount = progress.totalUnitCount
                completion(item, nil)
                if let change, (try? ProviderJournal(domain: domain.identifier).record(change)) != nil {
                    NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet) { _ in }
                }
            } catch {
                Self.logger.error("Mutation failed: \(String(describing: error), privacy: .public)")
                completion(nil, error)
            }
        }
        return progress
    }

    fileprivate static func existingItem(at path: ProviderPath, using backend: ProviderADB) throws -> ProviderEntry? {
        do {
            return try backend.item(at: path)
        } catch let error as NSFileProviderError where error.code == .noSuchItem {
            return nil
        }
    }

    private static func applyMetadata(from item: NSFileProviderItem, fields: NSFileProviderItemFields,
                                      at path: ProviderPath, using backend: ProviderADB,
                                      identifiers: inout ProviderIdentifiers) throws {
        var metadata = identifiers.metadata(for: path)
        if item.contentType?.conforms(to: .aliasFile) == true { metadata.contentType = UTType.aliasFile.identifier }
        if fields.contains(.fileSystemFlags) { metadata.fileSystemFlags = item.fileSystemFlags?.rawValue }
        if fields.contains(.typeAndCreator), let type = item.typeAndCreator {
            metadata.fileType = type.type
            metadata.fileCreator = type.creator
        }
        if fields.contains(.creationDate) { metadata.creationDate = item.creationDate ?? nil }
        if fields.contains(.lastUsedDate) { metadata.lastUsedDate = item.lastUsedDate ?? nil }
        if fields.contains(.tagData) { metadata.tagData = item.tagData ?? nil }
        if fields.contains(.extendedAttributes) { metadata.extendedAttributes = item.extendedAttributes }
        if fields.contains(.contentModificationDate), let date = item.contentModificationDate ?? nil {
            try backend.setModificationDate(date, at: path)
        }
        identifiers.setMetadata(metadata, for: path)
    }

    private static func collision(at path: ProviderPath, using backend: ProviderADB,
                                  identifiers: inout ProviderIdentifiers) throws -> NSError {
        let entries = try backend.entries(in: path.parent)
        if let entry = entries.first(where: { $0.path == path }) ?? entries.first(where: {
            $0.path.components.last?.caseInsensitiveCompare(path.components.last ?? "") == .orderedSame
        }) {
            let item = FinderDeviceItem(entry, identifiers: &identifiers)
            try identifiers.save()
            return NSError.fileProviderErrorForCollision(with: item)
        }
        return NSFileProviderError(.filenameCollision) as NSError
    }

    func enumerator(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        guard let backend else { throw NSFileProviderError(.serverUnreachable) }
        return FinderDeviceEnumerator(identifier: identifier, domain: domain.identifier, backend: backend, queue: queue)
    }
}

private final class FinderDeviceItem: NSObject, NSFileProviderItem {
    let entry: ProviderEntry

    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    private let metadata: ProviderIdentifiers.Metadata

    init(_ entry: ProviderEntry, identifiers: inout ProviderIdentifiers) {
        self.entry = entry
        itemIdentifier = identifiers.register(entry.path)
        parentItemIdentifier = entry.path.isTrashRootItem ? .trashContainer : identifiers.register(entry.path.parent)
        metadata = identifiers.metadata(for: entry.path)
    }
    var filename: String { entry.path.components.last ?? String(localized: "内部共享存储") }
    var contentType: UTType {
        if entry.isDirectory { return .folder }
        if let type = metadata.contentType, let type = UTType(type) { return type }
        return UTType(filenameExtension: (filename as NSString).pathExtension) ?? .data
    }
    var capabilities: NSFileProviderItemCapabilities {
        if entry.path.components.isEmpty { return [.allowsReading, .allowsWriting] }
        return [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsTrashing, .allowsDeleting]
    }
    var itemVersion: NSFileProviderItemVersion {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let metadataVersion = Data(SHA256.hash(data: (try? encoder.encode(metadata)) ?? Data()))
        return NSFileProviderItemVersion(contentVersion: entry.version.contentVersion,
                                         metadataVersion: entry.version.metadataVersion + metadataVersion)
    }
    var contentPolicy: NSFileProviderContentPolicy { .downloadLazily }
    var fileSystemFlags: NSFileProviderFileSystemFlags {
        var flags: NSFileProviderFileSystemFlags = [.userReadable, .userWritable]
        if entry.isDirectory { flags.insert(.userExecutable) }
        if let stored = metadata.fileSystemFlags {
            flags.formUnion(NSFileProviderFileSystemFlags(rawValue: stored).intersection([.hidden, .pathExtensionHidden]))
        }
        return flags
    }
    var typeAndCreator: NSFileProviderTypeAndCreator {
        NSFileProviderTypeAndCreator(type: metadata.fileType ?? 0, creator: metadata.fileCreator ?? 0)
    }
    var creationDate: Date? { metadata.creationDate ?? entry.modified }
    var lastUsedDate: Date? { metadata.lastUsedDate }
    var tagData: Data? { metadata.tagData }
    var extendedAttributes: [String: Data] { metadata.extendedAttributes ?? [:] }
    var documentSize: NSNumber? { entry.isDirectory ? nil : NSNumber(value: entry.size) }
    var contentModificationDate: Date? { entry.modified }
}

private final class FinderDeviceEnumerator: NSObject, NSFileProviderEnumerator {
    private let identifier: NSFileProviderItemIdentifier
    private let domain: NSFileProviderDomainIdentifier
    private let backend: ProviderADB
    private let queue: DispatchQueue
    private var timer: DispatchSourceTimer?
    private var snapshot: [ProviderPath: ProviderEntry] = [:]
    private var hasRefreshed = false

    init(identifier: NSFileProviderItemIdentifier, domain: NSFileProviderDomainIdentifier, backend: ProviderADB, queue: DispatchQueue) {
        self.identifier = identifier
        self.domain = domain
        self.backend = backend
        self.queue = queue
        super.init()
        if identifier != .workingSet && identifier != .trashContainer {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .seconds(3))
            timer.setEventHandler { [weak self] in self?.refresh() }
            self.timer = timer
            timer.resume()
        }
    }

    func invalidate() {
        timer?.cancel()
        timer = nil
    }

    deinit { timer?.cancel() }

    private func refresh() {
        do {
            var identifiers = try ProviderIdentifiers(domain: domain)
            let folder = try identifiers.path(for: identifier)
            let entries = try backend.entries(in: folder)
            let current = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0) })
            let updated = entries.filter { snapshot[$0.path] != $0 }.map(\.path)
            let removed = snapshot.keys.filter { current[$0] == nil }
            guard !hasRefreshed || !updated.isEmpty || !removed.isEmpty else { return }
            for entry in entries { _ = identifiers.register(entry.path) }
            try identifiers.save()
            try ProviderJournal(domain: domain).record(.init(updated: [folder] + updated, removed: Array(removed)))
            snapshot = current
            hasRefreshed = true
            NSFileProviderManager(for: NSFileProviderDomain(identifier: domain, displayName: ""))?
                .signalEnumerator(for: .workingSet) { _ in }
        } catch {
            // Reconnects are retried by the next timer tick.
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        if identifier != .workingSet { completionHandler(NSFileProviderSyncAnchor(Data())); return }
        queue.async { [domain] in
            do {
                let last = try ProviderJournal(domain: domain).entries().last?.lastPathComponent ?? ""
                completionHandler(NSFileProviderSyncAnchor(Data(last.utf8)))
            } catch {
                completionHandler(nil)
            }
        }
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        queue.async { [identifier, domain, backend] in
            do {
                var identifiers = try ProviderIdentifiers(domain: domain)
                let items: [FinderDeviceItem]
                if identifier == .trashContainer {
                    items = try identifiers.trashPaths.compactMap { path in
                        guard let entry = try FileProviderExtension.existingItem(at: path, using: backend) else { return nil }
                        return FinderDeviceItem(entry, identifiers: &identifiers)
                    }
                } else if identifier == .workingSet {
                    let journal = try ProviderJournal(domain: domain)
                    let changes = try Self.collectChanges(from: journal.entries(), journal: journal)
                    items = try Self.resolve(changes, using: backend, identifiers: &identifiers).updated
                } else {
                    let path = try identifiers.path(for: identifier)
                    items = try backend.entries(in: path).map { FinderDeviceItem($0, identifiers: &identifiers) }
                }
                try identifiers.save()
                for start in stride(from: 0, to: items.count, by: 200) {
                    observer.didEnumerate(Array(items[start..<min(start + 200, items.count)]))
                }
                observer.finishEnumerating(upTo: nil)
            } catch {
                observer.finishEnumeratingWithError(error)
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        if identifier == .trashContainer {
            observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
            return
        }
        if identifier != .workingSet {
            queue.async { [self] in
                do {
                    var identifiers = try ProviderIdentifiers(domain: domain)
                    let folder = try identifiers.path(for: identifier)
                    let items = try backend.entries(in: folder).map { FinderDeviceItem($0, identifiers: &identifiers) }
                    try identifiers.save()
                    observer.didUpdate(items)
                    observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(Data(UUID().uuidString.utf8)), moreComing: false)
                } catch { observer.finishEnumeratingWithError(error) }
            }
            return
        }
        queue.async { [domain, backend] in
            do {
                let journal = try ProviderJournal(domain: domain)
                let previous = String(decoding: anchor.rawValue, as: UTF8.self)
                let batch = Array(try journal.entries().lazy.filter { $0.lastPathComponent > previous }.prefix(200))
                guard let last = batch.last else {
                    observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
                    return
                }
                let changes = try Self.collectChanges(from: batch, journal: journal)
                var identifiers = try ProviderIdentifiers(domain: domain)
                let (updated, deleted) = try Self.resolve(changes, using: backend, identifiers: &identifiers)
                try identifiers.save()
                if !deleted.isEmpty { observer.didDeleteItems(withIdentifiers: Array(deleted)) }
                if !updated.isEmpty { observer.didUpdate(updated) }
                observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(Data(last.lastPathComponent.utf8)), moreComing: batch.count == 200)
            } catch {
                observer.finishEnumeratingWithError(error)
            }
        }
    }

    private struct Changes {
        var paths: [ProviderPath: Bool] = [:]
        var deleted: Set<NSFileProviderItemIdentifier> = []
    }

    private static func collectChanges(from urls: [URL], journal: ProviderJournal) throws -> Changes {
        var changes = Changes()
        for url in urls {
            let change = try journal.read(url)
            for item in change.removed + (change.invalidatedPaths ?? []) {
                changes.paths = changes.paths.filter { !$0.key.isAtOrBelow(item) }
            }
            for item in change.removed { changes.paths[item] = false }
            for item in change.updated { changes.paths[item] = true }
            for id in change.removedIdentifiers ?? [] {
                changes.deleted.insert(NSFileProviderItemIdentifier(id))
            }
        }
        return changes
    }

    private static func resolve(_ changes: Changes, using backend: ProviderADB,
                                identifiers: inout ProviderIdentifiers) throws -> (updated: [FinderDeviceItem], deleted: Set<NSFileProviderItemIdentifier>) {
        var updated: [FinderDeviceItem] = []
        var deleted = changes.deleted
        let paths = changes.paths.keys.sorted { $0.components.count < $1.components.count }
        for path in paths {
            if path.isTrashed && !path.isTrashRootItem { continue }
            if changes.paths[path] == true {
                do {
                    let item = FinderDeviceItem(try backend.item(at: path), identifiers: &identifiers)
                    updated.append(item)
                    continue
                } catch let error as NSFileProviderError where error.code == .noSuchItem {
                    // The item may have disappeared since the journal entry was written.
                }
            }
            if let id = identifiers.identifierForRemoval(at: path) { deleted.insert(id) }
        }
        deleted.subtract(updated.map(\.itemIdentifier))
        return (updated, deleted)
    }

}

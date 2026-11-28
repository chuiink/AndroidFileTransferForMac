import AppKit
import FileProvider

@MainActor
final class FinderProvider {
    private var registrations: [NSFileProviderDomainIdentifier: Task<NSFileProviderDomain, Error>] = [:]

    func manager(for device: AndroidDevice) async throws -> NSFileProviderManager {
        let id = ProviderPath.domainID(serial: device.id.serial)
        if registrations[id] == nil {
            registrations[id] = Task {
                let domains = try await NSFileProviderManager.domains()
                if let existing = domains.first(where: { $0.identifier == id }) { return existing }
                let domain = NSFileProviderDomain(identifier: id, displayName: "Android · \(device.name)")
                try await NSFileProviderManager.add(domain)
                return domain
            }
        }
        do {
            guard let registration = registrations[id],
                  let manager = NSFileProviderManager(for: try await registration.value) else {
                throw NSFileProviderError(.providerNotFound)
            }
            return manager
        } catch {
            registrations[id] = nil
            throw error
        }
    }

    func publish(_ change: ProviderJournal.Change, device: AndroidDevice) async {
        do {
            let manager = try await manager(for: device)
            try ProviderJournal(domain: ProviderPath.domainID(serial: device.id.serial)).record(change)
            try await manager.signalEnumerator(for: .workingSet)
        } catch {
            // An unavailable Finder integration must not invalidate a completed ADB operation.
        }
    }
}


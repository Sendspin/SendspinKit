import Foundation

/// Host-owned settings snapshot. Versions order changes within one client lifetime.
public struct ClientSettingsSnapshot: Sendable, Hashable {
    public let version: UInt64
    public let name: String
    public let multichannelGroup: MultichannelGroup?
    public let remoteNamingEnabled: Bool
    public let remoteMultichannelGroupEnabled: Bool
}

final class ClientSettingsRuntime: @unchecked Sendable {
    private let lock = NSLock()
    private let publicationLock = NSLock()
    private var value: ClientSettingsSnapshot
    private var subscribers: [UUID: AsyncStream<ClientSettingsSnapshot>.Continuation] = [:]
    private var finished = false

    func finish() {
        publicationLock.withLock {
            let continuations = lock.withLock {
                finished = true
                let current = Array(subscribers.values)
                subscribers.removeAll()
                return current
            }
            for continuation in continuations { continuation.finish() }
        }
    }

    init(name: String) {
        value = ClientSettingsSnapshot(
            version: 0,
            name: name,
            multichannelGroup: nil,
            remoteNamingEnabled: false,
            remoteMultichannelGroupEnabled: false
        )
    }

    var snapshot: ClientSettingsSnapshot { lock.withLock { value } }

    func changes() -> AsyncStream<ClientSettingsSnapshot> {
        let id = UUID()
        let stream = AsyncStream<ClientSettingsSnapshot>.makeStream()
        stream.continuation.onTermination = { [weak self] _ in self?.remove(id) }
        publicationLock.withLock {
            let current = lock.withLock {
                if !finished { subscribers[id] = stream.continuation }
                return (value, finished)
            }
            stream.continuation.yield(current.0)
            if current.1 { stream.continuation.finish() }
        }
        return stream.stream
    }

    private func remove(_ id: UUID) {
        _ = lock.withLock { subscribers.removeValue(forKey: id) }
    }

    func update(
        name: String? = nil,
        group: MultichannelGroup?? = nil,
        remoteNaming: Bool? = nil,
        remoteGroup: Bool? = nil,
        requireRemoteNaming: Bool = false,
        requireRemoteGroup: Bool = false
    ) {
        publicationLock.withLock {
            let publication = lock.withLock { () -> (ClientSettingsSnapshot, [AsyncStream<ClientSettingsSnapshot>.Continuation])? in
                guard !finished,
                      !requireRemoteNaming || value.remoteNamingEnabled,
                      !requireRemoteGroup || value.remoteMultichannelGroupEnabled else { return nil }
                let next = ClientSettingsSnapshot(
                    version: value.version &+ 1,
                    name: name ?? value.name,
                    multichannelGroup: group ?? value.multichannelGroup,
                    remoteNamingEnabled: remoteNaming ?? value.remoteNamingEnabled,
                    remoteMultichannelGroupEnabled: remoteGroup ?? value.remoteMultichannelGroupEnabled
                )
                guard next.name != value.name || next.multichannelGroup != value.multichannelGroup
                    || next.remoteNamingEnabled != value.remoteNamingEnabled
                    || next.remoteMultichannelGroupEnabled != value.remoteMultichannelGroupEnabled else { return nil }
                value = next
                return (next, Array(subscribers.values))
            }
            guard let (snapshot, subscribers) = publication else { return }
            for subscriber in subscribers { subscriber.yield(snapshot) }
        }
    }
}

import Foundation
import Network
import os

/// Discovers Sendspin servers on the local network via mDNS.
///
/// Once ``stopDiscovery()`` is called, the ``servers`` stream is finished and
/// cannot be restarted. Create a new `ServerDiscovery` instance if you need
/// to browse again.
public actor ServerDiscovery {
    private var browser: NWBrowser?
    /// Keyed by Bonjour service name — the canonical DNS-SD identity within a service type.
    private var discoveries: [String: DiscoveredServer] = [:]
    private var resolveGenerations: [String: UUID] = [:]
    private var browserEpoch: UUID?
    private var latestSequence: UInt64 = 0
    private var browseServices: [String: DiscoveryService] = [:]
    private var startBrowser: (@Sendable (DiscoveryCallbackSequence) -> Void)?
    private var resolveService: (@Sendable (DiscoveryResolution) -> Void)?

    /// Marked `nonisolated(unsafe)` because it is accessed in `deinit` (non-isolated).
    /// `AsyncStream.Continuation` is thread-safe; `finish()` is safe to call from any context.
    private nonisolated(unsafe) var updateContinuation: AsyncStream<[DiscoveredServer]>.Continuation?

    private var consecutiveFailures = 0
    private static let maxConsecutiveFailures = 3

    /// How long to wait for a service resolve before giving up.
    private static let resolveTimeout: Duration = .seconds(10)

    /// Connections resolving service endpoints to host:port.
    /// Tracked so they can be cancelled in ``stopDiscovery()``.
    /// Marked `nonisolated(unsafe)` because it is accessed in `deinit` (non-isolated).
    /// `NWConnection.cancel()` is thread-safe.
    private nonisolated(unsafe) var pendingResolves: [NWConnection] = []

    /// Timeout tasks for pending resolves, keyed by connection identity.
    /// Cancelled when the resolve completes or in ``stopDiscovery()``.
    /// Marked `nonisolated(unsafe)` because it is accessed in `deinit` (non-isolated).
    /// `Task.cancel()` is thread-safe.
    private nonisolated(unsafe) var resolveTimeoutTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    /// Stream of discovered servers (updates whenever servers appear/disappear)
    public let servers: AsyncStream<[DiscoveredServer]>

    /// Whether this discovery instance has been permanently stopped.
    /// Once `true`, ``startDiscovery()`` will throw and a new instance must be created.
    public var isTerminated: Bool {
        updateContinuation == nil
    }

    public init() {
        var continuation: AsyncStream<[DiscoveredServer]>.Continuation?
        servers = AsyncStream { continuation = $0 }
        updateContinuation = continuation
    }

    init(
        startBrowser: @escaping @Sendable (DiscoveryCallbackSequence) -> Void,
        resolveService: @escaping @Sendable (DiscoveryResolution) -> Void
    ) {
        var continuation: AsyncStream<[DiscoveredServer]>.Continuation?
        servers = AsyncStream { continuation = $0 }
        updateContinuation = continuation
        self.startBrowser = startBrowser
        self.resolveService = resolveService
    }

    /// Start discovering servers.
    /// - Throws: ``TerminatedError`` if this instance has been permanently stopped.
    public func startDiscovery() throws {
        guard browserEpoch == nil else { return }
        guard updateContinuation != nil else { throw TerminatedError() }
        let callbacks = DiscoveryCallbackSequence()
        browserEpoch = callbacks.epoch
        latestSequence = 0
        if let startBrowser {
            startBrowser(callbacks)
            return
        }

        let parameters = NWParameters()
        parameters.includePeerToPeer = true

        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: SendspinDefaults.serverServiceType, domain: nil),
            using: parameters
        )
        self.browser = browser

        browser.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleStateChange(state, epoch: callbacks.epoch) }
        }

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let snapshot = callbacks.snapshot(Self.services(from: results))
            Task { await self?.handleBrowseSnapshot(snapshot) }
        }

        browser.start(queue: DispatchQueue(label: "SendspinKit.discovery"))
    }

    /// Stop discovering servers.
    /// Finishes the ``servers`` stream — any `for await` loop consuming it will exit.
    /// This is terminal; create a new instance to browse again.
    public func stopDiscovery() {
        terminateStream()
    }

    // MARK: - Private

    /// Finish the servers stream and nil out the continuation, making this
    /// discovery instance permanently unable to yield new results.
    private func terminateStream() {
        invalidateBrowser()
        updateContinuation?.finish()
        updateContinuation = nil
    }

    /// Return discoveries sorted by name for stable ordering.
    /// `Dictionary.values` has no guaranteed order, so sorting prevents
    /// unnecessary UI reloads from non-deterministic element shuffling.
    func sortedDiscoveries() -> [DiscoveredServer] {
        discoveries.values.sorted { $0.name < $1.name }
    }

    func handleStateChange(_ state: NWBrowser.State, epoch: UUID) {
        guard browserEpoch == epoch, updateContinuation != nil else { return }
        switch state {
        case .ready:
            consecutiveFailures = 0
        case let .failed(error):
            Log.discovery.error("Browser failed: \(error)")
            invalidateBrowser()

            consecutiveFailures += 1
            guard consecutiveFailures < Self.maxConsecutiveFailures else {
                // swiftformat:disable:next redundantSelf
                Log.discovery.error("\(self.consecutiveFailures) consecutive failures — giving up")
                terminateStream()
                return
            }
            do {
                try startDiscovery()
            } catch {
                Log.discovery.error("Restart failed: \(error) — giving up")
                terminateStream()
            }
        case .setup, .cancelled, .waiting:
            break
        @unknown default:
            break
        }
    }

    private func invalidateBrowser() {
        browserEpoch = nil
        browser?.cancel()
        browser = nil
        browseServices.removeAll()
        resolveGenerations.removeAll()
        for connection in pendingResolves {
            connection.cancel()
        }
        for task in resolveTimeoutTasks.values {
            task.cancel()
        }
        pendingResolves.removeAll()
        resolveTimeoutTasks.removeAll()
        if !discoveries.isEmpty {
            discoveries.removeAll()
            updateContinuation?.yield([])
        }
    }

    private nonisolated static func services(from results: Set<NWBrowser.Result>) -> [String: DiscoveryService] {
        var services: [String: DiscoveryService] = [:]
        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint else { continue }
            let metadata: [String: String] = if case let .bonjour(txt) = result.metadata {
                txt.dictionary
            } else {
                [:]
            }
            services[name] = DiscoveryService(endpoint: result.endpoint, metadata: metadata)
        }
        return services
    }

    func handleBrowseSnapshot(_ snapshot: DiscoverySnapshot) {
        guard browserEpoch == snapshot.epoch, updateContinuation != nil, snapshot.sequence > latestSequence else { return }
        latestSequence = snapshot.sequence
        let previous = browseServices
        browseServices = snapshot.services
        for name in previous.keys where snapshot.services[name] == nil {
            resolveGenerations.removeValue(forKey: name)
            discoveries.removeValue(forKey: name)
        }
        updateContinuation?.yield(sortedDiscoveries())
        for (name, service) in snapshot.services where previous[name] != service {
            let resolution = DiscoveryResolution(epoch: snapshot.epoch, generation: UUID(), name: name, service: service)
            resolveGenerations[name] = resolution.generation
            if let resolveService {
                resolveService(resolution)
            } else {
                resolveAndAdd(resolution)
            }
        }
    }

    private func resolveAndAdd(_ resolution: DiscoveryResolution) {
        let name = resolution.name
        let descriptor = resolution.service.endpoint
        let connection = NWConnection(to: descriptor, using: .tcp)
        let connectionID = ObjectIdentifier(connection)
        pendingResolves.append(connection)

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                Task {
                    await self?.completeResolution(resolution, remoteEndpoint: connection.currentPath?.remoteEndpoint)
                    connection.cancel()
                }
            case .failed:
                Log.discovery.error("Resolve connection failed for \(name)")
                connection.cancel()
            case .cancelled:
                // Terminal state for all paths (.ready → cancel, .failed → cancel,
                // timeout cancel, or external cancel from stopDiscovery).
                // Single cleanup point.
                // Break the connection → handler → connection cycle; whether NW releases
                // the handler itself after `.cancelled` is unspecified.
                connection.stateUpdateHandler = nil
                Task { await self?.resolveCompleted(connection, id: connectionID) }
            case .setup, .preparing, .waiting:
                break
            @unknown default:
                break
            }
        }

        connection.start(queue: .global(qos: .userInitiated))

        // Cancel the resolve if it hasn't completed within the timeout.
        // Prevents connections stuck in .waiting from accumulating indefinitely.
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: Self.resolveTimeout)
            guard !Task.isCancelled, await self?.isPendingResolve(connection) == true else { return }
            Log.discovery.warning("Resolve timed out for \(name)")
            connection.cancel()
        }
        resolveTimeoutTasks[connectionID] = timeoutTask
    }

    /// Check if a connection is still in the pending resolves list.
    private func isPendingResolve(_ connection: NWConnection) -> Bool {
        pendingResolves.contains { $0 === connection }
    }

    /// Clean up tracking for a completed/cancelled resolve connection.
    private func resolveCompleted(_ connection: NWConnection, id: ObjectIdentifier) {
        pendingResolves.removeAll { $0 === connection }
        resolveTimeoutTasks[id]?.cancel()
        resolveTimeoutTasks.removeValue(forKey: id)
    }

    /// Choose the user-facing display name from TXT metadata when supplied.
    static func displayName(serviceName: String, metadata: [String: String]) -> String {
        guard let txtName = metadata["name"], !txtName.isEmpty else {
            return serviceName
        }
        return txtName
    }

    func completeResolution(_ resolution: DiscoveryResolution, remoteEndpoint: NWEndpoint?) {
        let name = resolution.name
        guard browserEpoch == resolution.epoch, updateContinuation != nil,
              resolveGenerations[name] == resolution.generation,
              browseServices[name] == resolution.service,
              let server = Self.resolvedServer(
                  serviceName: name,
                  remoteEndpoint: remoteEndpoint,
                  metadata: resolution.service.metadata
              )
        else { return }

        discoveries[name] = server
        updateContinuation?.yield(sortedDiscoveries())
    }

    static func resolvedServer(serviceName: String, remoteEndpoint: NWEndpoint?, metadata: [String: String]) -> DiscoveredServer? {
        guard let remoteEndpoint,
              let endpoint = DiscoveredEndpoint.resolve([remoteEndpoint], path: metadata["path"])
        else { return nil }
        return DiscoveredServer(
            serviceName: serviceName,
            name: Self.displayName(serviceName: serviceName, metadata: metadata),
            url: endpoint.url,
            hostname: endpoint.hostname,
            port: endpoint.port,
            metadata: metadata
        )
    }

    /// Callers should call stopDiscovery() before releasing. The cancel/finish
    /// calls below are thread-safe no-ops if stopDiscovery() was already called.
    deinit {
        browser?.cancel()
        for connection in pendingResolves {
            connection.cancel()
        }
        for task in resolveTimeoutTasks.values {
            task.cancel()
        }
        updateContinuation?.finish()
    }
}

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

    /// Start discovering servers.
    /// - Throws: ``TerminatedError`` if this instance has been permanently stopped.
    public func startDiscovery() throws {
        guard browser == nil else { return }
        guard updateContinuation != nil else { throw TerminatedError() }

        let parameters = NWParameters()
        parameters.includePeerToPeer = true

        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: SendspinDefaults.serverServiceType, domain: nil),
            using: parameters
        )
        self.browser = browser

        browser.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleStateChange(state) }
        }

        browser.browseResultsChangedHandler = { [weak self] results, changes in
            Task { await self?.handleBrowseResults(results, changes: changes) }
        }

        browser.start(queue: .global(qos: .userInitiated))
    }

    /// Stop discovering servers.
    /// Finishes the ``servers`` stream — any `for await` loop consuming it will exit.
    /// This is terminal; create a new instance to browse again.
    public func stopDiscovery() {
        browser?.cancel()
        browser = nil
        discoveries.removeAll()
        resolveGenerations.removeAll()
        for connection in pendingResolves {
            connection.cancel()
        }
        pendingResolves.removeAll()
        for task in resolveTimeoutTasks.values {
            task.cancel()
        }
        resolveTimeoutTasks.removeAll()
        terminateStream()
    }

    // MARK: - Private

    /// Finish the servers stream and nil out the continuation, making this
    /// discovery instance permanently unable to yield new results.
    private func terminateStream() {
        updateContinuation?.finish()
        updateContinuation = nil
    }

    /// Return discoveries sorted by name for stable ordering.
    /// `Dictionary.values` has no guaranteed order, so sorting prevents
    /// unnecessary UI reloads from non-deterministic element shuffling.
    private func sortedDiscoveries() -> [DiscoveredServer] {
        discoveries.values.sorted { $0.name < $1.name }
    }

    private func handleStateChange(_ state: NWBrowser.State) {
        switch state {
        case .ready:
            consecutiveFailures = 0
        case let .failed(error):
            Log.discovery.error("Browser failed: \(error)")
            browser?.cancel()
            browser = nil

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

    private func handleBrowseResults(_: Set<NWBrowser.Result>, changes: Set<NWBrowser.Result.Change>) {
        for change in changes {
            switch change {
            case let .added(result):
                resolveAndAdd(result)

            case let .removed(result):
                removeServer(for: result)

            case .changed(old: _, new: let result, flags: _):
                resolveAndAdd(result)

            case .identical:
                break

            @unknown default:
                break
            }
        }
    }

    private func resolveAndAdd(_ result: NWBrowser.Result) {
        guard case let .service(name, type, domain, interface) = result.endpoint else {
            return
        }

        let generation = UUID()
        resolveGenerations[name] = generation
        // Create a temporary connection to resolve the service endpoint to host:port
        let descriptor = NWEndpoint.service(name: name, type: type, domain: domain, interface: interface)
        let connection = NWConnection(to: descriptor, using: .tcp)
        let connectionID = ObjectIdentifier(connection)
        pendingResolves.append(connection)

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                Task {
                    await self?.extractServerInfo(from: connection, result: result, name: name, generation: generation)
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

    private func extractServerInfo(from connection: NWConnection, result: NWBrowser.Result, name: String, generation: UUID) {
        guard case .service = result.endpoint, resolveGenerations[name] == generation,
              case let .bonjour(txtRecord) = result.metadata,
              let server = Self.resolvedServer(
                  serviceName: name,
                  remoteEndpoint: connection.currentPath?.remoteEndpoint,
                  metadata: txtRecord.dictionary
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

    private func removeServer(for result: NWBrowser.Result) {
        guard case let .service(name, _, _, _) = result.endpoint else { return }

        resolveGenerations.removeValue(forKey: name)
        if discoveries.removeValue(forKey: name) != nil {
            updateContinuation?.yield(sortedDiscoveries())
        }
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

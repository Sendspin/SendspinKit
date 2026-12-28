import Foundation

extension SendspinClient {
    public var settings: ClientSettingsSnapshot { settingsRuntime.snapshot }
    public var multichannelGroup: MultichannelGroup? { settings.multichannelGroup }

    /// Includes the current snapshot, then ordered changes from every session and local setter.
    public func settingsChanges() -> AsyncStream<ClientSettingsSnapshot> {
        settingsRuntime.changes()
    }

    /// Restore or change the friendly name, including while disconnected.
    public func setName(_ name: String) throws {
        try requireOpen()
        try WireValidation.localDisplay(name: name, deviceInfo: nil)
        settingsRuntime.update(name: name)
    }

    /// Restore or replace speaker assignments; nil removes the stored group.
    public func setMultichannelGroup(_ group: MultichannelGroup?) throws {
        try requireOpen()
        settingsRuntime.update(group: .some(group))
    }

    /// Enable only when the host persists accepted changes across restarts.
    public func setRemoteNamingEnabled(_ enabled: Bool) throws {
        try requireOpen()
        settingsRuntime.update(remoteNaming: enabled)
    }

    /// Reporting a restored group does not require enabling remote replacement.
    public func setRemoteMultichannelGroupEnabled(_ enabled: Bool) throws {
        try requireOpen()
        settingsRuntime.update(remoteGroup: enabled)
    }
}

import Foundation

/// Whether this device is paired with a server, mirroring Android's
/// `PairingStatus.kt`.
///
/// "Paired" means a handshake has succeeded against the URL the device is
/// configured with, not merely that a URL is stored. The confirmed URL is
/// kept under `BranchDamKeys.pairedServerUrl`, next to the configured one
/// (`BranchDamKeys.serverUrl`), which `PairingController.pair` writes when the
/// user connects; so a newly connected URL reads as unpaired until it answers.
public enum PairingStatus {
    /// The configured server URL, or nil when none (or only blanks) is stored.
    public static func storedServerUrl(defaults: UserDefaults = .standard) -> String? {
        guard let url = defaults.string(forKey: BranchDamKeys.serverUrl.rawValue),
              !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return url
    }

    /// The URL to open the engine with: the confirmed one while there is one,
    /// else the configured one (a Connect that has not answered yet, which
    /// `invalidateIfServerChanged` leaves without a confirmation). Older
    /// versions stored the configured URL per keystroke, so an install can
    /// still hold an edit there that was never connected.
    public static func engineServerUrl(defaults: UserDefaults = .standard) -> String? {
        if let paired = defaults.string(forKey: BranchDamKeys.pairedServerUrl.rawValue),
           !paired.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return paired
        }
        return storedServerUrl(defaults: defaults)
    }

    /// True only when a confirmed URL is recorded and equals the configured one.
    public static func isPaired(defaults: UserDefaults = .standard) -> Bool {
        isPaired(
            serverUrl: defaults.string(forKey: BranchDamKeys.serverUrl.rawValue) ?? "",
            pairedServerUrl: defaults.string(forKey: BranchDamKeys.pairedServerUrl.rawValue) ?? ""
        )
    }

    /// The same rule over the two values, for views that observe both keys
    /// with `@AppStorage`.
    public static func isPaired(serverUrl: String, pairedServerUrl: String) -> Bool {
        !pairedServerUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && pairedServerUrl == serverUrl
    }

    /// Records the configured URL as confirmed after a successful handshake.
    /// A no-op while no URL is stored.
    public static func confirmPairing(defaults: UserDefaults = .standard) {
        guard let url = storedServerUrl(defaults: defaults) else { return }
        if defaults.string(forKey: BranchDamKeys.pairedServerUrl.rawValue) != url {
            defaults.set(url, forKey: BranchDamKeys.pairedServerUrl.rawValue)
        }
    }

    /// Records `testedServerUrl` as confirmed, but only while it is still the
    /// configured URL. The handshake reaches the server the engine was opened
    /// with; another attempt may have stored a different URL since, and a URL
    /// that never answered must not read as paired.
    public static func confirmPairing(defaults: UserDefaults = .standard, testedServerUrl: String?) {
        guard let testedServerUrl, storedServerUrl(defaults: defaults) == testedServerUrl else { return }
        confirmPairing(defaults: defaults)
    }

    /// Called when `serverUrl` is about to be connected: a confirmation made
    /// for a different server no longer holds, so a device re-pointed at a
    /// mistyped URL is unpaired until that URL answers.
    public static func invalidateIfServerChanged(defaults: UserDefaults = .standard, serverUrl: String) {
        guard let confirmed = defaults.string(forKey: BranchDamKeys.pairedServerUrl.rawValue),
              confirmed != serverUrl else { return }
        defaults.removeObject(forKey: BranchDamKeys.pairedServerUrl.rawValue)
    }

    /// Once, on the first launch of the version that added the confirmed URL:
    /// an install that already has a configured URL was set up before the
    /// confirmation existed, so that URL counts as confirmed and existing
    /// users never see the prompt. A fresh install only gets the marker.
    public static func migrateIfNeeded(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: BranchDamKeys.pairedConfirmedMigrated.rawValue) else { return }
        if let url = storedServerUrl(defaults: defaults) {
            defaults.set(url, forKey: BranchDamKeys.pairedServerUrl.rawValue)
        }
        defaults.set(true, forKey: BranchDamKeys.pairedConfirmedMigrated.rawValue)
    }
}

/// The outcome of a pairing attempt (Settings' Save and Connect / Scan QR
/// Code, and the onboarding Pair page).
public enum PairingResult: Equatable {
    /// The handshake with the server URL succeeded.
    case connected(String)
    /// The attempt failed; the message is user-facing.
    case failed(String)

    /// Only an opened engine whose reachability check returned no error
    /// counts as connected.
    public static func from(initialized: Bool, connectionError: String?, serverUrl: String) -> PairingResult {
        guard initialized else {
            return .failed(String(localized: "Could not open the engine with these settings."))
        }
        if let connectionError {
            return .failed(connectionError)
        }
        return .connected(serverUrl)
    }
}

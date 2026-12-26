import Foundation
#if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
import BranchdamCore
#endif

/// A removal the server queued for this phone (`bindingGetPendingRemovals`).
public struct PendingRemoval: Codable, Equatable, Sendable {
    public let id: Int64
    public let localId: String
    public let fileName: String

    public init(id: Int64, localId: String, fileName: String) {
        self.id = id
        self.localId = localId
        self.fileName = fileName
    }
}

/// What the queue recorded about an item that may no longer be on the phone.
public struct LocalMediaInfo: Codable, Equatable, Sendable {
    public let fileName: String
    public let nodeUuid: String

    public init(fileName: String, nodeUuid: String) {
        self.fileName = fileName
        self.nodeUuid = nodeUuid
    }
}

/// The engine calls behind delete events and server removals, so tests can
/// substitute a fake. nil or "" means the engine could not answer, never
/// "no". Every method blocks: call them off the main actor.
public protocol DeleteSyncEngine: Sendable {
    func allMediaStatuses() -> [String: String]?
    func loadMediaStatus(localID: String) -> String?
    func isMediaOffloaded(localID: String) -> Bool
    func isDownloadedCopy(localID: String) -> Bool?
    func isRemovedByServer(localID: String) -> Bool?
    /// The event UUID, or "" when nothing was queued.
    func enqueueDeleteEvent(localID: String, scope: String) -> String
    /// Queues the restore of an item that is back on the phone, when a delete
    /// sent for it hid it on the server. The event UUID, "" when there is
    /// nothing to send, or nil when the engine could not answer.
    func enqueueRestoreEvent(localID: String) -> String?
    /// "ignore", "trash", "ask", "hide_and_review", or "" while unknown.
    func deleteAction() -> String
    func localMediaInfo(localID: String) -> LocalMediaInfo?
    func pendingRemovals() -> [PendingRemoval]?
    /// Keyed by `PendingRemoval.id`. False when nothing was stored.
    func recordRemovalResults(_ results: [Int64: String]) -> Bool
}

extension BranchDamCoreBridge: DeleteSyncEngine {

    public func isDownloadedCopy(localID: String) -> Bool? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return nil }
        return onQueryQueue {
            do {
                return try Self.callBindingBool { BranchdamBindingIsDownloadedCopy(localID, $0, $1) }
            } catch {
                NSLog("isDownloadedCopy failed: %@", String(describing: error))
                return nil
            }
        }
        #else
        return false
        #endif
    }

    public func isRemovedByServer(localID: String) -> Bool? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return nil }
        return onQueryQueue {
            do {
                return try Self.callBindingBool { BranchdamBindingIsRemovedByServer(localID, $0, $1) }
            } catch {
                NSLog("isRemovedByServer failed: %@", String(describing: error))
                return nil
            }
        }
        #else
        return false
        #endif
    }

    public func enqueueDeleteEvent(localID: String, scope: String) -> String {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return "" }
        return onQueryQueue {
            do {
                return try Self.callBindingString {
                    BranchdamBindingEnqueueDeleteEventWithScope(localID, scope, $0)
                }
            } catch {
                NSLog("enqueueDeleteEventWithScope failed: %@", String(describing: error))
                return ""
            }
        }
        #else
        return UUID().uuidString
        #endif
    }

    public func localMediaInfo(localID: String) -> LocalMediaInfo? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return nil }
        return onQueryQueue {
            do {
                let json = try Self.callBindingString { BranchdamBindingGetLocalMediaInfo(localID, $0) }
                return try JSONDecoder().decode(LocalMediaInfo.self, from: Data(json.utf8))
            } catch {
                NSLog("getLocalMediaInfo failed: %@", String(describing: error))
                return nil
            }
        }
        #else
        return nil
        #endif
    }

    public func pendingRemovals() -> [PendingRemoval]? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return nil }
        return onQueryQueue {
            do {
                let json = try Self.callBindingString { BranchdamBindingGetPendingRemovals($0) }
                return try JSONDecoder().decode([PendingRemoval].self, from: Data(json.utf8))
            } catch {
                NSLog("getPendingRemovals failed: %@", String(describing: error))
                return nil
            }
        }
        #else
        return []
        #endif
    }

    public func recordRemovalResults(_ results: [Int64: String]) -> Bool {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return false }
        let object = Dictionary(uniqueKeysWithValues: results.map { (String($0.key), $0.value) })
        guard let data = try? JSONEncoder().encode(object),
              let json = String(data: data, encoding: .utf8) else { return false }
        return onQueryQueue {
            do {
                try Self.callBinding { BranchdamBindingRecordRemovalResults(json, $0) }
                return true
            } catch {
                NSLog("recordRemovalResults failed: %@", String(describing: error))
                return false
            }
        }
        #else
        return true
        #endif
    }
}

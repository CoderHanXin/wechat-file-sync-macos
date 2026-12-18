import Foundation

enum EntityStatus: String, Codable { case unchecked, pending, ready, modified, missing, conflict }
enum SourceStatus: String, Codable { case pending, linked, detached, missing, conflict }
enum ContentOperationKind: String, Codable { case create, attach, legacy, permission, clearLink, restoreLink, archiveHard, convertHard, mergeHard }
enum ContentOperationPhase: String, Codable { case planned, installing, cleanup, rollback, conflict }
enum ContentCheckpoint { case planSaved, swapped, associationSaved, duplicateRemoved, permissionChanged, rollbackSwapped, rollbackLinkRemoved, completed, linkQuarantined, linkCleared, recoveryPrepared, recoveryInstalled }

struct RepairedGroup: Codable, Equatable {
    let archive: String
    let paths: [String]
    let mode: UInt16
    let digest: String
}

struct ContentEntity: Codable, Equatable {
    let id: String
    let accountID: String
    var relative: String
    let identity: Identity
    var info: FileInfo?
    var digest: String?
    var status: EntityStatus
    var protectionBefore: UInt16? = nil
    var protectionAfter: UInt16? = nil
    var verifiedToken: String? = nil
    var repairedGroup: RepairedGroup? = nil
}

enum SourceEndReason: String, Codable { case toolCleaned, external, reused, unknown }

struct ContentSource: Codable, Equatable {
    let id: String // Each reuse of a path creates a new source lifecycle.
    let accountID: String
    let relative: String
    var entityID: String
    let originalName: String
    let receivedIdentity: Identity
    let receivedDigest: String?
    var status: SourceStatus
    var active: Bool
    var linkRelative: String
    var hardLinked: Bool? = nil // nil is a pre-v5 symbolic link.
    var endReason: SourceEndReason? = nil
}

struct ContentOperation: Codable, Equatable {
    let id: String
    let accountID: String
    let entityID: String
    var sourceID: String?
    let kind: ContentOperationKind
    var phase: ContentOperationPhase = .planned
    let temporary: String
    let expected: FileInfo?
    let digest: String?
    let protect: Bool
    var beforeMode: UInt16? = nil
    var afterMode: UInt16? = nil
    var error: String? = nil
    var recoveryTargetID: String? = nil
    var installedIdentity: Identity? = nil
    var linkTargets: [String]? = nil // Durable intended link destinations, including interrupted retargets.
    var members: [String]? = nil // Exact source names for a verified hard-link group.
    var swappedQuarantine: Data? = nil // Exact system marker on our prepared link; never a source's original quarantine.
}

import Foundation

struct MapPackInventory: Equatable, Sendable {
    enum Origin: Equatable, Sendable {
        case managed(MapPackRecord)
        case manual
    }

    let fileName: String
    let size: Int64
    let origin: Origin
}

struct MapPackRecord: Codable, Equatable, Sendable {
    let region: MapManifest.Region
    let generatedAt: String
    let installedAt: Date
    let identity: MapFileIdentity
}

struct MapFileIdentity: Codable, Equatable, Sendable {
    let inode: UInt64
    let device: UInt64
    let size: Int64
    let modifiedAt: Date
}

enum MapPackFailure: Error, Codable, Equatable, Sendable {
    case busy, noSpace, notInCatalog, integrity, changedOnDisk, notInstalled, interrupted, retryLimit
    case http(Int), unsupportedCatalog(Int), invalidCatalog, invalidResponse
    case network(Int), storage(Int)

    init(_ error: any Error) {
        if let failure = error as? Self {
            self = failure
        } else if let catalog = error as? MapManifest.Invalid {
            switch catalog {
            case .unsupportedVersion(let version): self = .unsupportedCatalog(version)
            case .malformed: self = .invalidCatalog
            }
        } else if let catalog = error as? MapCatalog.Failure {
            switch catalog {
            case .http(let status): self = .http(status)
            case .invalidServer: self = .invalidResponse
            }
        } else {
            let underlying = error as NSError
            switch (underlying.domain, underlying.code) {
            case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError),
                (NSPOSIXErrorDomain, Int(POSIXErrorCode.ENOSPC.rawValue)):
                self = .noSpace
            case (NSURLErrorDomain, let code): self = .network(code)
            default: self = .storage(underlying.code)
            }
        }
    }
}

struct MapPackOperation: Codable, Equatable, Sendable {
    enum Command: Codable, Equatable, Sendable {
        case install(allowsCellular: Bool)
        case remove
    }

    enum RetryReason: Codable, Equatable, Sendable {
        case integrity, resumeConflict
    }

    enum Phase: Codable, Equatable, Sendable {
        case queued, transferring, waitingForNetwork, verifying, waitingForReaders, complete, cancelled
        case retrying(RetryReason)
        case failed(MapPackFailure)

        var occupiesTransferSlot: Bool { self == .transferring || self == .waitingForNetwork }

        var isTerminal: Bool {
            switch self {
            case .complete, .cancelled, .failed: true
            default: false
            }
        }
    }

    let id: UUID
    let code: String
    let command: Command
    var phase: Phase = .queued
    var receivedBytes: Int64 = 0
    var expectedBytes: Int64?
    var attemptID: UUID?
    var verifiedIdentity: MapFileIdentity?
    var region: MapManifest.Region?
    var generatedAt: String?
    var retries = 0
    var resumeData: MapTransfer.ResumeData?
    var resumed = false
}

struct MapCompletionReceipt: Codable, Sendable {
    let attempt: UUID
    let operation: MapPackOperation
}

struct MapPackJournal: Codable, Sendable {
    struct Commit: Codable, Sendable {
        let operation: UUID
        let code: String
        let old: MapPackRecord?
        let new: MapPackRecord?
    }

    var records: [String: MapPackRecord] = [:]
    var operations: [MapPackOperation] = []
    var commit: Commit?
}

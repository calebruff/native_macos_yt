import Observation
import VelaCore

/// One instance per account session. Tabs and feeds share these memberships.
/// A feed owns presentation and pagination, never a second copy of button state.
@MainActor
final class AccountLibrary {
    let namespace: String?
    let watchLater = LibraryMembership()
    let likes = LibraryMembership()
    let subscriptions = LibraryMembership()

    init(namespace: String? = nil) {
        self.namespace = namespace
    }
}

@MainActor
@Observable
final class LibraryMembership {
    struct Edit: Equatable {
        let id: String
        let value: Bool
        let intent: UInt64
    }

    private(set) var ids: Set<String> = []
    private var confirmedIntents: [String: UInt64] = [:]
    @ObservationIgnored private var sequence: UInt64 = 0
    @ObservationIgnored private var versions: [String: UInt64] = [:]
    @ObservationIgnored private(set) var lastCompletePage: UInt64 = 0

    // Side effects only (grid invalidation and persistence). Never used to
    // propagate values to tabs. Pages update their own grid in one batch.
    // Channel metadata is transient. It lets a subscription outlive its tab
    // without retaining a store or adding a second source of membership.
    @ObservationIgnored var onChange: ((String, Bool, ChannelSummary?) -> Void)?

    func beginRead() -> UInt64 { nextVersion() }

    private func nextVersion() -> UInt64 {
        sequence &+= 1
        return sequence
    }

    func beginEdit(_ id: String, value: Bool, intent: UInt64? = nil) -> Edit {
        let version = intent ?? nextVersion()
        sequence = max(sequence, version)
        return Edit(id: id, value: value, intent: version)
    }

    func supersedes(_ edit: Edit) -> Bool {
        confirmedIntents[edit.id, default: 0] > edit.intent
    }

    // Optimism belongs to the initiating control until a newer edit succeeds.
    func value(for id: String, pending: Edit? = nil) -> Bool {
        if let pending, pending.id == id, !supersedes(pending) {
            return pending.value
        }
        return ids.contains(id)
    }

    // A write competes with other writes in intent order. Its confirmation
    // fences off every read already started, including reads during the write.
    @discardableResult
    func confirm(_ edit: Edit, channel: ChannelSummary? = nil) -> Bool {
        guard !supersedes(edit) else { return false }
        confirmedIntents[edit.id] = edit.intent
        set(edit.id, to: edit.value, version: nextVersion())
        onChange?(edit.id, edit.value, channel)
        return true
    }

    // Even an unchanged value must advance the read barrier.
    @discardableResult
    func observe(_ id: String, value: Bool, at version: UInt64) -> Bool {
        guard accepts(id, at: version) else { return false }
        sequence = max(sequence, version)
        let changed = ids.contains(id) != value
        set(id, to: value, version: version)
        if changed { onChange?(id, value, nil) }
        return true
    }

    /// Batch-observes multiple IDs at `version` without emitting per-item `onChange` callbacks.
    /// Returns `true` if any ID's membership changed.
    func observeBatch(_ targetIDs: some Sequence<String>, value: Bool, at version: UInt64) -> Bool {
        var anyChanged = false
        for id in targetIDs {
            guard accepts(id, at: version) else { continue }
            sequence = max(sequence, version)
            if ids.contains(id) != value {
                anyChanged = true
            }
            set(id, to: value, version: version)
        }
        return anyChanged
    }

    func currentVersion(for id: String) -> UInt64 {
        max(lastCompletePage, versions[id, default: 0])
    }

    private func accepts(_ id: String, at version: UInt64) -> Bool {
        version >= currentVersion(for: id)
    }

    private func set(_ id: String, to value: Bool, version: UInt64) {
        versions[id] = version
        if value { ids.insert(id) } else { ids.remove(id) }
    }

    func allowsRow(_ id: String, at version: UInt64) -> Bool {
        ids.contains(id) || accepts(id, at: version)
    }

    // Disk data has no freshness guarantee and can only seed unknown IDs.
    func seed(_ cached: Set<String>) {
        guard lastCompletePage == 0 else { return }
        ids.formUnion(cached.filter { versions[$0] == nil })
    }

    // Only a complete traversal establishes a lower bound for every ID.
    // A partial response advances just the IDs it mentions. Replaying newer
    // observations over a complete snapshot makes delivery order irrelevant.
    // Returns false for pages superseded by a later complete traversal.
    @discardableResult
    func applyPage(_ incoming: Set<String>, at version: UInt64, complete: Bool) -> Bool {
        guard version >= lastCompletePage else { return false }
        if complete {
            var resolved = incoming
            versions = versions.filter { $0.value > version }
            for id in versions.keys {
                if ids.contains(id) { resolved.insert(id) } else { resolved.remove(id) }
            }
            lastCompletePage = version
            ids = resolved
            return true
        }
        let accepted = incoming.filter { accepts($0, at: version) }
        for id in accepted { versions[id] = version }
        ids.formUnion(accepted)
        return true
    }
}

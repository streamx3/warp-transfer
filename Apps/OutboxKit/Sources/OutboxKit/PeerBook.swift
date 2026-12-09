// SPDX-License-Identifier: MPL-2.0

import Foundation

extension PeerEntry {
    /// Takes what a snapshot of the device says about its state and who added it. `state` is
    /// `.online`, `.wrongGroupCode`, or `.other` for every other state (connecting, awaiting
    /// duplex, unreachable, offline).
    public mutating func sighted(_ state: LastState, isManual: Bool, isUserAdded: Bool, at now: Date) {
        // Once added by the user, always: the core says so only in the run it was added in.
        if isUserAdded { self.isUserAdded = true }
        self.isManual = isManual
        switch state {
        case .online:
            lastState = .online
            lastOnlineAt = now
        case .wrongGroupCode:
            lastState = .wrongGroupCode
        case .other:
            // Retrying after a different group code is still a different group code.
            if lastState == .online { lastState = .other }
        }
    }

    /// What a new process does to an entry it reads from peers.json: it has no connection yet,
    /// and an entry from a build before expiry gets its 30 days from now. One from a build
    /// before `isUserAdded` gets that once from `isManual`, which stood in for it: `sighted`
    /// rewrites `isManual` from every snapshot (DNS-SD finding the device clears it), and the
    /// core says a device was added by the user only in the run it was added in. True if it
    /// changed.
    public mutating func settleAtLaunch(now: Date) -> Bool {
        var changed = false
        if isUserAdded == nil {
            isUserAdded = isManual
            changed = true
        }
        if lastState == .online {
            lastState = .other
            changed = true
        }
        if addedAt == nil {
            addedAt = now
            changed = true
        }
        return changed
    }
}

/// The app's peers.json in memory (`PeerDirectory`): the entries it keeps for the share sheet,
/// and the devices it saw this run as strangers.
///
/// A device seen with another group code that the user did not add by address is never kept
/// (`PeerEntry.isStranger`), and neither is a device that has not been online with us, been
/// added by the user or been used (`PeerEntry.isWorthKeeping`). A stranger's entry is dropped,
/// but its id is remembered for the run: its later snapshots (it left; a Refresh or a resume
/// dialled it again; it could not be reached) carry nothing that says "another group code", and
/// without that they would make a new entry for it.
public struct PeerBook: Sendable {
    public private(set) var entries: [String: PeerEntry] = [:]
    /// Ids seen as strangers this run, until one comes online with us or the user adds it.
    public private(set) var strangers: Set<String> = []

    public init(_ entries: [PeerEntry] = []) {
        for entry in entries { self.entries[entry.id] = entry }
    }

    public subscript(id: String) -> PeerEntry? { entries[id] }

    /// The entry a snapshot of `id` updates: the one kept, else a new one first saved `now`. A
    /// new one of a stranger starts on the other group code, as it was last seen.
    public func entry(for id: String, title: String, acceptsText: Bool, now: Date) -> PeerEntry {
        entries[id] ?? PeerEntry(id: id, title: title, hostname: "", acceptsText: acceptsText,
                                 lastState: strangers.contains(id) ? .wrongGroupCode : .other,
                                 addedAt: now, isUserAdded: false)
    }

    /// Keeps `entry` if it is worth keeping and not a stranger's; drops it otherwise, and
    /// remembers a stranger. True if `entries` changed, so that a save is due.
    @discardableResult
    public mutating func store(_ entry: PeerEntry) -> Bool {
        if entry.isStranger {
            strangers.insert(entry.id)
            return entries.removeValue(forKey: entry.id) != nil
        }
        // Online with us since, or added by the user.
        strangers.remove(entry.id)
        guard entry.isWorthKeeping else { return entries.removeValue(forKey: entry.id) != nil }
        guard entries[entry.id] != entry else { return false }
        entries[entry.id] = entry
        return true
    }

    /// Drops `id`'s entry (Forget Device). True if there was one.
    @discardableResult
    public mutating func remove(_ id: String) -> Bool {
        entries.removeValue(forKey: id) != nil
    }

    /// What a save wrote (`PeerDirectory.kept`) becomes what is kept. The strangers stay known.
    public mutating func keepOnly(_ kept: [PeerEntry]) {
        entries = Dictionary(kept.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
}

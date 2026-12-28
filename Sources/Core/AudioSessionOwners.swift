import Foundation

/// Each channel has one owner. Its serial audio queue orders stop against late starts.
final class AudioSessionOwner {
    enum Role { case playback, microphone }
    let role: Role
    private(set) var stopped = false
    init(_ role: Role) { self.role = role }
    func stop() { stopped = true }
}

/// Access under the session lock. Engine rebuilds renew activation without accumulating claims.
struct AudioSessionOwners {
    private var players = Set<ObjectIdentifier>()
    private var microphones = Set<ObjectIdentifier>()
    var playing: Bool { !players.isEmpty }
    var recording: Bool { !microphones.isEmpty }

    mutating func acquire(_ owner: AudioSessionOwner) throws {
        guard !owner.stopped else { throw CancellationError() }
        switch owner.role {
        case .playback: players.insert(ObjectIdentifier(owner))
        case .microphone: microphones.insert(ObjectIdentifier(owner))
        }
    }

    /// Only a change in effective demand requires reconfiguring the shared session.
    mutating func release(_ owner: AudioSessionOwner) -> Bool {
        switch owner.role {
        case .playback: return players.remove(ObjectIdentifier(owner)) != nil && players.isEmpty && !recording
        case .microphone: return microphones.remove(ObjectIdentifier(owner)) != nil && microphones.isEmpty
        }
    }
}

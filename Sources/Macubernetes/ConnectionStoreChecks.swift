import Darwin
import Foundation

extension AppDelegate {
    func checkConnectionStore(_ sandbox: URL, _ profile: Profile, _ synthetic: String) async throws {
        guard qaMode, sandbox == SelfCheckPaths.sandbox else { throw Failure("isolated connection checks") }
        let folder = sandbox.appendingPathComponent("Profiles")
        let file = folder.appendingPathComponent("connections.json")
        let fs = FileManager.default
        var first = ConnectionStore(directory: folder)
        guard try first.load().isEmpty else { throw Failure("removed profile still persisted") }

        // The second window loaded an empty list before the first saved its encrypted profile.
        var second = first
        let deletion = try await second.prepare([])
        let vault = try await ConfigVault.shared.write(synthetic)
        var persisted = profile
        persisted.file = "managed://" + vault
        persisted.trustExec = true
        persisted.execDigest = "qa-transient-only"
        let replacement = try await first.prepare([persisted])
        let held = open(folder.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC)
        guard held >= 0, flock(held, LOCK_EX | LOCK_NB) == 0 else { throw Failure("fixture directory lock") }
        let blocked = (try? first.commit(replacement)) == nil
        close(held)
        guard blocked else { throw Failure("connection store ignored exclusive lock") }
        try first.commit(replacement)
        guard (try? second.commit(deletion)) == nil else { throw Failure("stale deletion overwrote connections") }

        let bytes = try Data(contentsOf: file)
        let stored = try second.load()
        guard stored.count == 1, stored[0].managedID == vault, !stored[0].trustExec, stored[0].execDigest.isEmpty,
            !String(decoding: bytes, as: UTF8.self).contains("synthetic-lab-token"),
            try fs.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600
        else { throw Failure("metadata privacy or permissions") }

        let stale = workspace
        let before = stale.sessions.map(\.id)
        do {
            try await stale.saveDraft(profile, contents: synthetic + "\n")
            throw Failure("stale workspace committed")
        } catch let error as Failure where error.localizedDescription.contains("其他进程") {}
        guard stale.sessions.map(\.id) == before, try Data(contentsOf: file) == bytes,
            try await ConfigVault.shared.read(vault) == synthetic
        else { throw Failure("vault lost after conflicting save") }
        let empty = try await first.prepare([])
        try first.commit(empty)
        try await ConfigVault.shared.remove(vault)

        let fresh = sandbox.appendingPathComponent("InitiallyAbsent")
        var a = ConnectionStore(directory: fresh)
        var b = a
        let pendingA = try await a.prepare([])
        let pendingB = try await b.prepare([])
        try a.commit(pendingA)
        guard (try? b.commit(pendingB)) == nil else { throw Failure("first save collision") }
        let link = fresh.appendingPathComponent("connections.json")
        try fs.removeItem(at: link)
        try fs.createSymbolicLink(at: link, withDestinationURL: file)
        guard (try? b.load()) == nil, (try? b.commit(pendingB)) == nil else { throw Failure("metadata link") }
        print("PASS independent connection stores, contention, stale edits and removal, vault and symlink safety")
    }
}

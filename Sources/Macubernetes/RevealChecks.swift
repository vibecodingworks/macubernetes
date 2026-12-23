import Foundation

extension AppDelegate {
    /// Exercise the actual SecretPanel load/publish/clear path, without exposing any
    /// value to a window, screenshot, clipboard, log or persistent test fixture.
    func checkSecretReveal() async throws {
        let w = workspace
        guard qaMode, let client = w.rpc, w.sessions.count == 2,
            w.sessions.allSatisfy({ $0.profile.demo && $0.isOnline }),
            let session = w.sessions.first(where: { $0.id == "tunnel" })
        else { throw Failure("isolated Secret visibility lab") }
        let rows = try await ExtraListing.read(client, profile: session.profile, namespace: "default", helm: false)
        guard let item = rows.latest.first(where: { $0.name == "demo-settings" && !$0.helm }) else {
            throw Failure("missing synthetic Secret")
        }
        let keys = try await ExplicitReveal.request(item, client: client, profile: session.profile)
        guard keys.keys == ["example", "sample.bin"], keys.values?.isEmpty != false, keys.editable == true,
            let version = keys.resourceVersion
        else { throw Failure("Secret key projection") }
        let target = SecretKeyTarget(key: "example", version: version)
        let binary = try await ExplicitReveal.request(
            item, target: SecretKeyTarget(key: "sample.bin", version: version), client: client,
            profile: session.profile)
        guard binary.values?.map(\.key) == ["sample.bin"], binary.values?.first?.encoding == "Base64"
        else { throw Failure("selected binary Secret key projection") }
        let request = RevealID(uid: item.uid, accessEpoch: session.accessEpoch, key: target.key)
        var revoked = session
        revoked.clearSensitiveSnapshots()
        guard !request.matches(item.uid, epoch: revoked.accessEpoch),
            !request.matches(nil, epoch: session.accessEpoch)
        else { throw Failure("Secret access scope") }

        // Simulate authorization loss between dispatch and completion of the real GET.
        var gates = 0
        var published = false
        var rejected = false
        await ExplicitReveal.display(
            item, target: target, client: client, profile: session.profile,
            authorized: {
                gates += 1
                return request.matches(item.uid, epoch: gates == 1 ? session.accessEpoch : revoked.accessEpoch)
            }, publish: { if $0 != nil { published = true } }, denied: { _, _ in rejected = true })
        guard gates == 2, !published, !rejected else { throw Failure("late Secret response") }

        let extended = ProcessInfo.processInfo.environment["KH_QA_REVEAL_TIMEOUT"] == "1"
        for expire in (extended ? [false, true] : [false]) {
            var start: ContinuousClock.Instant?
            var finish: ContinuousClock.Instant?
            var visible = false
            let task = Task { @MainActor in
                await ExplicitReveal.display(
                    item, target: target, client: client, profile: session.profile,
                    authorized: {
                        w.rpc === client
                            && w.sessions.contains {
                                $0.profile == session.profile && $0.generation == session.generation && $0.isOnline
                                    && request.matches(item.uid, epoch: $0.accessEpoch)
                            }
                    },
                    publish: { field in
                        visible = field?.key == target.key && field?.encoding == "UTF-8"
                        if visible { start = .now } else { finish = .now }
                    }, denied: { _, _ in rejected = true })
            }
            defer { task.cancel() }
            for _ in 0..<350 {
                if visible || rejected { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard let start, visible, !rejected else { throw Failure("synthetic Secret visibility") }
            if !expire { task.cancel() }
            await task.value
            guard !visible, !rejected, let finish else { throw Failure("Secret was not cleared") }
            let elapsed = start.duration(to: finish)
            if expire {
                guard elapsed >= .seconds(15), elapsed < .seconds(18) else { throw Failure("Secret timeout") }
                print("PASS 15-second Secret visibility timeout")
            } else {
                guard elapsed < .seconds(3) else { throw Failure("Secret visibility cancellation") }
            }
        }
        print("PASS Secret key-only details, selected UTF-8 and Base64 values, late replies and cancellation")
    }
}

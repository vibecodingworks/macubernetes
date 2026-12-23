import Darwin
import Foundation

/// A snapshot belongs to one app or import process. Only opaque vault references live here.
struct ConnectionStore: Sendable {
    private static let name = "connections.json"
    private static let limit = 16 << 20
    private let directory: URL
    private var original: Data?

    init(directory: URL) {
        self.directory = directory
    }

    private func openDirectory(create: Bool) throws -> Int32? {
        let path = directory.path
        if create {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && !create && errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure("无法打开本地连接目录。") }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            close(fd)
            throw Failure("本地连接目录权限不安全。")
        }
        return fd
    }

    private func read(_ dir: Int32) throws -> Data? {
        let fd = openat(dir, Self.name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure("无法打开本地连接记录。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
            info.st_nlink == 1, (1...Self.limit).contains(Int(info.st_size)),
            let data = try handle.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size
        else { throw Failure("本地连接记录无效。") }
        return data
    }

    mutating func load() throws -> [Profile] {
        guard let dir = try openDirectory(create: false) else {
            original = nil
            return []
        }
        defer { close(dir) }
        guard let bytes = try read(dir) else {
            original = nil
            return []
        }
        let profiles = try JSONDecoder().decode([Profile].self, from: bytes)
        guard Set(profiles.map { $0.id }).count == profiles.count,
            profiles.allSatisfy({ !$0.demo && UUID(uuidString: $0.id) != nil })
        else { throw Failure("连接记录无效或重复。") }
        original = bytes
        return profiles.map {
            var profile = $0
            profile.trustExec = false
            profile.execDigest = ""
            return profile
        }
    }

    // Sync the private temporary file off the UI actor, without holding a lock or
    // suspending between the user's final guard and the atomic replacement.
    final class Pending: Sendable {
        fileprivate let dir: Int32
        fileprivate let tmp = ".connections-" + UUID().uuidString
        fileprivate let bytes: Data
        fileprivate let baseline: Data?
        fileprivate init(_ dir: Int32, _ bytes: Data, _ baseline: Data?) {
            self.dir = dir
            self.bytes = bytes
            self.baseline = baseline
        }
        deinit {
            unlinkat(dir, tmp, 0)
            close(dir)
        }
    }

    @concurrent func prepare(_ profiles: [Profile]) async throws -> Pending {
        try Task.checkCancellation()
        let records = try profiles.map { profile in
            var p = profile
            p.trustExec = false
            p.execDigest = ""
            try p.validateMetadata()
            return p
        }
        let data = try JSONEncoder().encode(records)
        guard data.count <= Self.limit else { throw Failure("连接清单超过 16 MiB，未保存。") }
        guard let dir = try openDirectory(create: true) else { throw Failure("无法访问连接目录。") }
        let pending = Pending(dir, data, original)
        let fd = openat(dir, pending.tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure("无法创建本地连接记录。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        try Task.checkCancellation()
        return pending
    }

    mutating func commit(_ pending: Pending) throws {
        let dir = pending.dir
        // The directory survives a rename of connections.json. Never wait for another process.
        guard flock(dir, LOCK_EX | LOCK_NB) == 0 else {
            throw Failure("另一个进程正在保存连接，请稍后重试。")
        }
        defer { flock(dir, LOCK_UN) }
        guard original == pending.baseline, try read(dir) == original else {
            throw Failure("其他进程已更改连接清单。为保护新配置，本次操作未保存。请重新打开应用后再试。")
        }

        // The caller rolls back the new encrypted file on any thrown error. Never throw after commit.
        guard renameat(dir, pending.tmp, dir, Self.name) == 0 else { throw Failure("无法更新本地连接记录。") }
        original = pending.bytes
    }
}

import CryptoKit
import Darwin
import Foundation
import Security

/// Only opaque IDs cross into connections.json. Keep disk and Keychain I/O off the main actor.
actor ConfigVault {
    static let shared = ConfigVault()
    private static let limit = Profile.kubeconfigLimit
    private static let overhead = 1 + 12 + 16  // format byte, GCM nonce, authentication tag
    private let previewKey: SymmetricKey?
    private var temporaryDirectory: URL?

    private init() {
        let preview =
            CommandLine.arguments.contains("--self-check")
            || CommandLine.arguments.contains("--preview-only")
            || CommandLine.arguments.dropFirst().first == "--check-kubeconfig"
        previewKey = preview ? SymmetricKey(size: .bits256) : nil
    }

    private struct VaultError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
        static let disk = VaultError("无法访问独立配置目录，请检查权限和磁盘空间。")
        static let invalid = VaultError("无法验证配置内容，文件可能已损坏或密钥不匹配。")
        static let key = VaultError("无法访问配置密钥，请检查登录钥匙串是否已解锁，并允许 Macubernetes 访问。")
    }

    // Persist the backend identifier so upgrading from an ad hoc to a provisioned build
    // can still read earlier files. Never fall back to another backend on access denial.
    private enum Backend: UInt8 {
        case login = 1
        case protected = 2
        case preview = 3

        static var current: Self {
            guard let task = SecTaskCreateFromSelf(nil) else { return .login }
            let groups =
                SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) as? [String]
            let appID =
                SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil)
                as? String
            return groups?.isEmpty == false || appID?.isEmpty == false ? .protected : .login
        }
    }

    private func key(for backend: Backend, create: Bool) throws -> SymmetricKey {
        if let previewKey {
            guard backend == .preview else { throw VaultError.invalid }
            return previewKey
        }
        guard backend != .preview else { throw VaultError.invalid }
        // macOS ad hoc apps lack the provisioned access group required by the
        // Data Protection Keychain. Their default user Keychain is local only.
        var item: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "com.vibecodingworks.macubernetes.config-vault",
            kSecAttrAccount: "master-key-v1",
            kSecUseDataProtectionKeychain: backend == .protected,
        ]
        if backend == .protected { item[kSecAttrSynchronizable] = false }
        var query = item
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess:
            guard let data = result as? Data, data.count == 32 else { throw VaultError.invalid }
            return SymmetricKey(data: data)
        case errSecItemNotFound:
            guard create else { throw VaultError("钥匙串中找不到此配置的密钥，请重新导入配置。") }
        case errSecUserCanceled:
            throw VaultError("已取消钥匙串授权。")
        default:
            throw VaultError.key
        }
        let generated = SymmetricKey(size: .bits256)
        item[kSecValueData] = generated.withUnsafeBytes { Data($0) }
        item[kSecAttrLabel] = "Macubernetes 配置密钥"
        if backend == .protected {
            item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        switch SecItemAdd(item as CFDictionary, nil) {
        case errSecSuccess: return generated
        case errSecDuplicateItem: return try key(for: backend, create: false)  // another instance won
        case errSecUserCanceled: throw VaultError("已取消钥匙串授权。")
        default: throw VaultError.key
        }
    }

    private func directory() throws -> Int32 {
        let fs = FileManager.default
        let flags = O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW
        let base: URL
        if previewKey != nil {
            if let temporaryDirectory {
                base = temporaryDirectory
            } else {
                let folder = (SelfCheckPaths.sandbox ?? fs.temporaryDirectory).appendingPathComponent(
                    "Macubernetes-" + UUID().uuidString)
                guard mkdir(folder.path, 0o700) == 0 else { throw VaultError.disk }
                atexit_b { try? FileManager.default.removeItem(at: folder) }
                temporaryDirectory = folder
                base = folder
            }
        } else {
            guard
                let support = try? fs.url(
                    for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            else { throw VaultError.disk }
            base = support.appendingPathComponent("Macubernetes")
            guard mkdir(base.path, 0o700) == 0 || errno == EEXIST else { throw VaultError.disk }
        }

        let parent = open(base.path, flags)
        guard parent >= 0 else { throw VaultError.disk }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
            mkdirat(parent, "Configurations", 0o700) == 0 || errno == EEXIST
        else { throw VaultError.disk }
        let folder = openat(parent, "Configurations", flags)
        guard folder >= 0 else { throw VaultError.disk }
        guard fstat(folder, &info) == 0, info.st_uid == geteuid(), fchmod(folder, 0o700) == 0 else {
            close(folder)
            throw VaultError.disk
        }
        return folder
    }

    private func checkedID(_ id: String) throws -> String {
        guard id.utf8.count == 36, let uuid = UUID(uuidString: id), uuid.uuidString == id.uppercased()
        else {
            throw VaultError("配置编号无效。")
        }
        return uuid.uuidString
    }

    private func context(_ id: String, _ backend: Backend) -> Data {
        Data("Macubernetes/config/v1/\(id)".utf8) + Data([backend.rawValue])
    }

    func write(_ text: String) throws -> String {
        guard text.utf8.count <= Self.limit else { throw VaultError("kubeconfig 不能超过 8 MiB。") }
        let id = UUID().uuidString
        let folder = try directory()
        defer { close(folder) }
        let backend: Backend = previewKey == nil ? .current : .preview
        let master = try key(for: backend, create: true)
        guard
            let sealed = try? AES.GCM.seal(
                Data(text.utf8), using: master, authenticating: context(id, backend)
            )
            .combined
        else { throw VaultError("无法加密配置。") }

        let filename = id + ".vault"
        let fd = openat(folder, filename, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw VaultError.disk }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Data([backend.rawValue]) + sealed)
            try handle.synchronize()
            try handle.close()
            return id
        } catch {
            try? handle.close()
            unlinkat(folder, filename, 0)
            throw VaultError.disk
        }
    }

    func read(_ id: String) throws -> String {
        let id = try checkedID(id)
        let folder = try directory()
        defer { close(folder) }
        let fd = openat(folder, id + ".vault", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw VaultError("无法打开独立配置，请检查文件或重新导入。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
            info.st_mode & 0o077 == 0, info.st_nlink == 1,
            (Self.overhead...(Self.limit + Self.overhead)).contains(Int(info.st_size)),
            let bytes = try? handle.read(upToCount: Int(info.st_size)), bytes.count == info.st_size,
            let header = bytes.first, let backend = Backend(rawValue: header)
        else { throw VaultError.invalid }
        let master = try key(for: backend, create: false)
        guard let box = try? AES.GCM.SealedBox(combined: bytes.dropFirst()),
            let raw = try? AES.GCM.open(box, using: master, authenticating: context(id, backend)),
            let text = String(data: raw, encoding: .utf8)
        else { throw VaultError.invalid }
        return text
    }

    func remove(_ id: String) throws {
        let id = try checkedID(id)
        let folder = try directory()
        defer { close(folder) }
        guard unlinkat(folder, id + ".vault", 0) == 0 || errno == ENOENT else {
            throw VaultError("无法删除独立配置，请检查目录权限。")
        }
    }
}

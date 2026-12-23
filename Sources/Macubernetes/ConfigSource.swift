import Foundation

struct DiscoveredFile: Decodable, Identifiable {
    let file: String
    let contexts: Int
    var id: String { file }
    var label: String {
        let path = URL(fileURLWithPath: file)
        return path.deletingLastPathComponent().lastPathComponent == "clusters"
            ? "clusters/" + path.lastPathComponent : path.lastPathComponent
    }
}

enum SelfCheckPaths {
    static let sandbox: URL? = {
        guard qaMode else { return nil }
        let base: URL
        if let root = ProcessInfo.processInfo.environment["KH_QA_ROOT"], root.hasPrefix("/") {
            base = URL(fileURLWithPath: root, isDirectory: true)
        } else {
            base = FileManager.default.temporaryDirectory
        }
        let d = base.appendingPathComponent(
            "macubernetes-test-" + UUID().uuidString)
        guard mkdir(d.path, 0o700) == 0 else { return nil }
        do {
            try FileManager.default.createDirectory(
                at: d.appendingPathComponent(".kube"), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            return d
        } catch { return nil }
    }()
}

extension Profile {
    static let kubeconfigLimit = 8 << 20
    // These fields go into connections.json in plain text. The separate
    // managed YAML is deliberately excluded: it may contain embedded keys.
    static func containsKeyMaterial(_ value: String) -> Bool {
        if value.rangeOfCharacter(from: .newlines) != nil || value.contains("\0") { return true }
        let upper = value.uppercased()
        return upper.contains("PRIVATE KEY-----") || upper.contains("PRIVATE KEY BLOCK-----")
            || upper.contains("PUTTY-USER-KEY-FILE-") || upper.contains("OPENSSH-KEY-V1")
            || value.contains("b3BlbnNzaC1rZXktdjE") || value.contains("LS0tLS1CRUdJTi")
    }
    var metadataIssue: String? {
        // Include inactive SSH fields: switching to direct access keeps the previous options.
        let fields = [
            name, file, context, namespace, sshConfig, sshKnownHosts, host, user, port, key,
            target, tlsName, baseDir ?? "",
        ]
        if fields.contains(where: Self.containsKeyMaterial) {
            return "连接信息中不能包含密钥正文或多行内容。SSH 私钥请通过文件选择。"
        }
        if !key.isEmpty && (!(key.hasPrefix("/") || key.hasPrefix("~/")) || key.utf8.count > 1024) {
            return "SSH 私钥只接受绝对文件路径或 ~/ 开头的路径。请勿粘贴私钥内容。"
        }
        // Keep user@alias and IPv6, but never persist a password in userinfo.
        let login = host.lastIndex(of: "@").map { host[..<$0] } ?? ""
        if user.contains(":") || user.contains("@") || target.contains("@")
            || host.contains("://") || login.contains(":") || login.contains("@")
        {
            return "SSH 不接收密码或登录链接。请分别填写主机名、用户名和私钥文件路径。"
        }
        return nil
    }
    func validateMetadata() throws {
        if let issue = metadataIssue { throw Failure(issue) }
    }
    var managedID: String? {
        guard file.hasPrefix("managed://") else { return nil }
        return String(file.dropFirst("managed://".count))
    }
    // Raw kubeconfig is injected only into ephemeral IPC requests, never into Profile's Codable form.
    private func requestObject(contents: String?) throws -> [String: Any] {
        try Task.checkCancellation()
        try validateMetadata()
        if let text = contents,
            text.utf8.count > Profile.kubeconfigLimit
                || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            throw Failure("请提供非空的 kubeconfig，最大 8 MiB。")
        }
        let data = try JSONEncoder().encode(self)
        guard var obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure("连接数据无效。")
        }
        obj["configText"] = contents
        return obj
    }
    // Serialize the entire request once off the UI actor. Never store decrypted YAML on Profile.
    @concurrent func requestPayload(contents: String?, subscriptionSequence: UInt64? = nil) async throws -> String {
        var obj = try requestObject(contents: contents)
        obj["subscriptionSequence"] = subscriptionSequence
        let data = try JSONSerialization.data(withJSONObject: obj)
        try Task.checkCancellation()
        return String(decoding: data, as: UTF8.self)
    }
    private func managedContents() async throws -> String? {
        try Task.checkCancellation()
        guard let id = managedID else { return nil }
        return try await ConfigVault.shared.read(id)
    }
    func runtimePayload(subscriptionSequence: UInt64? = nil) async throws -> String {
        try await requestPayload(contents: managedContents(), subscriptionSequence: subscriptionSequence)
    }
    @concurrent func scopedPayload(_ fields: [String: any Sendable]) async throws -> String {
        var body: [String: Any] = fields
        body["profile"] = try await requestObject(contents: managedContents())
        let data = try JSONSerialization.data(withJSONObject: body)
        try Task.checkCancellation()
        return String(decoding: data, as: UTF8.self)
    }
    static func importFile(_ url: URL) async throws -> String {
        try await Task.detached {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw Failure("请选择普通文件。")
            }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let max = Profile.kubeconfigLimit
            guard let data = try handle.read(upToCount: max + 1), !data.isEmpty, data.count <= max,
                let text = String(data: data, encoding: .utf8)
            else {
                throw Failure("需要 UTF-8 文本，最大 8 MiB。")
            }
            return text
        }.value
    }
}

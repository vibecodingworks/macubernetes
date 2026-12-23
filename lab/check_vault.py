#!/usr/bin/env python3
"""Opt-in macOS Keychain regression. Synthetic input, temporary directory and a fresh service UUID."""
from pathlib import Path
import subprocess
import tempfile
import uuid


ROOT = Path(__file__).resolve().parents[1]
SERVICE = "com.vibecodingworks.macubernetes.config-vault"
HARNESS = r'''
import Darwin
import Foundation
import Security

enum Profile { static let kubeconfigLimit = 8 << 20 }
enum SelfCheckPaths { static let sandbox: URL? = nil }

@main struct Check {
    static func main() async {
        guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { exit(2) }
        let query = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: "SERVICE_ID",
            kSecAttrAccount: "master-key-v1", kSecUseDataProtectionKeychain: false
        ] as [CFString: Any]
        func exists() -> OSStatus { SecItemCopyMatching(query as CFDictionary, nil) }
        let vault = ConfigVault.shared
        let input = "kind: Config\nusers: [{name: lab, user: {token: synthetic-vault-canary}}]\n"
        let file = URL(fileURLWithPath: "record")
        do {
            switch CommandLine.arguments[1] {
            case "unused":
                guard exists() == errSecItemNotFound else { exit(3) }
            case "write":
                let id = try await vault.write(input)
                try Data(id.utf8).write(to: file)
                let path = "Macubernetes/Configurations/" + id + ".vault"
                let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
                guard bytes.first == 1, bytes.range(of: Data("synthetic-vault-canary".utf8)) == nil,
                    try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600
                else { exit(4) }
            case "read":
                let id = try String(contentsOf: file, encoding: .utf8)
                guard try await vault.read(id) == input else { exit(5) }
            case "delete":
                let rc = SecItemDelete(query as CFDictionary)
                guard rc == errSecSuccess || rc == errSecItemNotFound, exists() == errSecItemNotFound
                else { exit(6) }
            case "missing":
                let id = try String(contentsOf: file, encoding: .utf8)
                do { _ = try await vault.read(id); exit(7) }
                catch {
                    guard error.localizedDescription.contains("找不到"),
                        exists() == errSecItemNotFound else { exit(8) }
                }
            default: exit(9)
            }
        } catch { exit(10) }
    }
}
'''


def main():
    # Keep the built application's service, real configuration files and Keychain preferences untouched.
    service = SERVICE + ".lab." + str(uuid.uuid4())
    code = (ROOT / "Sources/Macubernetes/ConfigVault.swift").read_text()
    start = code.index("            guard\n                let support =")
    end = code.index("            base = support.", start)
    if code.count(SERVICE) != 1 or code.count("kSecAttrService:") != 1:
        raise RuntimeError("Review the test Keychain scope before continuing")
    code = (code[:start] + '            let support = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)\n'
            + code[end:]).replace(SERVICE, service)
    with tempfile.TemporaryDirectory(prefix="kh-vault-") as work:
        path = Path(work)
        (path / "Vault.swift").write_text(code)
        (path / "Check.swift").write_text(HARNESS.replace("SERVICE_ID", service))
        subprocess.run(["xcrun", "swiftc", "-suppress-warnings", "Vault.swift", "Check.swift", "-o", "check"],
                       cwd=work, check=True, timeout=60)

        def run(action):
            subprocess.run([path / "check", action], cwd=work, check=True, timeout=12)

        run("unused")
        try:
            run("write")
            run("read")
        finally:
            run("delete")
        run("missing")
        print("PASS login Keychain, encrypted 0600 file, new process read, removed key refused without regeneration")


if __name__ == "__main__":
    main()

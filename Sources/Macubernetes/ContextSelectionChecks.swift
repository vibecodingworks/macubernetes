import Foundation

func checkContextSelection() throws {
    // Both strings look alike in a Picker, but they can name distinct client-go contexts.
    let composed = "caf\u{e9}"
    let decomposed = "cafe\u{301}"
    func inspect(_ names: [String]) throws -> [ClusterInfo] {
        let list = names.enumerated().map { index, name in
            ClusterInfo(
                name: name, server: "https://fixture-\(index).invalid", user: "", namespace: "", exec: "",
                execDigest: "")
        }
        return try ClusterInfo.inspected(String(decoding: JSONEncoder().encode(list), as: UTF8.self))
    }
    for names in [[""], ["  "], [composed, decomposed]] {
        do {
            _ = try inspect(names)
        } catch is Failure {
            continue
        }
        throw Failure("ambiguous context offered in the picker")
    }
    let contexts = try inspect(["default", decomposed])
    guard ClusterInfo.selected(composed, in: contexts) == nil,
        ClusterInfo.selected("missing", in: contexts) == nil,
        ClusterInfo.selected(decomposed, in: contexts)?.server == "https://fixture-1.invalid"
    else { throw Failure("context selection changed the requested identity") }
    var profile = Profile(context: decomposed)
    var selected = contexts[1]
    guard selected.identityLabel.contains("匿名") else { throw Failure("anonymous identity label") }
    func reject(_ info: ClusterInfo, _ issue: String) throws {
        do {
            try profile.validateSelection(in: [contexts[0], info])
        } catch let error as Failure {
            if error.errorDescription?.contains(issue) == true { return }
        }
        throw Failure("invalid selected context would replace the saved copy")
    }
    selected.issue = "找不到此 Context 引用的用户。"
    guard !selected.identityLabel.contains("匿名") else { throw Failure("invalid identity labeled anonymous") }
    try reject(selected, "用户")
    selected.issue = nil
    selected.hasProxy = true
    try profile.validateSelection(in: [selected])
    profile.ssh = true
    try reject(selected, "proxy-url")
    selected.hasProxy = false
    selected.optionsIssue = "TLS 验证名称应为域名或 IP 地址。"
    try reject(selected, "TLS")
    selected.optionsIssue = nil
    selected.exec = "fixture"
    selected.execDigest = "new"
    profile.trustExec = true
    profile.execDigest = "old"
    try reject(selected, "授权")
    profile.execDigest = "new"
    try profile.validateSelection(in: [selected])
    print("PASS explicit context selection, blank names and Unicode ambiguity")
    print("PASS offline context, proxy, final TLS options and credential consent checks")
}

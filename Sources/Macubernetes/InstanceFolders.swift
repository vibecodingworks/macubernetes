import Combine
import Foundation

struct InstanceFolder: Identifiable, Codable, Equatable {
    var id: String
    var name: String
}

@MainActor
final class InstanceFolders: ObservableObject {
    @Published private(set) var folders: [InstanceFolder] = []
    @Published private var assignments: [String: String] = [:]

    // The absence of an assignment represents the flat root. Each instance
    // can belong to one folder, and folders never own connection records.
    private struct Snapshot: Codable {
        var folders: [InstanceFolder]
        var assignments: [String: String]
    }
    private static let key = "Macubernetes.instanceFolders.v1"
    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = nil) {
        guard !benchMode else {
            self.defaults = nil
            return
        }
        let store = defaults ?? .standard
        self.defaults = store
        guard let data = store.data(forKey: Self.key),
            let saved = try? JSONDecoder().decode(Snapshot.self, from: data)
        else { return }
        var known = Set<String>()
        folders = saved.folders.filter { !$0.id.isEmpty && known.insert($0.id).inserted }
        assignments = saved.assignments.filter { !$0.key.isEmpty && known.contains($0.value) }
    }

    func folderID(for instance: String) -> String? {
        assignments[instance]
    }

    @discardableResult
    func create(_ name: String) throws -> String {
        let folder = InstanceFolder(id: UUID().uuidString, name: try checkedName(name))
        folders.append(folder)
        persist()
        return folder.id
    }

    func rename(_ id: String, to name: String) throws {
        guard let index = folders.firstIndex(where: { $0.id == id }) else {
            throw Failure("文件夹已不存在。")
        }
        let value = try checkedName(name, excluding: id)
        guard folders[index].name != value else { return }
        folders[index].name = value
        persist()
    }

    func remove(_ id: String) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        assignments = assignments.filter { $0.value != id }
        folders.remove(at: index)
        persist()
    }

    func move(_ instance: String, to folder: String?) {
        guard !instance.isEmpty, assignments[instance] != folder else { return }
        if let folder, !folders.contains(where: { $0.id == folder }) { return }
        assignments[instance] = folder
        persist()
    }

    func retain(_ instances: Set<String>) {
        let kept = assignments.filter { instances.contains($0.key) }
        guard kept.count != assignments.count else { return }
        assignments = kept
        persist()
    }

    private func checkedName(_ name: String, excluding id: String? = nil) throws -> String {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw Failure("请输入文件夹名称。") }
        guard value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw Failure("文件夹名称不能包含换行或控制字符。")
        }
        if folders.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(value) == .orderedSame }) {
            throw Failure("已有同名文件夹，请换一个名称。")
        }
        return value
    }

    private func persist() {
        guard let defaults else { return }
        let snapshot = Snapshot(folders: folders, assignments: assignments)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

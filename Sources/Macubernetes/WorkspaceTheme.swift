import AppKit
import SwiftUI

/// A portable file describes just the theme. Installation IDs and selection belong to this Mac.
struct WorkspaceTheme: Identifiable, Equatable, Sendable {
    struct Pair: Codable, Equatable, Sendable {
        var light, dark: String

        func color(dark useDark: Bool) -> NSColor {
            let rgb = Int((useDark ? dark : light).dropFirst(), radix: 16) ?? 0
            return NSColor(
                srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }

    private enum Token: Codable {
        case literal(Pair)
        case alias(String)

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let name = try? value.decode(String.self) {
                self = .alias(name)
            } else {
                self = .literal(try value.decode(Pair.self))
            }
        }

        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .literal(let pair): try value.encode(pair)
            case .alias(let name): try value.encode(name)
            }
        }
    }

    private struct Document: Codable {
        let version: Int
        let name: String
        let colors: [String: [String: Token]]
    }

    let id, name: String
    let data: Data
    private let resolved: [String: Pair]
    static let limit = 64 * 1024
    static let system = WorkspaceTheme(
        id: "system", name: "原生",
        data: Data(#"{"version":1,"name":"原生","colors":{}}"#.utf8), resolved: [:])

    static let groups: [String: Set<String>] = [
        "workbench": ["accent", "sidebar", "background"],
        "status": Set(PodHealth.allCases.map(\.rawValue)),
        "yaml": [
            "background", "foreground", "gutter", "lineNumber", "currentLine", "key", "string", "number",
            "boolean", "null", "comment", "punctuation", "anchor", "tag",
        ],
        "console": ["background", "foreground", "muted", "info", "warn", "error", "debug", "fatal"],
    ]

    func color(_ key: String, dark: Bool) -> NSColor? { resolved[key]?.color(dark: dark) }

    func color(_ key: String) -> NSColor? {
        guard let pair = resolved[key] else { return nil }
        return NSColor(name: nil) { style in
            pair.color(dark: style.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        }
    }

    static func parse(_ data: Data, id: String) throws -> Self {
        guard data.count <= limit else { throw Failure("主题文件不能超过 64 KiB。") }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            Set(root.keys) == ["version", "name", "colors"],
            let doc = try? JSONDecoder().decode(Document.self, from: data)
        else { throw Failure("请检查主题 JSON。顶层需要 version、name 和 colors。") }
        guard doc.version == 1 else { throw Failure("仅支持版本 1 的主题。") }
        if let groups = root["colors"] as? [String: [String: Any]] {
            for group in groups.values {
                for case let pair as [String: Any] in group.values where Set(pair.keys) != ["light", "dark"] {
                    throw Failure("每组颜色仅允许 light 与 dark 两项。")
                }
            }
        }
        let name = doc.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...48).contains(name.count), !name.contains(where: { $0.isNewline || $0 == "/" || $0 == ":" }),
            name.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw Failure("主题名需要 1 至 48 个字符，不能包含换行、冒号或斜杠。") }

        var resolved = [String: Pair]()
        var aliases = [String: String]()
        for (group, tokens) in doc.colors {
            guard group == "palette" || groups[group] != nil else { throw Failure("未知颜色模块「\(group)」。") }
            for (name, token) in tokens {
                let key = group + "." + name
                guard
                    group == "palette"
                        ? name.range(of: "^[a-zA-Z][a-zA-Z0-9_-]{0,39}\\z", options: .regularExpression) != nil
                        : groups[group]?.contains(name) == true
                else { throw Failure("未知颜色项「\(key)」。") }
                switch token {
                case .literal(let pair):
                    guard
                        [pair.light, pair.dark].allSatisfy({
                            $0.utf8.count == 7 && $0.first == "#"
                                && $0.dropFirst().allSatisfy { $0.isASCII && $0.isHexDigit }
                        })
                    else { throw Failure("「\(key)」的 light 和 dark 必须是 #RRGGBB 颜色。") }
                    resolved[key] = pair
                case .alias(let value):
                    guard group != "palette", value.hasPrefix("{palette."), value.hasSuffix("}") else {
                        throw Failure("「\(key)」需要一对颜色或 {palette.名称} 引用。")
                    }
                    aliases[key] = String(value.dropFirst().dropLast())
                }
            }
        }
        for (key, target) in aliases {
            guard let pair = resolved[target] else { throw Failure("「\(key)」引用了不存在的「\(target)」。") }
            resolved[key] = pair
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let canonical = try encoder.encode(Document(version: 1, name: name, colors: doc.colors))
        guard canonical.count <= limit else { throw Failure("格式化后的主题不能超过 64 KiB。") }
        return Self(id: id, name: name, data: canonical, resolved: resolved)
    }

    static func read(_ url: URL, id: String = UUID().uuidString) throws -> Self {
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw Failure("请选择 JSON 文件。")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try parse(file.read(upToCount: limit + 1) ?? Data(), id: id)
    }
}

private struct WorkspaceThemeKey: EnvironmentKey {
    static let defaultValue = WorkspaceTheme.system
}
extension EnvironmentValues {
    var workspaceTheme: WorkspaceTheme {
        get { self[WorkspaceThemeKey.self] }
        set { self[WorkspaceThemeKey.self] = newValue }
    }
}

@MainActor final class ThemeStore: ObservableObject {
    static let shared = ThemeStore()
    private static let filesKey = "theme.files.v1"
    private static let selectedKey = "theme.selected"
    private let defaults: UserDefaults
    let builtins: [WorkspaceTheme]
    @Published private(set) var imported: [WorkspaceTheme]
    @Published private(set) var active: WorkspaceTheme
    var all: [WorkspaceTheme] { builtins + imported }

    init(defaults: UserDefaults = appPreferences) {
        self.defaults = defaults
        let bundled: [WorkspaceTheme] = ["ocean", "iris", "forest"].compactMap { id in
            guard let url = Bundle.main.url(forResource: id, withExtension: "json", subdirectory: "Themes")
            else { return nil }
            return try? WorkspaceTheme.read(url, id: id)
        }
        let builtins: [WorkspaceTheme] = [.system] + bundled
        let files = defaults.dictionary(forKey: Self.filesKey) as? [String: Data] ?? [:]
        let saved = files.compactMap { id, data -> WorkspaceTheme? in
            guard UUID(uuidString: id) != nil else { return nil }
            return try? WorkspaceTheme.parse(data, id: id)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        self.builtins = builtins
        self.imported = saved
        let selected = defaults.string(forKey: Self.selectedKey)
        active = (builtins + saved).first { $0.id == selected } ?? .system
    }

    func choose(_ theme: WorkspaceTheme) {
        guard let selected = all.first(where: { $0.id == theme.id }) else { return }
        active = selected
        defaults.set(selected.id, forKey: Self.selectedKey)
    }

    func save(_ theme: WorkspaceTheme, replacing id: String? = nil) throws {
        if let existing = all.first(where: { $0.id != id && $0.name == theme.name }) {
            guard try WorkspaceTheme.parse(existing.data, id: theme.id).data == theme.data else {
                throw Failure("已有同名主题，请改名后保存。")
            }
            choose(existing)
            return
        }
        if let id, let index = imported.firstIndex(where: { $0.id == id }) {
            imported[index] = try WorkspaceTheme.parse(theme.data, id: id)
            persist()
            choose(imported[index])
        } else {
            guard imported.count < 32 else { throw Failure("最多可保存 32 个自定义主题。") }
            let item = try WorkspaceTheme.parse(theme.data, id: UUID().uuidString)
            imported.append(item)
            persist()
            choose(item)
        }
    }

    func remove(_ theme: WorkspaceTheme) {
        guard imported.contains(where: { $0.id == theme.id }) else { return }
        if active.id == theme.id { choose(.system) }
        if defaults.string(forKey: "editor.theme") == theme.id { defaults.removeObject(forKey: "editor.theme") }
        imported.removeAll { $0.id == theme.id }
        persist()
    }

    private func persist() {
        defaults.set(Dictionary(uniqueKeysWithValues: imported.map { ($0.id, $0.data) }), forKey: Self.filesKey)
    }
}

struct WorkspaceThemeScope<Content: View>: View {
    @ObservedObject private var store = ThemeStore.shared
    @ViewBuilder let content: () -> Content
    var body: some View {
        let theme = store.active
        let accent = theme.color("workbench.accent").map { Color(nsColor: $0) }
        content().environment(\.workspaceTheme, theme).accentColor(accent).tint(accent)
    }
}

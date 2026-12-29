import AppKit
import SwiftUI
import UniformTypeIdentifiers

private struct ThemeDraft: Identifiable {
    let id = UUID()
    let theme: WorkspaceTheme
    let replacing: String?
    let importing: Bool
}

struct ThemeSettings: View {
    @ObservedObject private var themes = ThemeStore.shared
    @LocalState private var draft: ThemeDraft?
    @LocalState private var error: String?
    @LocalState private var removing = false
    @LocalState private var copied = false

    private var custom: Bool { themes.imported.contains { $0.id == themes.active.id } }
    var body: some View {
        Section {
            Picker(
                "工作区主题",
                selection: Binding(
                    get: { themes.active.id },
                    set: { id in
                        if let theme = themes.all.first(where: { $0.id == id }) { themes.choose(theme) }
                    })
            ) {
                ForEach(themes.builtins) { Text($0.name).tag($0.id) }
                if !themes.imported.isEmpty {
                    Divider()
                    ForEach(themes.imported) { Text($0.name).tag($0.id) }
                }
            }.accessibilityIdentifier("theme.choice")
            ThemePreview(theme: themes.active).padding(.vertical, 5)
            HStack {
                Button("自定义…") {
                    draft = ThemeDraft(
                        theme: themes.active, replacing: custom ? themes.active.id : nil, importing: false)
                }
                if custom { Button("移除…", role: .destructive) { removing = true } }
                Spacer()
                Button("恢复原生") { themes.choose(.system) }.disabled(themes.active.id == "system")
            }
        }
        Section {
            HStack {
                Button("导入…", systemImage: "square.and.arrow.down", action: importTheme)
                Button("导出…", systemImage: "square.and.arrow.up", action: exportTheme)
                Spacer()
                Button("粘贴 JSON", systemImage: "doc.on.clipboard", action: pasteTheme)
                Button(copied ? "已复制" : "复制 JSON", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(
                        String(decoding: themes.active.data, as: UTF8.self), forType: .string)
                }
                .task(id: copied) {
                    if copied {
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                }
            }
        } footer: {
            Text("主题文件只保存名称和配色。导入后可预览并修改，确认后生效。YAML 编辑器也可以单独选择主题。")
        }
        .sheet(item: $draft) { ThemeEditor(draft: $0) }
        .alert("主题文件", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("知道了") { error = nil }
        } message: {
            Text(error ?? "")
        }
        .alert("移除「\(themes.active.name)」？", isPresented: $removing) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { themes.remove(themes.active) }
        } message: {
            Text("工作区将恢复原生主题。已导出的文件会保留。")
        }
    }

    private func pasteTheme() {
        guard let text = NSPasteboard.general.string(forType: .string) else {
            error = "剪贴板里没有主题 JSON 文本。"
            return
        }
        do {
            let data = Data(text.utf8.prefix(WorkspaceTheme.limit + 1))
            let theme = try WorkspaceTheme.parse(data, id: UUID().uuidString)
            draft = ThemeDraft(theme: theme, replacing: nil, importing: true)
        } catch { self.error = error.localizedDescription }
    }

    private func importTheme() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "预览"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            draft = try ThemeDraft(theme: WorkspaceTheme.read(url), replacing: nil, importing: true)
        } catch { self.error = error.localizedDescription }
    }

    private func exportTheme() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = themes.active.name + ".macubernetes.json"
        panel.prompt = "导出"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try themes.active.data.write(to: url, options: .atomic) } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct ThemePreview: View {
    let theme: WorkspaceTheme
    var body: some View {
        HStack(spacing: 12) {
            ForEach([false, true], id: \.self) { dark in
                preview(dark).environment(\.colorScheme, dark ? .dark : .light)
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel(theme.name + " · 浅色与深色预览")
    }
    private func preview(_ dark: Bool) -> some View {
        func tint(_ key: String) -> Color { Color(nsColor: theme.previewColor(key, dark: dark)) }
        return VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach([Color.red, .orange, .green], id: \.self) { color in
                    Circle().fill(color).frame(width: 6, height: 6)
                }
                Spacer()
                Image(systemName: dark ? "moon.fill" : "sun.max.fill").foregroundStyle(.secondary)
            }.padding(.horizontal, 9).frame(height: 22).background(tint("workbench.sidebar"))
            HStack(spacing: 0) {
                VStack(spacing: 8) {
                    Image(systemName: "chart.pie").foregroundStyle(.secondary)
                    Image(systemName: "cube.fill").foregroundStyle(tint("workbench.accent"))
                        .frame(width: 28, height: 22)
                        .background(tint("workbench.accent").opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
                    Image(systemName: "terminal").foregroundStyle(.secondary)
                }.frame(width: 40).frame(maxHeight: .infinity).background(tint("workbench.sidebar"))
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("api")
                        Spacer()
                        Label("Running", systemImage: PodHealth.healthy.symbol).foregroundStyle(
                            tint("status.healthy"))
                    }
                    HStack {
                        Text("worker")
                        Spacer()
                        Label("Failed", systemImage: PodHealth.failed.symbol).foregroundStyle(tint("status.failed"))
                    }
                    HStack(spacing: 0) {
                        Text("kind: ").foregroundStyle(tint("yaml.key"))
                        Text("Pod").foregroundStyle(tint("yaml.string"))
                    }
                    .font(.system(size: 11, design: .monospaced)).padding(5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(tint("yaml.background"), in: RoundedRectangle(cornerRadius: 4))
                }.padding(.horizontal, 10)
            }.background(tint("workbench.background"))
        }.font(.system(size: 11, weight: .medium)).frame(maxWidth: .infinity).frame(height: 114)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.13)))
    }
}

private struct ThemeEditor: View {
    let draft: ThemeDraft
    @Environment(\.dismiss) private var dismiss
    @LocalState private var candidate: WorkspaceTheme
    @LocalState private var name: String
    @LocalState private var group = "workbench"
    @LocalState private var token = "accent"
    @LocalState private var error: String?

    init(draft: ThemeDraft) {
        self.draft = draft
        _candidate = State(initialValue: draft.theme)
        _name = State(initialValue: draft.theme.name + (draft.replacing == nil && !draft.importing ? " 副本" : ""))
    }

    private var key: String { group + "." + token }
    private func color(_ dark: Bool) -> Binding<Color> {
        let path = key
        return Binding(
            get: { Color(nsColor: candidate.previewColor(path, dark: dark)) },
            set: { value in
                guard let rgb = NSColor(value).usingColorSpace(.sRGB) else { return }
                do {
                    candidate = try candidate.edit(name: candidate.name, path: path, dark: dark, color: rgb)
                    error = nil
                } catch { self.error = error.localizedDescription }
            })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(draft.importing ? "导入主题" : "自定义主题").font(.title2.bold())
            TextField("主题名称", text: $name).textFieldStyle(.roundedBorder)
            ThemePreview(theme: candidate)
            Picker(
                "模块",
                selection: Binding(
                    get: { group },
                    set: { value in
                        if let first = WorkspaceTheme.groups[value]?.sorted().first {
                            group = value
                            token = first
                        }
                    })
            ) {
                Text("工作区").tag("workbench")
                Text("状态").tag("status")
                Text("YAML").tag("yaml")
                Text("日志").tag("console")
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                Picker("颜色项", selection: $token) {
                    ForEach((WorkspaceTheme.groups[group] ?? []).sorted(), id: \.self) { name in
                        Text(WorkspaceTheme.labels[name] ?? name).tag(name)
                    }
                }.frame(width: 200)
                Spacer()
                ColorPicker("浅色", selection: color(false), supportsOpacity: false)
                ColorPicker("深色", selection: color(true), supportsOpacity: false)
            }
            HStack {
                Text(key)
                Spacer()
                ForEach([false, true], id: \.self) { dark in
                    let rgb = candidate.previewColor(key, dark: dark)
                    Label(candidate.hex(rgb), systemImage: dark ? "moon.fill" : "sun.max.fill")
                }
            }.font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
            if let error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("重置配色") { candidate = draft.theme }.disabled(candidate == draft.theme)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(draft.importing ? "导入并使用" : "保存并使用") {
                    do {
                        let edited = try candidate.edit(name: name)
                        try ThemeStore.shared.save(edited, replacing: draft.replacing)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 540)
    }
}

extension WorkspaceTheme {
    fileprivate func hex(_ color: NSColor) -> String {
        let rgb = color.usingColorSpace(.sRGB) ?? .black
        let bytes = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map {
            min(255, max(0, Int(($0 * 255).rounded())))
        }
        return String(format: "#%02X%02X%02X", bytes[0], bytes[1], bytes[2])
    }

    static let labels = [
        "accent": "强调色", "sidebar": "侧栏", "background": "背景", "foreground": "正文",
        "healthy": "就绪", "starting": "启动中", "unready": "未就绪", "failed": "失败", "complete": "已完成",
        "terminating": "终止中", "unknown": "未知", "gutter": "行号栏背景", "lineNumber": "行号", "currentLine": "当前行",
        "key": "键名", "string": "字符串", "number": "数字", "boolean": "布尔值", "null": "空值", "comment": "注释",
        "anchor": "锚点", "tag": "标签", "punctuation": "标点", "muted": "辅助文字",
        "info": "信息", "warn": "警告", "debug": "调试", "error": "错误", "fatal": "致命错误",
    ]

    func previewColor(_ path: String, dark: Bool) -> NSColor {
        if let custom = color(path, dark: dark) { return custom }
        let name = String(path.split(separator: ".").last ?? "")
        let fallback: NSColor
        if let health = PodHealth(rawValue: name), path.hasPrefix("status.") {
            fallback = health.ink
        } else if path.hasPrefix("console.") {
            let format = LogFormat(dark: dark, timestamps: true, colors: true, size: 12, query: "", level: nil)
            switch name {
            case "background": fallback = format.background
            case "foreground": fallback = format.foreground
            case "muted": fallback = format.muted
            default: fallback = format.tint(LogLevel(rawValue: name) ?? .info)
            }
        } else if path.hasPrefix("yaml."), let kind = YAMLKind(rawValue: name) {
            fallback = YAMLKind.palette[kind] ?? .textColor
        } else {
            switch name {
            case "accent": fallback = .controlAccentColor
            case "sidebar", "gutter", "currentLine": fallback = .windowBackgroundColor
            case "foreground": fallback = .textColor
            case "lineNumber": fallback = .secondaryLabelColor
            default: fallback = .textBackgroundColor
            }
        }
        var resolved = fallback
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            resolved = fallback.usingColorSpace(.sRGB) ?? fallback
        }
        return resolved
    }

    func edit(name: String, path: String? = nil, dark: Bool = false, color: NSColor? = nil) throws -> Self {
        guard var doc = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            var colors = doc["colors"] as? [String: [String: Any]]
        else { throw Failure("无法读取主题。") }
        if let path, let color {
            let parts = path.components(separatedBy: ".")
            guard parts.count == 2 else { throw Failure("颜色项不存在。") }
            colors[parts[0], default: [:]][parts[1]] = [
                "dark": hex(dark ? color : previewColor(path, dark: true)),
                "light": hex(!dark ? color : previewColor(path, dark: false)),
            ]
        }
        doc["name"] = name
        doc["colors"] = colors
        return try Self.parse(JSONSerialization.data(withJSONObject: doc), id: id)
    }
}

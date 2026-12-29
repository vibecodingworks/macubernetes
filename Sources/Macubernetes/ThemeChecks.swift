import AppKit

extension ThemeStore {
    func checkFiles() throws {
        guard qaMode, builtins.map(\.id) == ["system", "ocean", "iris", "forest"],
            let folder = SelfCheckPaths.sandbox
        else { throw Failure("bundled themes or isolated QA sandbox") }
        let ocean = builtins[1]
        guard ocean.color("yaml.key", dark: false) == ocean.color("workbench.accent", dark: false),
            ocean.color("yaml.key", dark: true) != ocean.color("yaml.key", dark: false)
        else { throw Failure("light and dark palette aliases") }
        let file = folder.appendingPathComponent("fixture.macubernetes.json")
        defer { try? FileManager.default.removeItem(at: file) }
        let edited = try ocean.edit(name: "海风", path: "workbench.accent", color: .red)
        try edited.data.write(to: file, options: .atomic)
        let imported = try WorkspaceTheme.read(file)
        guard imported.data == edited.data,
            imported.color("workbench.accent", dark: false) != ocean.color("workbench.accent", dark: false),
            imported.color("yaml.key", dark: false) == ocean.color("yaml.key", dark: false),
            imported.color("workbench.accent", dark: true) == ocean.color("workbench.accent", dark: true)
        else { throw Failure("custom theme export, import or per-token override") }
        try save(imported)
        guard ThemeStore().active == active, active.name == "海风" else { throw Failure("theme persistence") }
        remove(active)
        guard ThemeStore().active == .system, self.imported.isEmpty else { throw Failure("theme removal") }
        for invalid in [
            ##"{"version":2,"name":"X","colors":{}}"##,
            ##"{"version":1,"name":"X","colors":{"yaml":{"key":"{palette.missing}"}}}"##,
            ##"{"version":1,"name":"X","colors":{"yaml":{"key":{"light":"red","dark":"#FFFFFF"}}}}"##,
            ##"{"version":1,"name":"X","colors":{"workbench":{"unknown":"#fff"}}}"##,
            ##"{"version":1,"name":"X","colors":{"yaml":{"key":{"light":"#ＦＦ","dark":"#FFFFFF"}}}}"##,
        ] {
            guard (try? WorkspaceTheme.parse(Data(invalid.utf8), id: "test")) == nil else {
                throw Failure("invalid theme accepted")
            }
        }
        print(
            "PASS bundled themes, aliases, light/dark edits, file roundtrip, persistence, removal and malformed input"
        )
    }
}

import Foundation

/// Tells the programs a person works in (shells, editors, coding agents) from what a project runs,
/// and names scripts run by an interpreter.
public enum ProjectToolPolicy {
    /// Shells also run inside a project's own job (`npm` starts `sh -c`), so one says nothing about
    /// its group. It is never listed itself.
    static let shells: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "nu", "xonsh", "elvish", "pwsh", "login",
    ]

    /// Multiplexers, remote sessions, editors, pagers and terminal apps.
    static let terminalApps: Set<String> = [
        "tmux", "screen", "zellij", "ssh", "mosh", "mosh-client",
        "vi", "vim", "nvim", "emacs", "nano", "hx", "helix", "micro", "kak", "less", "more", "man",
        "lazygit", "lazydocker", "tig", "htop", "btop", "top", "k9s", "yazi", "ranger",
        "ipython", "irb", "pry", "psql", "mysql", "sqlite3", "redis-cli", "mongosh", "lldb", "gdb",
    ]

    static let codingAgents: Set<String> = [
        "claude", "codex", "gemini", "opencode", "aider", "cursor-agent", "copilot", "amp", "goose",
        "crush", "droid", "kiro-cli", "qwen", "auggie",
    ]

    /// Folders agents are installed in: some run as a script, so the process is only `node`, and
    /// Claude Code's own binary is named after its version.
    static let agentFolders = [
        "/@anthropic-ai/claude-code/", "/@openai/codex/", "/@google/gemini-cli/", "/@github/copilot/",
        "/@sourcegraph/amp/", "/@qwen-code/qwen-code/", "/@augmentcode/auggie/", "/opencode-ai/",
        "/claude/versions/",
    ]

    static let interpreters = ["node", "nodejs", "bun", "deno", "python", "ruby", "php", "perl"]

    /// File names that say nothing about what the script is.
    static let genericScripts: Set<String> = [
        "index", "main", "server", "app", "cli", "start", "dev", "run", "manage", "__main__",
    ]

    public static func isShell(name: String, executablePath: String?, arguments: [String]) -> Bool {
        ownNames(name: name, executablePath: executablePath, arguments: arguments).contains(where: shells.contains)
    }

    /// An editor, agent or other program the user works in. Stopping it, or the helpers it started in
    /// its own process group, would break the user's session. Any of the process's names counts: one
    /// that renamed itself is still caught by its executable, a script by its path.
    public static func isSessionTool(name: String, executablePath: String?, arguments: [String]) -> Bool {
        let names = ownNames(name: name, executablePath: executablePath, arguments: arguments)
        if names.contains(where: { terminalApps.contains($0) || codingAgents.contains($0) }) { return true }
        if isPrompt(arguments: arguments) { return true }
        var paths = [executablePath].compactMap { $0 }
        if isInterpreter(name: name, executablePath: executablePath), let script = scriptPath(arguments: arguments) {
            if codingAgents.contains(baseName(script)) { return true }
            paths.append(script)
        }
        return paths.contains { path in agentFolders.contains(where: path.contains) }
    }

    /// An interpreter given nothing to run is a prompt someone types in.
    private static func isPrompt(arguments: [String]) -> Bool {
        let given = arguments.filter { !$0.isEmpty }
        guard given.count == 1, given[0].hasPrefix("/") || !given[0].contains(" ") else { return false }
        return isInterpreter(name: given[0], executablePath: nil)
    }

    private static func ownNames(name: String, executablePath: String?, arguments: [String]) -> [String] {
        var names = [baseName(name)]
        if let executablePath { names.append(baseName(executablePath)) }
        // A title such as `claude --resume` is one string.
        if let first = arguments.first { names.append(baseName(firstWord(first))) }
        return names
    }

    /// What an interpreter runs: `worker` for `node dist/worker.js`, `uvicorn` for
    /// `python -m uvicorn`. nil for other programs and for names that say nothing.
    public static func scriptName(name: String, executablePath: String?, arguments: [String]) -> String? {
        guard isInterpreter(name: name, executablePath: executablePath) else { return nil }
        // npm and others replace their argv with a title: `npm run dev`.
        if let first = arguments.first, !first.hasPrefix("/"), first.contains(" ") {
            return first.trimmingCharacters(in: .whitespaces)
        }
        guard let script = scriptPath(arguments: arguments) else { return nil }
        let base = baseName(script)
        return base.isEmpty || genericScripts.contains(base) ? nil : base
    }

    static func isInterpreter(name: String, executablePath: String?) -> Bool {
        let names = [baseName(name), executablePath.map(baseName) ?? ""]
        return names.contains { candidate in interpreters.contains { candidate == $0 || isVersioned(candidate, of: $0) } }
    }

    /// `python3`, `python3.12`.
    private static func isVersioned(_ name: String, of interpreter: String) -> Bool {
        name.hasPrefix(interpreter) && name.dropFirst(interpreter.count).allSatisfy { $0.isNumber || $0 == "." }
    }

    /// The first argument that is not an option; for `-m module`, the module.
    private static func scriptPath(arguments: [String]) -> String? {
        var rest = arguments.dropFirst()
        while let argument = rest.popFirst() {
            if argument == "-m" { return rest.first }
            // These take a value of their own.
            if ["-r", "--require", "--import", "--loader", "--experimental-loader"].contains(argument) {
                rest = rest.dropFirst()
                continue
            }
            // `bun run worker.ts`.
            if argument == "run" { continue }
            // Inline code, not a script.
            if ["-e", "--eval", "-c", "-p", "--print"].contains(argument) { return nil }
            if !argument.hasPrefix("-"), !argument.isEmpty { return argument }
        }
        return nil
    }

    private static func firstWord(_ text: String) -> String {
        // A path may hold spaces; a title does not start with a slash.
        text.hasPrefix("/") ? text : String(text.prefix { $0 != " " })
    }

    /// Lowercased last path component without a script extension or a login shell's dash.
    private static func baseName(_ path: String) -> String {
        var base = (path as NSString).lastPathComponent.lowercased()
        if base.hasPrefix("-") { base.removeFirst() }
        let ext = (base as NSString).pathExtension
        if ["js", "mjs", "cjs", "ts", "mts", "cts", "tsx", "jsx", "py", "rb", "php", "pl"].contains(ext) {
            base = (base as NSString).deletingPathExtension
        }
        return base
    }
}

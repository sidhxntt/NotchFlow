import Foundation

/// The user's **real** shell environment, for the agent CLIs Notch spawns
/// (`claude`, `codex`, `grok`, `cmd`).
///
/// Notch is a GUI app, so it inherits **launchd's** environment — `PATH` is
/// `/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin` and nothing else. Everything the
/// user's shell config builds is missing, which breaks CLI support twice over:
///
///  1. **Finding the binary.** A CLI installed by a node version manager (nvm /
///     fnm / volta / hermes) lives in that manager's bin dir, which is on no fixed
///     list and not in launchd's PATH.
///  2. **Running it.** Most of these CLIs are `#!/usr/bin/env node` scripts, so the
///     shebang re-runs a PATH lookup at exec time — and under a version manager the
///     only `node` on the machine sits in that same bin dir. Without it the spawn
///     dies with `env: node: No such file or directory`, which reads to the user as
///     "not installed" even though the CLI works fine in their terminal.
///
/// The shell is asked with **`-ilc` — interactive *and* login**, and that is the
/// whole trick. zsh sources `.zprofile` for login shells but `.zshrc` only for
/// *interactive* ones, and `.zshrc` is where `export PATH=…` actually lands for
/// most people. A plain `-lc` probe (what this code used to do) reports a PATH the
/// user has never seen, missing exactly the dir the CLI is installed in.
///
/// This is the child-process twin of `ProxyConfig`, which solves the same
/// "launchd's environment isn't the user's" problem for proxy variables.
enum ShellEnvironment {

    // MARK: - The shell's PATH

    private static let lock = NSLock()
    /// Nil means no successful probe exists yet. A failed shell start is often
    /// transient (for example during a PATH-manager update), so caching it would
    /// make every CLI look missing until relaunch.
    private nonisolated(unsafe) static var cachedPATH: String?
    /// When the last probe failed. A failure is retried, but not on every call:
    /// `pathDirs` is reachable from a SwiftUI render, and a shell setup that
    /// fails slowly (an rc file that blocks until the watchdog) would otherwise
    /// stall every render that asks.
    private nonisolated(unsafe) static var lastFailedProbe: Date?
    private static let failedProbeRetryInterval: TimeInterval = 30

    /// The user's shell `PATH`, split into directories. Probed once per process
    /// (a login+interactive shell costs ~100-300ms), so warm it off-main via
    /// `warmUp()` — the CLI services already do at launch. Until a probe
    /// succeeds, the answer is `fallbackDirs`, so a CLI in a standard location is
    /// still found while the user's own shell setup cannot be read.
    static var pathDirs: [String] {
        lock.lock()
        if let cached = cachedPATH {
            lock.unlock()
            return cached.split(separator: ":").map(String.init)
        }
        if let failed = lastFailedProbe,
           Date().timeIntervalSince(failed) < failedProbeRetryInterval {
            lock.unlock()
            return fallbackDirs
        }
        lock.unlock()
        if let probed = probePATH() {
            lock.lock(); cachedPATH = probed; lastFailedProbe = nil; lock.unlock()
            return probed.split(separator: ":").map(String.init)
        }
        lock.lock(); lastFailedProbe = Date(); lock.unlock()
        return fallbackDirs
    }

    /// launchd's PATH plus the places CLI installers put binaries by default.
    private static var fallbackDirs: [String] {
        let home = NSHomeDirectory()
        let dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin",
               "\(home)/.bun/bin", "\(home)/.volta/bin", "\(home)/.npm-global/bin",
               "\(home)/bin", "/usr/bin", "/bin"]
        var seen = Set<String>()
        return dirs.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Probe the PATH off the main thread.
    static func warmUp() {
        DispatchQueue.global(qos: .utility).async { _ = pathDirs }
    }

    /// An interactive rc file may print banners, so the value is fenced in markers
    /// rather than read as the whole of stdout, and a watchdog bounds a shell that
    /// decides to block (this is reachable from a SwiftUI render).
    ///
    /// Shells are tried in order (see `probeCandidates`): the user's login shell
    /// when it speaks POSIX-style `-ilc` (nushell, xonsh and elvish do not), then
    /// zsh the same way, then zsh as a login shell without its interactive rc
    /// file, which still gets `.zprofile` (Homebrew's `shellenv`) when `.zshrc`
    /// blocks, prompts, or `exec`s tmux.
    private static func probePATH() -> String? {
        let loginShell = ProcessInfo.processInfo.environment["SHELL"]
        for candidate in probeCandidates(loginShell: loginShell) {
            if let path = probePATH(shell: candidate.shell, flags: candidate.flags,
                                    timeout: candidate.timeout) {
                return path
            }
        }
        return nil
    }

    private static func probeCandidates(loginShell: String?)
        -> [(shell: String, flags: String, timeout: TimeInterval)] {
        let posixStyle: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "mksh", "fish"]
        var candidates: [(shell: String, flags: String, timeout: TimeInterval)] = []
        if let loginShell, posixStyle.contains(URL(fileURLWithPath: loginShell).lastPathComponent),
           FileManager.default.isExecutableFile(atPath: loginShell) {
            candidates.append((loginShell, "-ilc", 10))
        }
        if !candidates.contains(where: { $0.shell == "/bin/zsh" }) {
            candidates.append(("/bin/zsh", "-ilc", 10))
        }
        candidates.append(("/bin/zsh", "-lc", 5))
        return candidates
    }

    private static func probePATH(shell: String, flags: String, timeout: TimeInterval) -> String? {
        let begin = "__NOTCH_PATH__", end = "__NOTCH_END__"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = [flags, "printf '\\n\(begin)%s\(end)\\n' \"$PATH\""]
        var env = ProcessInfo.processInfo.environment
        if env["HOME"] == nil { env["HOME"] = NSHomeDirectory() }
        // A dumb terminal keeps prompt frameworks (p10k's instant prompt, starship)
        // from painting into the pipe.
        env["TERM"] = "dumb"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }

        // Read without ever waiting on the pipe's other end. An rc file that
        // starts a daemon (an ssh or gpg agent, a version manager's server)
        // hands it this stdout, and `readDataToEndOfFile` then waits for that
        // daemon to exit, which is never. An interactive shell also ignores
        // SIGTERM, so the deadline ends it with SIGKILL.
        let fd = out.fileHandleForReading.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        func drain() {
            while true {
                let count = read(fd, &buffer, buffer.count)
                guard count > 0 else { return }
                data.append(buffer, count: count)
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning {
            drain()
            if Date() >= deadline {
                p.terminate()
                usleep(200_000)
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                break
            }
            usleep(20_000)
        }
        drain()
        try? out.fileHandleForReading.close()
        guard let text = String(data: data, encoding: .utf8),
              let lo = text.range(of: begin),
              let hi = text.range(of: end, range: lo.upperBound..<text.endIndex)
        else { return nil }
        let path = String(text[lo.upperBound..<hi.lowerBound])
        return path.isEmpty ? nil : path
    }

    // MARK: - Finding a CLI

    /// The first executable named one of `names` on the user's shell PATH, or `nil`.
    ///
    /// Scanning the PATH ourselves rather than running `command -v` per name keeps
    /// this to a single shell spawn for the whole app, and sidesteps an interactive
    /// rc file's banner ending up parsed as a file path.
    static func which(_ names: [String]) -> String? {
        let fm = FileManager.default
        for dir in pathDirs where !dir.isEmpty {
            for name in names {
                let p = "\(dir)/\(name)"
                if fm.isExecutableFile(atPath: p) { return p }
            }
        }
        return nil
    }

    // MARK: - Spawning a CLI

    /// **The only way to spawn an agent CLI.** Hands back a `Process` with its
    /// executable, arguments, working directory and — the part that keeps getting
    /// forgotten — its `environment` already set. Callers attach their own stdio and
    /// call `run()`.
    ///
    /// This exists as a constructor rather than an environment *getter* on purpose.
    /// The environment is what makes a CLI spawn work at all, and a `Process` whose
    /// `environment` is left alone inherits launchd's — a PATH with no `node` in it,
    /// no proxy, and (for a sandboxed context) no `HOME`. That version compiles, runs
    /// fine on a machine with a system-wide node, and dies with
    /// `env: node: No such file or directory` on a machine using a version manager.
    /// It shipped once (the agent-task spawn built its environment by hand and
    /// skipped the PATH work), so the environment is no longer something a caller can
    /// forget: `childEnvironment` is private, and this is the only door.
    ///
    /// Anything a spawn needs *every* time belongs here, not at the call sites.
    static func makeProcess(_ binary: String,
                            _ arguments: [String],
                            cwd: URL? = nil) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = arguments
        if let cwd { p.currentDirectoryURL = cwd }
        p.environment = childEnvironment(for: binary)
        return p
    }

    /// The environment a spawned CLI gets: the inherited one, plus a guaranteed
    /// `HOME` (so it finds its `~/.<cli>` auth file from a GUI context), a `PATH`
    /// that can resolve `node` for a shebang script, the proxy `ProxyConfig`
    /// resolves, and the two flags every one of these spawns wants:
    ///
    ///  - `DISABLE_AUTOUPDATER` — nothing Notch spawns is a session the user is
    ///    watching, so a background self-update is only ever a way for a CLI to
    ///    change versions underneath a run.
    ///  - `NO_COLOR` — every spawn is headless and has its output parsed. These CLIs
    ///    only emit SGR codes on a TTY, but a `FORCE_COLOR` in the user's own
    ///    environment (which is inherited here) would wrap the output in escapes and
    ///    break the parse.
    ///
    /// `binary`'s own directory leads the PATH: under a version manager that dir is
    /// where the matching `node` lives, and it's the one the shebang needs.
    ///
    /// Private — go through `makeProcess`.
    private static func childEnvironment(for binary: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        if env["HOME"] == nil { env["HOME"] = NSHomeDirectory() }

        var dirs = [URL(fileURLWithPath: binary).deletingLastPathComponent().path]
        dirs += pathDirs
        dirs += (env["PATH"] ?? "").split(separator: ":").map(String.init)
        dirs += ["\(NSHomeDirectory())/.local/bin", "/opt/homebrew/bin",
                 "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]

        var seen = Set<String>()
        env["PATH"] = dirs.filter { !$0.isEmpty && seen.insert($0).inserted }
            .joined(separator: ":")

        env["DISABLE_AUTOUPDATER"] = "1"
        env["NO_COLOR"] = "1"

        ProxyConfig.apply(to: &env)
        return env
    }
}

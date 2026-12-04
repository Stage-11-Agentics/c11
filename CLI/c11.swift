import Foundation
import CryptoKit
import Darwin
import SQLite3
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
#if canImport(Security)
import Security
#endif
#if canImport(Sentry)
import Sentry
#endif

struct CLIError: Error, CustomStringConvertible {
    let message: String
    let structuredResponse: [String: Any]?

    init(message: String, structuredResponse: [String: Any]? = nil) {
        self.message = message
        self.structuredResponse = structuredResponse
    }

    var description: String { message }
}

/// Input-only aliases for the `C11_*` environment namespace, from the 11mux
/// rename: the app exports `C11_*` and `CMUX_*` only, and reads `MUX11_*`,
/// `ELEVENMUX_*` and `MUXELEVEN_*` as fallbacks. `11MUX_*` cannot exist: a shell
/// variable name cannot start with a digit. Order is precedence when two
/// aliases disagree.
let c11EnvAliasPrefixes = ["MUX11_", "ELEVENMUX_", "MUXELEVEN_"]

/// The `C11_*` and `CMUX_*` values that alias-prefixed variables in `environment`
/// fill in, and one notice per name whose aliases disagree.
///
/// Fill-only, like `CMUX_*` is for `C11_*`: an alias never replaces a set
/// `C11_*` or `CMUX_*` value. Launchers and every panel set those explicitly,
/// so a stray exported alias must not redirect them (the C11-155 inheritance
/// hazard). Empty alias values are ignored. Pure; the caller applies the result.
func c11EnvAliasOverrides(in environment: [String: String]) -> (values: [String: String], conflicts: [String]) {
    func isSet(_ key: String) -> Bool {
        !(environment[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var chosen: [String: (key: String, value: String)] = [:]
    var conflicts: [String] = []
    for prefix in c11EnvAliasPrefixes {
        for key in environment.keys.sorted() where key.hasPrefix(prefix) && key.count > prefix.count && isSet(key) {
            let value = environment[key] ?? ""
            let suffix = String(key.dropFirst(prefix.count))
            if let earlier = chosen[suffix] {
                if earlier.value != value {
                    conflicts.append("\(earlier.key) and \(key) disagree; using \(earlier.key)")
                }
            } else {
                chosen[suffix] = (key, value)
            }
        }
    }
    var values: [String: String] = [:]
    for (suffix, pick) in chosen where !isSet("C11_" + suffix) && !isSet("CMUX_" + suffix) {
        values["C11_" + suffix] = pick.value
        values["CMUX_" + suffix] = pick.value
    }
    return (values, conflicts)
}

/// Applies `c11EnvAliasOverrides` to this process's environment, then unsets
/// the aliases so child processes inherit only the canonical names. Running it
/// again is a no-op.
func applyC11EnvAliasOverrides() {
    let environment = ProcessInfo.processInfo.environment
    let overrides = c11EnvAliasOverrides(in: environment)
    for (key, value) in overrides.values {
        setenv(key, value, 1)
    }
    for key in environment.keys where c11EnvAliasPrefixes.contains(where: { key.hasPrefix($0) }) {
        unsetenv(key)
    }
    for notice in overrides.conflicts {
        // fputs, not FileHandle: a closed stderr must not raise an ObjC exception.
        fputs("c11: \(notice)\n", stderr)
    }
}

// Mirrors CMUX_* ↔ C11_* env vars so callers can use either prefix, after
// applying any MUX11_* / ELEVENMUX_* / MUXELEVEN_* input aliases.
// Why: binary rename from `cmux` to `c11` keeps both namespaces live during transition.
func mirrorC11CmuxEnv() {
    applyC11EnvAliasOverrides()
    fillC11EnvFromLegacyNames()
    let env = ProcessInfo.processInfo.environment
    for (key, value) in env {
        if key.hasPrefix("CMUX_") {
            let mirror = "C11_" + String(key.dropFirst(5))
            if env[mirror] == nil { setenv(mirror, value, 1) }
        } else if key.hasPrefix("C11_") {
            let mirror = "CMUX_" + String(key.dropFirst(4))
            if env[mirror] == nil { setenv(mirror, value, 1) }
        }
    }
    // A terminal started by an app that predates the panel names exports only the
    // TAB / SURFACE twins: fill the panel names from them, per prefix.
    let mirrored = ProcessInfo.processInfo.environment
    for prefix in ["C11_", "CMUX_"] {
        for suffix in ["_ID", "_NUM"] {
            let panelKey = prefix + "PANEL" + suffix
            let current = mirrored[panelKey]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard current.isEmpty else { continue }
            for twin in ["TAB", "SURFACE"] {
                if let value = mirrored[prefix + twin + suffix],
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    setenv(panelKey, value, 1)
                    break
                }
            }
        }
    }
}

struct CMUXCLI {
    let args: [String]
}

@main
struct CMUXTermMain {
    static func main() {
        // CLI tools should ignore SIGPIPE so closed stdout pipes do not terminate the process.
        _ = signal(SIGPIPE, SIG_IGN)
        #if canImport(ObjectiveC)
        NSSetUncaughtExceptionHandler { exception in
            // Belt-and-braces only: an ObjC exception raised through Swift frames aborts
            // before reaching here (see `c11SafeWrite`), so the real guarantee is that
            // CLI writes go through `c11SafeWrite` and never raise in the first place.
            if exception.name == .fileHandleOperationException {
                exit(0)
            }
            FileHandle.standardError.c11SafeWrite(
                Data("c11: uncaught exception \(exception.name): \(exception.reason ?? "(none)")\n".utf8)
            )
            exit(1)
        }
        #endif
        CLIInvokedName.consumeEnvironment()
        if CLIInvokedName.isCoreUtility {
            // c11-core (C11H-37): c11's own hc core, never the app socket.
            exit(C11CoreCLI.run(Array(CommandLine.arguments.dropFirst())))
        }
        // The socket refusal names the variable the caller set, not its mirrored twin.
        CLISocketEnvironmentOverride.launchEnvironment = ProcessInfo.processInfo.environment
        mirrorC11CmuxEnv()
        #if DEBUG
        CLIStoreTestSeams.install(ProcessInfo.processInfo.environment)
        #endif
        let cli = CMUXCLI(args: CommandLine.arguments)
        do {
            try cli.run()
        } catch {
            FileHandle.standardError.c11SafeWrite(Data("Error: \(error)\n".utf8))
            exit(1)
        }
    }
}

#if DEBUG
/// Test seams for the store walk, read only by a Debug CLI (C11-716).
/// `C11_CLI_TEST_STORE_PAUSE` is `<folder>|<signals>`, or
/// `<folder>|<signals>|<n>`: once a walk has checked that folder for the
/// nth time (the first by default), the CLI makes `<signals>/checked` and
/// waits up to 10 s for `<signals>/go`, so a test can put another folder
/// there in between. `C11_CLI_TEST_FOLDERS_KEEPING_NO_OWNERS` lists folders
/// (`|`-separated, every link resolved) treated as on a volume that keeps no
/// owners, with all beneath them.
enum CLIStoreTestSeams {
    static func install(_ environment: [String: String]) {
        if let list = environment["C11_CLI_TEST_FOLDERS_KEEPING_NO_OWNERS"], !list.isEmpty {
            PrivateFileWriter.foldersKeepingNoOwnersForTesting = list.split(separator: "|").map(String.init)
        }
        guard let pause = environment["C11_CLI_TEST_STORE_PAUSE"] else { return }
        let fields = pause.split(separator: "|").map(String.init)
        guard fields.count >= 2 else { return }
        let folder = PrivateFileWriter.lexical(URL(fileURLWithPath: fields[0])).path
        let signals = fields[1]
        var remaining = fields.count > 2 ? Int(fields[2]) ?? 1 : 1
        // The same folder by either spelling (`/var` or `/private/var`).
        func resolved(_ path: String) -> String? {
            guard let real = realpath(path, nil) else { return nil }
            defer { free(real) }
            return String(cString: real)
        }
        PrivateFileWriter.folderCheckedForTesting = { checked in
            let named = PrivateFileWriter.lexical(checked).path
            guard named == folder || (resolved(named).map { $0 == resolved(folder) } ?? false) else { return }
            remaining -= 1
            guard remaining == 0 else { return }
            FileManager.default.createFile(atPath: signals + "/checked", contents: nil)
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline, !FileManager.default.fileExists(atPath: signals + "/go") {
                usleep(2_000)
            }
        }
    }
}
#endif

import Foundation

/// Starts the helper for the code that needs more control over the child than `Process` gives.
enum ChildProcessSpawn {
    struct Failure: Error {
        /// An `errno` value.
        let code: Int32
    }

    /// How the child is set apart from this app.
    enum Separation {
        /// A process group of its own, so it can be stopped together with its children.
        case processGroup
        /// A session of its own, which is also a new process group, away from the app's terminal.
        case session

        fileprivate var flag: Int32 {
            switch self {
            case .processGroup: return POSIX_SPAWN_SETPGROUP
            case .session: return POSIX_SPAWN_SETSID
            }
        }
    }

    /// Runs `path` with the given standard streams and returns its process id. The caller keeps its
    /// descriptors and has to collect the exit.
    static func start(
        path: String, arguments: [String],
        input: Int32, output: Int32, errors: Int32,
        separation: Separation
    ) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        // The child keeps only the three descriptors set up here: none of ours, such as the other ends of
        // its pipes, leaks into it. The descriptors made by dup2 are not closed on exec.
        posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, errors, STDERR_FILENO)
        // The signal state of a fresh process: the app may ignore SIGPIPE or block signals, and the helper
        // must not inherit that.
        var noSignals = sigset_t()
        var allSignals = sigset_t()
        sigemptyset(&noSignals)
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setflags(
            &attributes,
            Int16(separation.flag | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT)
        )
        // Used by `processGroup` only: 0 makes the child the leader of a new group.
        posix_spawnattr_setpgroup(&attributes, 0)

        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var child: pid_t = 0
        let code = posix_spawn(&child, path, &actions, &attributes, argv, environ)
        guard code == 0 else { throw Failure(code: code) }
        return child
    }
}

#if canImport(Darwin)
import Darwin
#else
import CLinux
import Glibc
#endif

/// A spawned child: its PID (also its process group ID) and the parent's read ends.
struct SpawnedChild: Sendable {
    var processID: pid_t
    var standardOutput: Int32
    var standardError: Int32
}

/// Direct `posix_spawn` wrapper. Using it instead of Foundation `Process` lets the runner own
/// reaping, which keeps PID-targeted signals race-free (see `ProcessHandle`).
enum Spawner {
    static func spawn(
        path: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String?,
        lowPriority: Bool = false
    ) throws(ProcessLaunchError) -> SpawnedChild {
        func failure(_ kind: ProcessLaunchError.Kind, _ code: Int32) -> ProcessLaunchError {
            ProcessLaunchError(executable: path, kind: kind, code: code)
        }
        guard path.hasPrefix("/") else { throw failure(.notAbsolute, EINVAL) }
        let tokens = [path] + arguments + environment.flatMap { [$0.key, $0.value] } + [workingDirectory ?? ""]
        // An embedded NUL would silently truncate a C string argument.
        guard !tokens.contains(where: { $0.utf8.contains(0) }) else { throw failure(.invalidArgument, EINVAL) }

        var output: [Int32] = [-1, -1]
        var error: [Int32] = [-1, -1]
        guard closeOnExecPipe(&output) else { throw failure(.resourceExhausted, errno) }
        guard closeOnExecPipe(&error) else {
            let code = errno
            close(output[0]); close(output[1])
            throw failure(.resourceExhausted, code)
        }
        let all = output + error
        func closeAll() { for fd in all { close(fd) } }

        #if os(Linux)
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        #else
        var actions: posix_spawn_file_actions_t? = nil
        var attributes: posix_spawnattr_t? = nil
        #endif
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, output[1], 1)
        posix_spawn_file_actions_adddup2(&actions, error[1], 2)
        if let workingDirectory {
            #if os(Linux)
            posix_spawn_file_actions_addchdir_np(&actions, workingDirectory)
            #else
            posix_spawn_file_actions_addchdir(&actions, workingDirectory)
            #endif
        }

        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // SETPGROUP(0): the child leads its own process group, so cancellation can reach
        // descendants and terminal signals aimed at the app do not.
        var flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        // Close every descriptor not set up above.
        #if os(Linux)
        posix_spawn_file_actions_addclosefrom_np(&actions, 3)
        #else
        flags |= POSIX_SPAWN_CLOEXEC_DEFAULT
        #endif
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attributes, &emptyMask)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGPIPE, SIGCHLD, SIGALRM, SIGUSR1, SIGUSR2, SIGTSTP, SIGTTIN, SIGTTOU] {
            sigaddset(&defaults, signal)
        }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        #if !os(Linux)
        // Utility, not background: background QoS keeps the child on efficiency cores only.
        if lowPriority { posix_spawnattr_set_qos_class_np(&attributes, QOS_CLASS_UTILITY) }
        #endif

        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.sorted(by: { $0.key < $1.key }).map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }

        var pid: pid_t = 0
        let status = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        guard status == 0 else {
            closeAll()
            throw failure(ProcessLaunchError.classify(status), status)
        }
        #if os(Linux)
        // shortcut: Linux sets priority per thread, so this relies on running before FFmpeg starts
        // its threads (it loads its libraries first); use a wrapper program if that ever fails.
        if lowPriority { _ = setpriority(Int32(PRIO_PROCESS.rawValue), id_t(pid), 10) }
        #endif
        close(output[1])
        close(error[1])
        return SpawnedChild(processID: pid, standardOutput: output[0], standardError: error[0])
    }

    /// Close-on-exec: only the explicit dup2 targets reach a child, and no concurrently spawned
    /// process can inherit these descriptors.
    private static func closeOnExecPipe(_ descriptors: inout [Int32]) -> Bool {
        #if os(Linux)
        return pipe2(&descriptors, O_CLOEXEC) == 0 // Atomic: GTK and GStreamer start programs too.
        #else
        guard pipe(&descriptors) == 0 else { return false }
        for fd in descriptors { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        return true
        #endif
    }
}

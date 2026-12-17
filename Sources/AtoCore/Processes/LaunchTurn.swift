import Foundation

/// Whether this copy of AtoBar may start while other copies of it run. Two copies would both drive the battery
/// and the fans, so the newer one gives way. An older copy may be on its way out, though, after a relaunch or
/// when a new version is opened while the old one quits, which can take some seconds. Giving way to that one
/// would leave no AtoBar at all, so it is waited for first.
public enum LaunchTurn {
    /// How long an older copy may take to quit before this one gives way to it.
    public static let waitLimit: TimeInterval = 15
    /// Followed by the pid of the copy that is quitting to make room for this one.
    public static let replacesArgument = "--replaces"

    public enum Decision: Equatable, Sendable {
        case start
        /// Look again soon. Nothing may be read or changed meanwhile.
        case wait
        /// Bring that copy to the front and quit.
        case giveWay(to: Int32)
    }

    /// `others` are the running copies with the same bundle identifier, for any user. Only older ones of the same
    /// user count: a newer one gives way to this one in turn.
    public static func decide(
        me: ProcessIdentity, others: [ProcessIdentity], replaces: Int32?, waited: TimeInterval
    ) -> Decision {
        let older = others.filter { $0.pid != me.pid && $0.uid == me.uid && isOlder($0, than: me) }
        guard let oldest = older.min(by: isOlder) else { return .start }
        if let replaces, older.contains(where: { $0.pid == replaces }) { return .wait }
        return waited < waitLimit ? .wait : .giveWay(to: oldest.pid)
    }

    /// By start time, and by pid for copies started at the same moment, so that exactly one of two is older.
    private static func isOlder(_ one: ProcessIdentity, than other: ProcessIdentity) -> Bool {
        (one.startTime, one.pid) < (other.startTime, other.pid)
    }

    public static func replacedCopy(in arguments: [String]) -> Int32? {
        guard let index = arguments.firstIndex(of: replacesArgument), index + 1 < arguments.count,
              let pid = Int32(arguments[index + 1]), pid > 0 else { return nil }
        return pid
    }

    /// For `/bin/sh`: waits a little for `pid` to end, then starts a new copy of the app at `appPath` that waits
    /// for it as long as it takes. Without `-n`, `open` would only bring a copy that still quits to the front.
    public static func relaunchArguments(appPath: String, pid: Int32) -> [String] {
        let wait = "n=0; while kill -0 \"$1\" 2>/dev/null && [ $n -lt 75 ]; do sleep 0.2; n=$((n+1)); done"
        let open = "/usr/bin/open -n \"$0\" --args \(replacesArgument) \"$1\""
        return ["-c", "sleep 1; \(wait); \(open)", appPath, String(pid)]
    }
}

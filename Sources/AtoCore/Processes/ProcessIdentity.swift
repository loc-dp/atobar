import Foundation
#if os(macOS)
import Darwin
#endif

/// A process as identified at one moment. `startTime` (Mach absolute time) distinguishes a
/// process from a later one that reuses the same PID.
public struct ProcessIdentity: Equatable, Sendable {
    public let pid: Int32
    public let startTime: UInt64
    public let uid: UInt32
    public let path: String?

    public init(pid: Int32, startTime: UInt64, uid: UInt32, path: String?) {
        self.pid = pid
        self.startTime = startTime
        self.uid = uid
        self.path = path
    }
}

public enum ProcessIdentityReader {
    /// Start time, owner and executable path of `pid`; nil when the process is gone.
    public static func read(pid: Int32) -> ProcessIdentity? {
        guard pid > 0, let start = startTime(pid: pid) else { return nil }
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        let got = withUnsafeMutablePointer(to: &info) {
            proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, $0, size)
        }
        guard got == size else { return nil }
        return ProcessIdentity(pid: pid, startTime: start, uid: info.pbsi_uid, path: executablePath(pid: pid))
    }

    /// Same source as `ProcessRawSample.startTime`: `ri_proc_start_abstime`.
    public static func startTime(pid: Int32) -> UInt64? {
        guard pid > 0 else { return nil }
        var rusage = rusage_info_v4()
        let kr = withUnsafeMutablePointer(to: &rusage) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rPtr in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rPtr)
            }
        }
        return kr == 0 ? rusage.ri_proc_start_abstime : nil
    }

    private static func executablePath(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}

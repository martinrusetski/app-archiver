import Darwin
import Foundation

public enum ProcessCheck {
    public struct Match: Sendable, CustomStringConvertible {
        public var pid: Int32
        public var path: String
        public var description: String { "\(path) (pid \(pid))" }
    }

    /// Processes whose executable or working directory is inside one of `roots`.
    /// Only processes of the current user are visible without admin rights.
    public static func processes(using roots: [String]) -> [Match] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) * 2)
        let filled = pids.withUnsafeMutableBufferPointer {
            proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<Int32>.size))
        }
        guard filled > 0 else { return [] }
        let myPID = getpid()
        var matches: [Match] = []
        for pid in pids.prefix(Int(filled)) where pid > 0 && pid != myPID {
            for path in [executablePath(pid), workingDirectory(pid)].compactMap({ $0 }) {
                if roots.contains(where: { Paths.isInside(path, $0) }) {
                    matches.append(Match(pid: pid, path: path))
                    break
                }
            }
        }
        return matches
    }

    static func executablePath(_ pid: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = buffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : nil
    }

    static func workingDirectory(_ pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.isEmpty ? nil : path
    }

    /// True if a process with this exact name runs, such as "wineserver".
    public static func isRunning(named name: String) -> Bool {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return false }
        var pids = [Int32](repeating: 0, count: Int(count) * 2)
        let filled = pids.withUnsafeMutableBufferPointer {
            proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<Int32>.size))
        }
        for pid in pids.prefix(Int(max(filled, 0))) where pid > 0 {
            if let path = executablePath(pid), (path as NSString).lastPathComponent == name { return true }
        }
        return false
    }
}

import Darwin
import Foundation

public enum ProcessCheck {
    public struct Match: Sendable, CustomStringConvertible {
        public var pid: Int32
        public var path: String
        public var description: String { "\(path) (pid \(pid))" }
    }

    /// Processes whose executable or working directory is inside one of `roots`, and Wine
    /// processes running a Wine prefix inside them, wherever Wine itself is installed: CrossOver
    /// runs a bottle's programs with its own Wine, and they may start from any folder.
    /// Only processes of the current user are visible without admin rights.
    public static func processes(using roots: [String], wineServers: String = wineServerFolder) -> [Match] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) * 2)
        let filled = pids.withUnsafeMutableBufferPointer {
            proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<Int32>.size))
        }
        guard filled > 0 else { return [] }
        let servers = Set(roots.flatMap(winePrefixes).compactMap { serverFolder(of: $0, in: wineServers) })
        let myPID = getpid()
        var arguments = ArgumentsReader()
        var matches: [Match] = []
        for pid in pids.prefix(Int(filled)) where pid > 0 && pid != myPID {
            let executable = executablePath(pid)
            let cwd = workingDirectory(pid)
            if let path = [executable, cwd].compactMap({ $0 }).first(where: { path in roots.contains { Paths.isInside(path, $0) } }) {
                matches.append(Match(pid: pid, path: path))
            } else if let cwd, servers.contains(Paths.normalize(cwd)) {
                // wineserver works from a folder named after its prefix's device and inode.
                matches.append(Match(pid: pid, path: executable ?? cwd))
            } else if let prefix = arguments.environment("WINEPREFIX", of: pid).map(Paths.normalize),
                      roots.contains(where: { Paths.isInside(prefix, $0) }) {
                matches.append(Match(pid: pid, path: executable ?? prefix))
            }
        }
        return matches
    }

    /// Where Wine keeps a folder per running wineserver.
    public static var wineServerFolder: String { "/private/tmp/.wine-\(getuid())" }

    /// Wine prefixes in a root: a bottle is one, and a Wine app keeps one in its bundle.
    static func winePrefixes(in root: String) -> [String] {
        [root, (root as NSString).appendingPathComponent("Contents/SharedSupport/prefix")].filter { path in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent("dosdevices"),
                                                  isDirectory: &isDirectory) && isDirectory.boolValue
        }
    }

    /// The folder the wineserver for `prefix` works in: `server-<device>-<inode>` in hex.
    static func serverFolder(of prefix: String, in wineServers: String) -> String? {
        var st = stat()
        guard stat(prefix, &st) == 0 else { return nil }
        return Paths.normalize("\(wineServers)/server-\(String(UInt64(UInt32(bitPattern: st.st_dev)), radix: 16))-\(String(st.st_ino, radix: 16))")
    }

    /// Reads processes' environments, reusing one buffer.
    struct ArgumentsReader {
        var buffer: [UInt8] = {
            var size = 0
            var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
            var max: Int32 = 0
            size = MemoryLayout<Int32>.size
            return [UInt8](repeating: 0, count: sysctl(&mib, 2, &max, &size, nil, 0) == 0 ? Int(max) : 1 << 20)
        }()

        /// The value of `name` in the process's environment. Nil when it isn't set or can't be read,
        /// as for other users' processes.
        mutating func environment(_ name: String, of pid: Int32) -> String? {
            var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = buffer.count
            let ok = buffer.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) } == 0
            guard ok, size > MemoryLayout<Int32>.size else { return nil }
            let bytes = buffer.prefix(size)
            let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
            var index = MemoryLayout<Int32>.size
            func skipString() { while index < size && bytes[index] != 0 { index += 1 } }
            func skipZeros() { while index < size && bytes[index] == 0 { index += 1 } }
            skipString()  // the executable's path
            skipZeros()
            for _ in 0..<max(argc, 0) {
                skipString()
                index += 1
            }
            let wanted = Array((name + "=").utf8)
            while index < size && bytes[index] != 0 {
                let start = index
                skipString()
                let entry = bytes[start..<index]
                if entry.starts(with: wanted) {
                    return String(decoding: entry.dropFirst(wanted.count), as: UTF8.self)
                }
                index += 1
            }
            return nil
        }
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

import Foundation
import Darwin

private struct FileID: Hashable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }
}

// Each directory is opened without following links. Child operations use this handle,
// even if the pathname is replaced between reading an event and enumerating its children.
private final class DirectoryHandle {
    let fd: Int32
    let info: stat

    private init?(_ fd: Int32) {
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0 else { close(fd); return nil }
        self.fd = fd
        self.info = info
    }

    convenience init?(root path: String) {
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        self.init(open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC))
    }

    convenience init?(parent: DirectoryHandle, name: String) {
        self.init(openat(parent.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    deinit { close(fd) }

    // /dev/fd/N identifies the opened object on macOS. A fresh URL avoids cached
    // resource values when a descriptor number is later reused for another directory.
    var url: URL { URL(fileURLWithPath: "/dev/fd/\(fd)", isDirectory: true) }
    var isPackage: Bool? { try? url.resourceValues(forKeys: [.isPackageKey]).isPackage }

    var persistentID: String {
        // Device numbers may change after a reboot; use the volume UUID when available.
        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_UUID)
        var buffer = [UInt8](repeating: 0, count: 20) // UInt32 length, followed by uuid_t
        let volume = buffer.withUnsafeMutableBytes { bytes -> String? in
            guard fgetattrlist(fd, &attrs, bytes.baseAddress!, bytes.count, 0) == 0,
                  bytes.loadUnaligned(as: UInt32.self) == bytes.count,
                  bytes.dropFirst(4).contains(where: { $0 != 0 }) else { return nil }
            return UUID(uuid: bytes.loadUnaligned(fromByteOffset: 4, as: uuid_t.self)).uuidString
        }
        return "\(volume ?? "dev-\(info.st_dev)"):\(info.st_ino)"
    }

    var filesystemPath: String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { return nil }
        return String(cString: path)
    }
}

func containsPath(_ base: String, _ path: String) -> Bool {
    path == base || path.hasPrefix(base == "/" ? "/" : base + "/")
}

private struct Exclusions {
    let paths: [String]
    let ids: Set<FileID>

    init(_ paths: [String]) {
        // The state directory is owned by the app. Also exclude its physical spelling
        // and identity (e.g. firmlinks or differently capitalized APFS paths).
        let handles = paths.compactMap { DirectoryHandle(root: URL(fileURLWithPath: $0).resolvingSymlinksInPath().path) }
        self.paths = paths + handles.compactMap { $0.filesystemPath }
        ids = Set(handles.map { FileID($0.info) })
    }

    func contains(_ path: String) -> Bool { paths.contains { containsPath($0, path) } }
    func contains(_ handle: DirectoryHandle) -> Bool {
        guard !paths.isEmpty else { return false }
        guard !ids.contains(FileID(handle.info)), let path = handle.filesystemPath else { return true }
        return contains(path)
    }
}

// Capture the identity when the picker returns, before any pending indexing work.
func approvedSelection(_ url: URL, excluding state: URL) throws -> (path: String, identity: String) {
    guard let dir = DirectoryHandle(root: url.path), dir.isPackage == false,
          let path = dir.filesystemPath else {
        throw SearchFailure.message("请选择普通文件夹，路径中不能包含符号链接。")
    }
    let volume = try dir.url.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsLocalKey])
    guard volume.volumeIsInternal == true, volume.volumeIsLocal == true else {
        throw SearchFailure.message("此开发版仅支持本机内置磁盘目录。外置与网络磁盘暂未验收。")
    }
    guard !Exclusions([state.path]).contains(dir) else {
        throw SearchFailure.message("索引数据目录不能作为搜索范围。")
    }
    return (path, dir.persistentID)
}

func selectedDirectoryID(_ path: String, excluding excluded: [String] = []) -> String? {
    guard let dir = DirectoryHandle(root: path), dir.isPackage == false else { return nil }
    if !excluded.isEmpty {
        let exclusions = Exclusions(excluded)
        guard !exclusions.contains(path), !exclusions.contains(dir) else { return nil }
    }
    return dir.persistentID
}

struct ScanResult {
    var entries: [FileEntry]
    var failures: [String]
    // An event below a leaf must reconcile that leaf, clearing any old descendants.
    var scope: String? = nil
    var rootUnavailable = false
    // Parallel to `failures`: why each path could not be enumerated. Declared last
    // so the existing memberwise initialisers used by tests stay valid.
    var gapKinds: [String: String] = [:]
    mutating func addFailure(_ path: String, _ kind: String) {
        failures.append(path)
        gapKinds[path] = kind
    }
}

private struct DirectoryScan {
    let root: RootScope
    let requested: String
    let excluded: Exclusions
    let devices: Set<dev_t>
    var visited: Set<FileID>
    var result: ScanResult

    mutating func visit(_ name: String, parent: DirectoryHandle, path: String,
                        remaining: ArraySlice<String>, cancel: () -> Bool) {
        if containsPath(path, requested) { result.scope = path }
        guard !excluded.contains(path) else { return }
        var info = stat()
        guard fstatat(parent.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno != ENOENT { result.addFailure(path, "permission") }
            return
        }
        guard devices.contains(info.st_dev) else { result.addFailure(path, "crossDevice"); return }

        let mode = info.st_mode & S_IFMT
        if mode != S_IFDIR {
            appendEntry(name, path: path, info: info, kind: mode == S_IFLNK ? 3 : 0)
            return
        }

        guard let dir = DirectoryHandle(parent: parent, name: name),
              FileID(dir.info) == FileID(info) else { result.addFailure(path, "permission"); return }
        guard !excluded.contains(dir) else { return }
        guard let package = dir.isPackage else { result.addFailure(path, "other"); return }
        if package { appendEntry(name, path: path, info: dir.info, kind: 2); return }
        guard visited.insert(FileID(dir.info)).inserted else { return }

        let first = result.entries.count
        if remaining.isEmpty { appendEntry(name, path: path, info: dir.info, kind: 1) }
        descend(dir, path: path, remaining: remaining, cancel: cancel)
        // Do not publish a subtree moved/replaced or converted to a package during the walk.
        var current = stat()
        if fstatat(parent.fd, name, &current, AT_SYMLINK_NOFOLLOW) != 0 ||
            FileID(current) != FileID(dir.info) || dir.isPackage != false {
            result.entries.removeSubrange(first...)
            if containsPath(path, requested) { result.scope = path }
            result.addFailure(path, "changed")
        }
    }

    mutating func descend(_ dir: DirectoryHandle, path: String, remaining: ArraySlice<String>,
                          cancel: () -> Bool) {
        guard !cancel() else { return }
        let prefix = path == "/" ? "/" : path + "/"
        if let name = remaining.first {
            visit(name, parent: dir, path: prefix + name, remaining: remaining.dropFirst(), cancel: cancel)
            return
        }

        let copy = dup(dir.fd)
        guard copy >= 0 else { result.addFailure(path, "permission"); return }
        guard let stream = fdopendir(copy) else { close(copy); result.addFailure(path, "permission"); return }
        defer { closedir(stream) }
        let first = result.entries.count
        while !cancel() {
            errno = 0
            guard let record = readdir(stream) else {
                if errno != 0 { result.entries.removeSubrange(first...); result.addFailure(path, "other") }
                break
            }
            let length = Int(record.pointee.d_namlen)
            let name = withUnsafeBytes(of: &record.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }
            guard let name, name != ".", name != ".." else { continue }
            visit(name, parent: dir, path: prefix + name, remaining: [], cancel: cancel)
        }
    }

    private mutating func appendEntry(_ name: String, path: String, info: stat, kind: UInt32) {
        let time = Int64(info.st_mtimespec.tv_sec) * 1000 + Int64(info.st_mtimespec.tv_nsec) / 1_000_000
        result.entries.append(FileEntry(root: root.id, path: path, name: name, norm: canonical(name),
                                        kind: kind, modified: time, dev: UInt64(UInt32(bitPattern: info.st_dev)),
                                        ino: UInt64(info.st_ino)))
    }
}

func scanDirectory(_ directory: String, root: RootScope, excluded: [String] = [],
                   cancel: () -> Bool = { false }) -> ScanResult {
    guard containsPath(root.path, directory), !directory.utf8.contains(0) else {
        var rejected = ScanResult(entries: [], failures: [directory])
        rejected.gapKinds[directory] = "outside"
        return rejected
    }
    let tail = directory.dropFirst(root.path.count).split(separator: "/")
    guard !tail.contains(where: { $0 == "." || $0 == ".." }) else {
        var rejected = ScanResult(entries: [], failures: [directory])
        rejected.gapKinds[directory] = "outside"
        return rejected
    }
    var unavailable = ScanResult(entries: [], failures: [root.path], scope: root.path, rootUnavailable: true)
    unavailable.gapKinds[root.path] = "unconfirmed"
    let exclusions = Exclusions(excluded)
    guard let expected = root.identity, let dir = DirectoryHandle(root: root.path),
          dir.persistentID == expected, dir.isPackage == false,
          !exclusions.contains(root.path), !exclusions.contains(dir) else { return unavailable }

    var devices: Set<dev_t> = [dir.info.st_dev]
    if root.path == "/", let data = DirectoryHandle(root: "/System/Volumes/Data") {
        devices.insert(data.info.st_dev)
    }
    var scan = DirectoryScan(root: root, requested: directory, excluded: exclusions, devices: devices,
                             visited: [FileID(dir.info)], result: ScanResult(entries: [], failures: [], scope: directory))
    scan.descend(dir, path: root.path, remaining: tail.map(String.init)[...], cancel: cancel)
    guard selectedDirectoryID(root.path, excluding: excluded) == expected else { return unavailable }
    return scan.result
}

import Foundation

#if os(Windows)
    import WinSDK

    private func getVSFixedFileInfo(_ filename: String) -> String? {
        guard let block = getFileVersionInfo(filename) else { return nil }
        guard let value = verQueryValue(block, "\\") else { return nil }

        guard value.count >= MemoryLayout<VS_FIXEDFILEINFO>.size else { return nil }
        return value.withUnsafeBytes { rawBuffer in
            let fixedInfo = rawBuffer.load(as: VS_FIXEDFILEINFO.self)
            let major = Int((fixedInfo.dwFileVersionMS >> 16) & 0xffff)
            let minor = Int(fixedInfo.dwFileVersionMS & 0xffff)
            let build = Int((fixedInfo.dwFileVersionLS >> 16) & 0xffff)
            let revision = Int(fixedInfo.dwFileVersionLS & 0xffff)

            return "\(major).\(minor).\(build).\(revision)"
        }
    }

    private func verQueryValue(_ block: [UInt8], _ subBlock: String) -> [UInt8]? {
        var buffer: UnsafeMutableRawPointer?
        var len: UINT = 0

        let ok = VerQueryValueW(block, subBlock.wideString, &buffer, &len)

        guard ok, let buffer else { return nil }
        return [UInt8](UnsafeRawBufferPointer(start: buffer, count: Int(len)))
    }

    private func getFileVersionInfo(_ filename: String) -> [UInt8]? {
        let size = getFileVersionInfoSize(filename)
        guard size > 0 else { return nil }

        var data = [UInt8](repeating: 0, count: Int(size))
        let ok = data.withUnsafeMutableBytes { rawBuffer in
            GetFileVersionInfoW(filename.wideString, 0, DWORD(size), rawBuffer.baseAddress)
        }

        guard ok else { return nil }
        return data
    }

    private func getFileVersionInfoSize(_ filename: String) -> Int {
        return Int(GetFileVersionInfoSizeW(filename.wideString, nil))
    }

    extension URL {
        /// Standard application support directory as macOS.
        ///
        /// Falls back to `%LOCALAPPDATA%`, then the temporary directory, when
        /// the FileManager lookup fails. `path(percentEncoded:)` renders
        /// Windows drive paths with corelibs' bogus root slash (`/C:/…`);
        /// use ``filePath`` for display strings.
        public static let applicationSupportDirectory: URL = {
            if let dir = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first {
                return dir
            }
            if let raw = ProcessInfo.processInfo.environment["LOCALAPPDATA"], !raw.isEmpty {
                return URL(filePath: raw, directoryHint: .isDirectory)
            }
            return FileManager.default.temporaryDirectory
        }()

        /// Version info of EXE/DLL files.
        public var version: String? {
            return getVSFixedFileInfo(self.path)
        }
    }
#endif

extension URL {
    /// File attributes of the URL, or nil when it can't be examined, e.g. it doesn't exist.
    ///
    /// - Important: Do not use `URL.resourceValues` for file metadata — it traps on
    ///   files larger than 2 GiB on Windows (Int32 overflow inside corelibs-foundation),
    ///   while `FileManager` handles them fine.
    var fileAttributes: [FileAttributeKey: Any]? {
        try? FileManager.default.attributesOfItem(atPath: path)
    }

    /// The size of the file URL. -1 when failed to obtain.
    public var fileSize: Int {
        (fileAttributes?[.size] as? NSNumber)?.intValue ?? -1
    }

    /// The file path of the URL.
    ///
    /// On Windows, the deprecated URL.path has no suffix "/" for directories, and URL.path() has an unnecessary prefix "/".
    /// Network paths keep their `\\server\share` prefix, whether the server is encoded as the leading "//" of the
    /// path or as the host of a "file://server/share" URL.
    public var filePath: String {
        var p = self.path(percentEncoded: false)

        #if os(Windows)
            if let host = self.host(), !host.isEmpty, self.scheme == nil || self.isFileURL {
                p = "//" + host + p
            } else if p.hasPrefix("//") {
                // The leading "//" is the \\server\share UNC prefix; stripping it would
                // turn the network path into one rooted at the current drive.
            } else if p.hasPrefix("/") {
                p.removeFirst()
            }
        #endif

        return p
    }

    /// Simplified reachability check.
    public var reachable: Bool {
        return (try? checkResourceIsReachable()) ?? false
    }

    /// The Windows-conventional form of this file URL's path: backslash
    /// separators, and no trailing separator except drive roots (`Z:\`).
    ///
    /// `filePath` keeps URL-internal details — forward slashes and a trailing
    /// separator on directory URLs — while shell-facing callers (Explorer
    /// picker results, Win32 APIs, user-visible storage) expect this form.
    public var windowsPath: String {
        var p = filePath
        while p.hasSuffix("/"), p.dropLast().contains("/") {
            p.removeLast()
        }
        return p.replacingOccurrences(of: "/", with: "\\")
    }

    /// Whether the URL references a directory.
    ///
    /// `hasDirectoryPath` only reflects how the URL was constructed (a trailing path separator or an
    /// `isDirectory: true` hint), so it can report an actual directory as a file and vice versa.
    /// This checks the file system instead, and falls back to `hasDirectoryPath` when the resource
    /// can't be examined, e.g. it doesn't exist yet.
    public var isDirectory: Bool {
        if let type = fileAttributes?[.type] as? FileAttributeType {
            return type == .typeDirectory
        }

        return hasDirectoryPath
    }

    /// Get the URL of a child file in a directory
    ///
    /// The URL self should be a directory.
    ///
    /// - Parameter child: The file name of the child file in the directory.
    /// - Returns: Child URL, or nil if can't find it in the directory.
    public func reachableChild(named child: String) -> URL? {
        guard self.isDirectory else { return nil }

        let url = self.appending(component: child)
        return url.reachable ? url : nil
    }

    /// Get the URL of the first child in the directory whose file name contains a regex match.
    ///
    /// The URL self should be a directory. The regex is searched within each child's file name;
    /// anchor with `^`/`$` when the whole name must match. Only direct children are examined.
    ///
    /// ```swift
    /// dir.reachableChild(matching: /(?i)\.jpe?g$/)       // any jpg/jpeg child, any case
    /// dir.reachableChild(matching: /^(?i)report\./)      // name starts with "report", any case
    /// dir.reachableChild(matching: /(?i)draft/) != nil   // existence check, substring search
    /// ```
    ///
    /// - Parameter regex: The regex to match child file names against.
    /// - Returns: The first matching child URL in directory-listing order, or nil when none matches.
    public func reachableChild(matching regex: some RegexComponent) -> URL? {
        guard self.isDirectory else { return nil }

        let children = (try? FileManager.default.contentsOfDirectory(atPath: filePath)) ?? []
        guard let match = children.first(where: { $0.contains(regex) }) else { return nil }
        return self.appending(component: match)
    }

    /// Gets the URL of a child of this directory that doesn't exist yet: `child` itself when free,
    /// otherwise `child` with a sequence number appended. Numbers count up from `numberStart`, joined
    /// to the base name by `separator` and zero-padded to `numberWidth` digits; numbering from 2
    /// leaves the first file unnumbered (`a.txt`, `a 2.txt`, `a 3.txt` …).
    public func availableChild(
        baseNamed child: String,
        separator: String = " ",
        numberStart: Int = 2,
        numberWidth: Int = 0
    ) -> URL? {
        guard self.isDirectory else { return nil }

        let childURL = URL(filePath: child)
        let baseName = childURL.deletingPathExtension().lastPathComponent
        let pathExtension = childURL.pathExtension
        var index = numberStart == 2 ? 1 : max(numberStart, 1)

        while true {
            let number = numberWidth > 1 ? String(format: "%0\(numberWidth)lld", index) : "\(index)"
            let name = index == 1 && numberStart == 2 ? baseName : baseName + separator + number
            let candidate = pathExtension.isEmpty ? name : "\(name).\(pathExtension)"
            let url = self.appending(component: candidate)

            if !url.reachable { return url }
            index += 1
        }
    }

    /// Gets the URL of a child in subfolders of a directory, creating intermediate directories if needed.
    ///
    /// - Parameter child: The path to the child like f1/f2/child.ext.
    /// - Returns: Child URL, or nil if intermediate directories cannot be created.
    public func ensuringChild(named child: String) -> URL? {
        guard self.isDirectory else { return nil }

        let url = self.appending(path: child)
        let dir = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
        if !dir.reachable {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                return nil
            }
        }

        return url
    }

    /// Get the URL of a sibling file in same directory
    ///
    /// - Parameter sibling: The file name of sibling file in the same directory.
    /// - Returns: Sibling URL, or nil if can't find it in the same directory.
    public func reachableSibling(named sibling: String) -> URL? {
        guard self.isDirectory == false else { return nil }

        let url = self.deletingLastPathComponent().appending(component: sibling)
        return url.reachable ? url : nil
    }
}

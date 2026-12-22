//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the Containerization project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import CArchive
import ContainerizationError
import ContainerizationOS
import Foundation
import SystemPackage
import libzstd

/// A protocol for reading data in chunks, compatible with both `InputStream` and zero-allocation archive readers.
public protocol ReadableStream {
    /// Reads up to `maxLength` bytes into the provided buffer.
    /// Returns the number of bytes actually read, 0 for EOF, or -1 for error.
    func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) -> Int
}

extension InputStream: ReadableStream {}

/// Small wrapper type to read data from an archive entry.
public struct ArchiveEntryReader: ReadableStream {
    private weak var reader: ArchiveReader?

    init(reader: ArchiveReader) {
        self.reader = reader
    }

    /// Reads up to `maxLength` bytes into the provided buffer.
    /// Returns the number of bytes actually read, 0 for EOF, or -1 for error.
    public func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) -> Int {
        guard let reader, let archive = reader.underlying else { return -1 }
        let bytesRead = archive_read_data(archive, buffer, maxLength)
        if bytesRead < 0 {
            reader.recordStreamFailure(bytesRead)
            return -1
        }
        return bytesRead
    }
}

/// A class responsible for reading entries from an archive file.
public final class ArchiveReader {
    private static let ioBufferSize = 128 * 1024
    private static let maxPreallocatedEntryBytes = 4 * 1024 * 1024

    /// A pointer to the underlying `archive` C structure.
    var underlying: OpaquePointer?
    /// The file handle associated with the archive file being read.
    let fileHandle: FileHandle?
    private var tempFile: URL?
    private var streamFailure: ArchiveError?

    fileprivate func recordStreamFailure(_ code: some BinaryInteger) {
        guard streamFailure == nil else {
            return
        }
        let description = archive_error_string(underlying).map(String.init(cString:))
        streamFailure = .failedToExtractArchive(description ?? "archive read failed with code \(code)")
    }

    private func readNextHeader(into entry: WriteEntry) -> Bool {
        let result = archive_read_next_header2(underlying, entry.underlying)
        if result == ARCHIVE_OK || result == ARCHIVE_WARN {
            return true
        }
        if result != ARCHIVE_EOF {
            recordStreamFailure(result)
        }
        return false
    }

    /// Initializes an `ArchiveReader` to read from a specified file URL with an explicit `Format` and `Filter`.
    /// Note: This method must be used when it is known that the archive at the specified URL follows the specified
    /// `Format` and `Filter`.
    public convenience init(format: Format, filter: Filter, file: URL) throws {
        if filter == .zstd {
            try self.init(format: format, zstdFile: file)
        } else {
            let fileHandle = try FileHandle(forReadingFrom: file)
            try self.init(format: format, filter: filter, fileHandle: fileHandle)
        }
    }

    private init(format: Format, zstdFile: URL) throws {
        self.underlying = archive_read_new()
        self.fileHandle = nil

        try archive_read_set_format(underlying, format.code)
            .checkOk(elseThrow: .unableToSetFormat(format.code, format))

        let source = try FileHandle(forReadingFrom: zstdFile)
        try ZstdArchiveSource.open(archive: underlying, source: source)
            .checkOk(elseThrow: { .unableToOpenArchive($0) })
    }

    /// Initializes an `ArchiveReader` to read from the provided file descriptor with an explicit `Format` and `Filter`.
    /// Note: This method must be used when it is known that the archive pointed to by the file descriptor follows the specified
    /// `Format` and `Filter`.
    public init(format: Format, filter: Filter, fileHandle: FileHandle) throws {
        self.underlying = archive_read_new()
        self.fileHandle = fileHandle

        try archive_read_set_format(underlying, format.code)
            .checkOk(elseThrow: .unableToSetFormat(format.code, format))
        try archive_read_append_filter(underlying, filter.code)
            .checkOk(elseThrow: .unableToAddFilter(filter.code, filter))

        let fd = fileHandle.fileDescriptor
        try archive_read_open_fd(underlying, fd, Self.ioBufferSize)
            .checkOk(elseThrow: { .unableToOpenArchive($0) })
    }

    /// Initialize the `ArchiveReader` to read from a specified file URL
    /// by trying to auto determine the archives `Format` and `Filter`.
    public init(file: URL) throws {
        let handle = try FileHandle(forReadingFrom: file)
        let isZstd = try Self.isZstdFrame(handle)
        try handle.seek(toOffset: 0)

        self.underlying = archive_read_new()
        self.fileHandle = isZstd ? nil : handle

        try archive_read_support_filter_all(underlying)
            .checkOk(elseThrow: .failedToDetectFilter)
        try archive_read_support_format_all(underlying)
            .checkOk(elseThrow: .failedToDetectFormat)
        if isZstd {
            try ZstdArchiveSource.open(archive: underlying, source: handle)
                .checkOk(elseThrow: { .unableToOpenArchive($0) })
        } else {
            try archive_read_open_fd(underlying, handle.fileDescriptor, Self.ioBufferSize)
                .checkOk(elseThrow: { .unableToOpenArchive($0) })
        }
    }

    private static func isZstdFrame(_ handle: FileHandle) throws -> Bool {
        let magicSize = MemoryLayout<UInt32>.size
        guard let prefix = try handle.read(upToCount: magicSize), prefix.count == magicSize else {
            return false
        }
        let magic = UInt32(littleEndian: prefix.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        return magic == UInt32(ZSTD_MAGICNUMBER)
            || (magic & UInt32(ZSTD_MAGIC_SKIPPABLE_MASK)) == UInt32(ZSTD_MAGIC_SKIPPABLE_START)
    }

    deinit {
        archive_read_free(underlying)
        try? fileHandle?.close()

        if let tempFile {
            try? FileManager.default.removeItem(at: tempFile.deletingLastPathComponent())
        }
    }
}

extension CInt {
    fileprivate func checkOk(elseThrow error: @autoclosure () -> ArchiveError) throws {
        guard self == ARCHIVE_OK else { throw error() }
    }
    fileprivate func checkOk(elseThrow error: (CInt) -> ArchiveError) throws {
        guard self == ARCHIVE_OK else { throw error(self) }
    }

}

extension ArchiveReader: Sequence {
    public func makeIterator() -> Iterator {
        Iterator(reader: self)
    }

    public struct Iterator: IteratorProtocol {
        var reader: ArchiveReader

        public mutating func next() -> (WriteEntry, Data)? {
            let entry = WriteEntry()
            guard reader.readNextHeader(into: entry) else {
                return nil
            }
            let data = reader.readDataForEntry(entry)
            return (entry, data)
        }
    }

    /// Returns an iterator that yields archive entries.
    public func makeStreamingIterator() -> StreamingIterator {
        StreamingIterator(reader: self)
    }

    public func throwIfStreamFailed() throws {
        if let streamFailure {
            throw streamFailure
        }
    }

    public struct StreamingIterator: Sequence, IteratorProtocol {
        var reader: ArchiveReader

        public func makeIterator() -> StreamingIterator {
            self
        }

        public mutating func next() -> (WriteEntry, ArchiveEntryReader)? {
            let entry = WriteEntry()
            guard reader.readNextHeader(into: entry) else {
                return nil
            }
            let streamReader = ArchiveEntryReader(reader: reader)
            return (entry, streamReader)
        }
    }

    internal func readDataForEntry(_ entry: WriteEntry) -> Data {
        let hintedSize = entry.size
        if let hintedSize, hintedSize == 0 {
            return Data()
        }
        let bufferSize: Int
        if let hintedSize, hintedSize > 0 {
            bufferSize = Int(Swift.min(hintedSize, Int64(Self.ioBufferSize)))
        } else {
            bufferSize = Self.ioBufferSize
        }

        var result = Data()
        if let hintedSize, hintedSize > 0 {
            result.reserveCapacity(Int(Swift.min(hintedSize, Int64(Self.maxPreallocatedEntryBytes))))
        }

        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        while true {
            let bytesRead = archive_read_data(self.underlying, buffer, bufferSize)
            guard bytesRead > 0 else {
                if bytesRead < 0 {
                    recordStreamFailure(bytesRead)
                }
                break
            }
            result.append(buffer, count: bytesRead)
        }
        return result
    }
}

extension ArchiveReader {
    public convenience init(name: String, bundle: Data, tempDirectoryBaseName: String? = nil) throws {
        let baseName = tempDirectoryBaseName ?? "Unarchiver"
        guard let tempDir = createTemporaryDirectory(baseName: baseName) else {
            throw ArchiveError.failedToExtractArchive("failed to create temporary directory")
        }
        let url = tempDir.appendingPathComponent(name)
        do {
            try bundle.write(to: url, options: .atomic)
            try self.init(format: .zip, filter: .none, file: url)
        } catch {
            try? FileManager.default.removeItem(at: tempDir)
            throw error
        }
        self.tempFile = url
    }

    /// Extracts the contents of an archive to the provided directory.
    /// Rejects member paths that escape the root directory or traverse
    /// symbolic links, and uses a "last entry wins" replacement policy
    /// for an existing file at a path to be extracted.
    ///
    /// Absolute member names are extracted beneath `directory` with the leading
    /// slash removed, matching the default behavior of `bsdtar`. Member names
    /// containing a `..` component are rejected and reported in the returned list.
    public func extractContents(to directory: URL) throws -> [String] {
        // Create the root directory with standard permissions
        // and create a FileDescriptor for secure path traversal.
        let fm = FileManager.default
        let rootFilePath = FilePath(directory.path)
        try fm.createDirectory(atPath: directory.path, withIntermediateDirectories: true)
        let rootFileDescriptor = try FileDescriptor.open(rootFilePath, .readOnly, options: [.closeOnExec])
        defer { try? rootFileDescriptor.close() }

        let copyBuffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: Self.ioBufferSize)
        defer { copyBuffer.deallocate() }
        var dirCache = ExtractedDirectoryCache(root: rootFileDescriptor)

        // Iterate and extract archive entries, collecting rejected paths.
        var foundEntry = false
        var rejectedPaths = [String]()
        for (entry, dataReader) in self.makeStreamingIterator() {
            guard let entryPath = entry.path else {
                continue
            }
            let originalPath = FilePath(entryPath)
            let memberPath = Self.relativeMemberPath(entryPath)
            foundEntry = true

            // Try to extract the entry, catching path validation errors
            let extracted = try extractEntry(
                entry: entry,
                dataReader: dataReader,
                memberPath: memberPath,
                dirCache: &dirCache,
                copyBuffer: copyBuffer
            )

            if !extracted {
                // Report the name as it appears in the archive.
                rejectedPaths.append(originalPath.string)
            }
        }
        try throwIfStreamFailed()
        guard foundEntry else {
            throw ArchiveError.failedToExtractArchive("no entries found in archive")
        }

        return rejectedPaths
    }

    /// This method extracts a given file from the archive.
    /// This operation modifies the underlying file descriptor's position within the archive,
    /// meaning subsequent reads will start from a new location.
    /// To reset the underlying file descriptor to the beginning of the archive, close and
    /// reopen the archive.
    public func extractFile(path: String) throws -> (WriteEntry, Data) {
        let entry = WriteEntry()
        while readNextHeader(into: entry) {
            guard let entryPath = entry.path else { continue }
            let trimCharSet = CharacterSet(charactersIn: "./")
            let trimmedEntry = entryPath.trimmingCharacters(in: trimCharSet)
            let trimmedRequired = path.trimmingCharacters(in: trimCharSet)
            guard trimmedEntry == trimmedRequired else { continue }
            let data = readDataForEntry(entry)
            try throwIfStreamFailed()
            return (entry, data)
        }
        try throwIfStreamFailed()
        throw ArchiveError.failedToExtractArchive(" \(path) not found in archive")
    }

    /// Turns an archive member name into a path relative to the extraction root.
    ///
    /// Archive formats allow absolute member names. Like the default behavior of
    /// `bsdtar`, this strips the leading slash so the member is extracted beneath
    /// the root instead of being rejected. It does not remove `..` components:
    /// `FileDescriptorOps` rejects those.
    private static func relativeMemberPath(_ name: String) -> FilePath {
        let path = FilePath(name)
        guard path.isAbsolute else {
            return path
        }
        return FilePath(root: nil, path.components)
    }

    /// Extracts a single archive entry.
    /// Returns false if the entry was rejected due to path validation errors.
    /// Throws on system errors.
    private func extractEntry(
        entry: WriteEntry,
        dataReader: ArchiveEntryReader,
        memberPath: FilePath,
        dirCache: inout ExtractedDirectoryCache,
        copyBuffer: UnsafeMutableBufferPointer<UInt8>
    ) throws -> Bool {
        guard let lastComponent = memberPath.lastComponent else {
            return false
        }
        let relativePath = memberPath.removingLastComponent()
        let type = entry.fileType

        do {
            switch type {
            case .regular:
                guard lastComponent != ".." else {
                    return false
                }
                if lastComponent == "." {
                    _ = try ExtractedDirectoryCache.validateAndNormalize(relativePath)
                    throw ArchiveError.failedToExtractArchive("failed to create file: \(memberPath)")
                }
                let parent = try dirCache.directoryDescriptor(for: relativePath, makeIntermediates: true)
                defer {
                    if parent.owned {
                        try? parent.fd.close()
                    }
                }

                // Open file for writing using openat with O_NOFOLLOW to prevent TOC-TOU attacks
                let fileMode = entry.permissions & 0o777  // Mask to permission bits only
                var opened = Self.openRegularFileExclusive(in: parent.fd, name: lastComponent.string, mode: fileMode)
                if opened.fd < 0 && (opened.err == EEXIST || opened.err == EISDIR || opened.err == ELOOP) {
                    // Remove existing entry if present (mimics containerd's "last entry wins" behavior)
                    try? FileDescriptorOps.unlinkRecursive(parent.fd, filename: lastComponent)
                    opened = Self.openRegularFileExclusive(in: parent.fd, name: lastComponent.string, mode: fileMode)
                    // The removed entry can be cached under another spelling on a case-insensitive file system, so
                    // drop every cached directory. This closes `parent.fd`, which isn't used after this point.
                    dirCache.invalidatePrefix([])
                }
                guard opened.fd >= 0 else {
                    throw ArchiveError.failedToExtractArchive("failed to create file: \(memberPath)")
                }
                defer { close(opened.fd) }

                try Self.copyDataReaderToFd(
                    dataReader: dataReader,
                    fileFd: opened.fd,
                    memberPath: memberPath,
                    buffer: copyBuffer
                )
                setFileAttributes(fd: opened.fd, entry: entry)
            case .directory:
                let dir = try dirCache.directoryDescriptor(for: memberPath, makeIntermediates: true)
                defer {
                    if dir.owned {
                        try? dir.fd.close()
                    }
                }
                setFileAttributes(fd: dir.fd.rawValue, entry: entry)
                if (entry.permissions & 0o500) != 0o500 {
                    dirCache.invalidatePrefix([])
                }
            case .symbolicLink:
                guard let targetPath = (entry.symlinkTarget.map { FilePath($0) }) else {
                    return false
                }
                guard lastComponent != ".." else {
                    return false
                }
                if lastComponent == "." {
                    _ = try ExtractedDirectoryCache.validateAndNormalize(relativePath)
                    throw ArchiveError.failedToExtractArchive("failed to create symlink: \(targetPath) <- \(memberPath)")
                }
                let parent = try dirCache.directoryDescriptor(for: relativePath, makeIntermediates: true)
                defer {
                    if parent.owned {
                        try? parent.fd.close()
                    }
                }

                var created = Self.createSymlink(target: targetPath.string, in: parent.fd, name: lastComponent.string)
                if created.result != 0 && created.err == EEXIST {
                    // Remove existing entry if present (mimics containerd's "last entry wins" behavior)
                    try? FileDescriptorOps.unlinkRecursive(parent.fd, filename: lastComponent)
                    created = Self.createSymlink(target: targetPath.string, in: parent.fd, name: lastComponent.string)
                    // The removed entry can be cached under another spelling on a case-insensitive file system, so
                    // drop every cached directory. This closes `parent.fd`, which isn't used after this point.
                    dirCache.invalidatePrefix([])
                }
                guard created.result == 0 else {
                    throw ArchiveError.failedToExtractArchive("failed to create symlink: \(targetPath) <- \(memberPath)")
                }
                return true
            default:
                return false
            }

            return true
        } catch let error as FileDescriptorOps.Error {
            // Just reject path validation errors, don't fail the extraction
            switch error {
            case .systemError, .notFound, .alreadyExists:
                // Fail for system errors, and for entries that appeared or disappeared
                // underneath us, which means something else is modifying the tree.
                throw error
            case .invalidRelativePath, .invalidPathComponent, .cannotFollowSymlink, .conflict:
                return false
            }
        }
    }

    private func setFileAttributes(fd: Int32, entry: WriteEntry) {
        fchmod(fd, entry.permissions & 0o777)
        if let owner = entry.owner, let group = entry.group {
            fchown(fd, owner, group)
        }
    }

    private static func openRegularFileExclusive(in parentFd: FileDescriptor, name: String, mode: mode_t) -> (fd: Int32, err: Int32) {
        while true {
            let fd = openat(parentFd.rawValue, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
            if fd >= 0 {
                return (fd, 0)
            }
            let err = errno
            if err != EINTR {
                return (-1, err)
            }
        }
    }

    private static func createSymlink(target: String, in parentFd: FileDescriptor, name: String) -> (result: Int32, err: Int32) {
        while true {
            let result = symlinkat(target, parentFd.rawValue, name)
            if result == 0 {
                return (0, 0)
            }
            let err = errno
            if err != EINTR {
                return (result, err)
            }
        }
    }

    private static func copyDataReaderToFd(
        dataReader: ArchiveEntryReader,
        fileFd: Int32,
        memberPath: FilePath,
        buffer: UnsafeMutableBufferPointer<UInt8>
    ) throws {
        guard let baseAddress = buffer.baseAddress else {
            return
        }
        while true {
            let bytesRead = dataReader.read(baseAddress, maxLength: buffer.count)

            if bytesRead < 0 {
                throw ArchiveError.failedToExtractArchive("failed to read data for: \(memberPath)")
            }
            if bytesRead == 0 {
                break  // EOF
            }

            try writeAll(from: baseAddress, count: bytesRead, to: fileFd, memberPath: memberPath)
        }
    }

    internal static func writeAll(
        from baseAddress: UnsafePointer<UInt8>,
        count: Int,
        to fileFd: Int32,
        memberPath: FilePath
    ) throws {
        var totalWritten = 0
        while totalWritten < count {
            let bytesWritten = write(fileFd, baseAddress.advanced(by: totalWritten), count - totalWritten)
            if bytesWritten < 0 {
                let err = errno
                if err == EINTR {
                    continue
                }
                throw ArchiveError.failedToExtractArchive(
                    "failed to write data for: \(memberPath) (\(Errno(rawValue: err)))"
                )
            }
            if bytesWritten == 0 {
                throw ArchiveError.failedToExtractArchive("short write (0 bytes) for: \(memberPath)")
            }
            totalWritten += bytesWritten
        }
    }
}

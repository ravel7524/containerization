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

import ContainerizationOS
import Dispatch
import Foundation
import SystemPackage
import Testing

@testable import ContainerizationArchive

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

struct ArchiveReaderIOBufTests {
    private struct FileIdentity: Equatable {
        let dev: Int64
        let ino: UInt64
    }

    private func fileIdentity(of fd: FileDescriptor) throws -> FileIdentity {
        var st = stat()
        try #require(fstat(fd.rawValue, &st) == 0)
        return FileIdentity(dev: Int64(truncatingIfNeeded: st.st_dev), ino: UInt64(st.st_ino))
    }

    private func isOpenToSameFile(_ fd: FileDescriptor, expected: FileIdentity) -> Bool {
        var st = stat()
        guard fstat(fd.rawValue, &st) == 0 else {
            return false
        }
        return FileIdentity(dev: Int64(truncatingIfNeeded: st.st_dev), ino: UInt64(st.st_ino)) == expected
    }

    private func makeTempDir(name: String) throws -> URL {
        guard let dir = createTemporaryDirectory(baseName: "ArchiveReaderIOBufTests.\(name)") else {
            throw ArchiveError.failedToExtractArchive("failed to create temp dir")
        }
        return dir
    }

    private func writeEntry(
        _ writer: ArchiveWriter,
        path: String,
        type: URLFileResourceType,
        permissions: mode_t = 0o644,
        data: Data? = nil,
        symlinkTarget: String? = nil
    ) throws {
        let entry = WriteEntry()
        entry.path = path
        entry.fileType = type
        entry.permissions = permissions
        entry.symlinkTarget = symlinkTarget
        entry.size = Int64(data?.count ?? 0)
        if let data {
            try writer.writeEntry(entry: entry, data: data)
        } else {
            try writer.writeEntry(entry: entry, data: nil)
        }
    }

    // MARK: - ExtractedDirectoryCache unit tests

    @Test func cacheValidationAndNormalization() throws {
        #expect(try ExtractedDirectoryCache.validateAndNormalize(FilePath("")) == [])
        #expect(try ExtractedDirectoryCache.validateAndNormalize(FilePath(".")) == [])
        #expect(try ExtractedDirectoryCache.validateAndNormalize(FilePath("./")) == [])
        #expect(
            try ExtractedDirectoryCache.validateAndNormalize(FilePath("./a/./b/c"))
                == [FilePath.Component("a"), FilePath.Component("b"), FilePath.Component("c")]
        )

        #expect(throws: FileDescriptorOps.Error.invalidRelativePath) {
            _ = try ExtractedDirectoryCache.validateAndNormalize(FilePath("/abs/path"))
        }
        #expect(throws: FileDescriptorOps.Error.invalidRelativePath) {
            _ = try ExtractedDirectoryCache.validateAndNormalize(FilePath("../escape"))
        }
        #expect(throws: FileDescriptorOps.Error.invalidRelativePath) {
            _ = try ExtractedDirectoryCache.validateAndNormalize(FilePath("a/./../b"))
        }
    }

    @Test func cacheClosesLeastRecentlyUsedDirectory() throws {
        let dir = try makeTempDir(name: "lru")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rootFd = try FileDescriptor.open(FilePath(dir.path), .readOnly, options: [.closeOnExec])
        defer { try? rootFd.close() }
        let rootId = try fileIdentity(of: rootFd)

        do {
            var cache = ExtractedDirectoryCache(root: rootFd)
            let first = try cache.directory(at: FilePath("d0"))
            let firstId = try fileIdentity(of: first)
            let second = try cache.directory(at: FilePath("d1"))
            let secondId = try fileIdentity(of: second)
            for i in 2..<ExtractedDirectoryCache.maxEntries {
                _ = try cache.directory(at: FilePath("d\(i)"))
            }
            #expect(isOpenToSameFile(second, expected: secondId))

            // Using d0 again leaves d1 as the least recently used, so it is the one that makes room.
            let firstAgain = try cache.directory(at: FilePath("./d0"))
            #expect(firstAgain == first)
            _ = try cache.directory(at: FilePath("one-more"))
            #expect(isOpenToSameFile(first, expected: firstId))
            #expect(!isOpenToSameFile(second, expected: secondId))
        }

        // The cache doesn't own the root.
        #expect(isOpenToSameFile(rootFd, expected: rootId))
    }

    @Test func cacheOpensPathDeeperThanItsLimit() throws {
        let dir = try makeTempDir(name: "deep")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rootFd = try FileDescriptor.open(FilePath(dir.path), .readOnly, options: [.closeOnExec])
        defer { try? rootFd.close() }

        let path = Array(repeating: "d", count: ExtractedDirectoryCache.maxEntries + 5).joined(separator: "/")
        var cache = ExtractedDirectoryCache(root: rootFd)
        let leaf = try cache.directory(at: FilePath(path))

        let expected = try FileDescriptor.open(FilePath(dir.path + "/" + path), .readOnly, options: [.closeOnExec])
        defer { try? expected.close() }
        #expect(isOpenToSameFile(leaf, expected: try fileIdentity(of: expected)))
    }

    @Test func cacheRemoveAllClosesEverythingButTheRoot() throws {
        let dir = try makeTempDir(name: "remove-all")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rootFd = try FileDescriptor.open(FilePath(dir.path), .readOnly, options: [.closeOnExec])
        defer { try? rootFd.close() }
        let rootId = try fileIdentity(of: rootFd)

        var cache = ExtractedDirectoryCache(root: rootFd)
        let child = try cache.directory(at: FilePath("a/b"))
        let childId = try fileIdentity(of: child)
        let parent = try cache.directory(at: FilePath("a"))
        let parentId = try fileIdentity(of: parent)

        cache.removeAll()
        #expect(!isOpenToSameFile(child, expected: childId))
        #expect(!isOpenToSameFile(parent, expected: parentId))
        #expect(isOpenToSameFile(rootFd, expected: rootId))

        let reopened = try cache.directory(at: FilePath("a/b"))
        #expect(isOpenToSameFile(reopened, expected: childId))
    }

    // MARK: - Extraction correctness & replacement tests

    @Test func extractManySmallAndMultiMiBFilesMatchesByteForByte() throws {
        let dir = try makeTempDir(name: "extract-mixed")
        defer { try? FileManager.default.removeItem(at: dir) }

        let archiveURL = dir.appendingPathComponent("mixed.tar")
        let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: archiveURL)

        let largeCount = 2 * 1024 * 1024 + 137
        let largeData = Data((0..<largeCount).map { UInt8(($0 &* 31 &+ 17) & 0xFF) })
        try writeEntry(writer, path: "blobs/", type: .directory, permissions: 0o755)
        try writeEntry(writer, path: "blobs/large.bin", type: .regular, permissions: 0o644, data: largeData)

        for d in 0..<25 {
            try writeEntry(writer, path: "tree/d\(d)/", type: .directory, permissions: 0o755)
            for f in 0..<20 {
                let payload = Data("dir=\(d),file=\(f)".utf8)
                try writeEntry(writer, path: "tree/d\(d)/f\(f).txt", type: .regular, data: payload)
            }
        }
        try writer.finishEncoding()

        let extractDir = dir.appendingPathComponent("out")
        let reader = try ArchiveReader(format: .paxRestricted, filter: .none, file: archiveURL)
        let rejected = try reader.extractContents(to: extractDir)
        #expect(rejected.isEmpty)

        let gotLarge = try Data(contentsOf: extractDir.appendingPathComponent("blobs/large.bin"))
        #expect(gotLarge == largeData)

        for d in 0..<25 {
            for f in 0..<20 {
                let got = try String(
                    contentsOf: extractDir.appendingPathComponent("tree/d\(d)/f\(f).txt"),
                    encoding: .utf8
                )
                #expect(got == "dir=\(d),file=\(f)")
            }
        }
    }

    @Test func extractReplacementInvalidatesCachedDirectories() throws {
        let dir = try makeTempDir(name: "replacement")
        defer { try? FileManager.default.removeItem(at: dir) }

        let archiveURL = dir.appendingPathComponent("replace.tar")
        let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: archiveURL)
        // 1. Populate and cache a/b/
        try writeEntry(writer, path: "a/b/", type: .directory, permissions: 0o755)
        try writeEntry(writer, path: "a/b/old.txt", type: .regular, data: Data("old".utf8))
        // 2. Replace directory a with a symlink, then replace a back with a directory + child
        try writeEntry(writer, path: "a", type: .symbolicLink, permissions: 0o777, symlinkTarget: "outside")
        try writeEntry(writer, path: "a/b/new.txt", type: .regular, data: Data("new".utf8))
        // 3. Replace nested directory x/y with a regular file
        try writeEntry(writer, path: "x/y/z/", type: .directory, permissions: 0o755)
        try writeEntry(writer, path: "x/y/z/f.txt", type: .regular, data: Data("gone".utf8))
        try writeEntry(writer, path: "x/y", type: .regular, data: Data("replaced".utf8))
        try writer.finishEncoding()

        let extractDir = dir.appendingPathComponent("out")
        let reader = try ArchiveReader(format: .paxRestricted, filter: .none, file: archiveURL)
        let rejected = try reader.extractContents(to: extractDir)
        #expect(rejected.isEmpty)

        #expect(!FileManager.default.fileExists(atPath: extractDir.appendingPathComponent("a/b/old.txt").path))
        #expect(try String(contentsOf: extractDir.appendingPathComponent("a/b/new.txt"), encoding: .utf8) == "new")
        #expect(try String(contentsOf: extractDir.appendingPathComponent("x/y"), encoding: .utf8) == "replaced")
        #expect(!FileManager.default.fileExists(atPath: extractDir.appendingPathComponent("outside").path))
    }

    /// `foo` and `Foo` are the same entry on a case-insensitive file system, so replacing one must evict the other.
    @Test func extractReplacementUnderDifferentCaseInvalidatesCachedDirectories() throws {
        for replacement in [URLFileResourceType.symbolicLink, .regular] {
            let dir = try makeTempDir(name: "replacement-case")
            defer { try? FileManager.default.removeItem(at: dir) }

            let archiveURL = dir.appendingPathComponent("replace.tar")
            let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: archiveURL)
            try writeEntry(writer, path: "Foo/", type: .directory, permissions: 0o755)
            try writeEntry(writer, path: "Foo/one.txt", type: .regular, data: Data("1".utf8))
            if replacement == .symbolicLink {
                try writeEntry(writer, path: "foo", type: .symbolicLink, permissions: 0o777, symlinkTarget: "elsewhere")
            } else {
                try writeEntry(writer, path: "foo", type: .regular, data: Data("file".utf8))
            }
            try writeEntry(writer, path: "Foo/two.txt", type: .regular, data: Data("2".utf8))
            try writer.finishEncoding()

            let extractDir = dir.appendingPathComponent("out")
            let reader = try ArchiveReader(format: .paxRestricted, filter: .none, file: archiveURL)
            let rejected = try reader.extractContents(to: extractDir)
            #expect(rejected.isEmpty)
            #expect(try String(contentsOf: extractDir.appendingPathComponent("Foo/two.txt"), encoding: .utf8) == "2")
        }
    }

    @Test func extractNonReadableDirectoryEvictsCachedDescriptor() throws {
        guard geteuid() != 0 else { return }

        let dir = try makeTempDir(name: "nonreadable")
        defer {
            let locked = dir.appendingPathComponent("out/locked")
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: dir)
        }

        let archiveURL = dir.appendingPathComponent("locked.tar")
        let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: archiveURL)
        try writeEntry(writer, path: "locked/", type: .directory, permissions: 0o300)
        try writeEntry(writer, path: "locked/file.txt", type: .regular, data: Data("blocked".utf8))
        try writer.finishEncoding()

        let extractDir = dir.appendingPathComponent("out")
        let reader = try ArchiveReader(format: .paxRestricted, filter: .none, file: archiveURL)
        #expect(throws: FileDescriptorOps.Error.self) {
            _ = try reader.extractContents(to: extractDir)
        }
    }

    @Test func extractNestedNonReadableParentEvictsDescendantCache() throws {
        guard geteuid() != 0 else { return }

        let dir = try makeTempDir(name: "nested-nonreadable")
        defer {
            let parent = dir.appendingPathComponent("out/a")
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
            try? FileManager.default.removeItem(at: dir)
        }

        let archiveURL = dir.appendingPathComponent("nested-locked.tar")
        let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: archiveURL)
        // Cache a/b/ first, then restrict ancestor a/ to 0o300, then try writing into a/b/.
        try writeEntry(writer, path: "a/b/", type: .directory, permissions: 0o755)
        try writeEntry(writer, path: "a/", type: .directory, permissions: 0o300)
        try writeEntry(writer, path: "a/b/file.txt", type: .regular, data: Data("blocked".utf8))
        try writer.finishEncoding()

        let extractDir = dir.appendingPathComponent("out")
        let reader = try ArchiveReader(format: .paxRestricted, filter: .none, file: archiveURL)
        #expect(throws: FileDescriptorOps.Error.self) {
            _ = try reader.extractContents(to: extractDir)
        }
    }

    @Test func extractDotComponentUnderTraversalIsRejectedWithoutAborting() throws {
        let dir = try makeTempDir(name: "dot-traversal")
        defer { try? FileManager.default.removeItem(at: dir) }

        let archiveURL = dir.appendingPathComponent("dot-traversal.tar")
        let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: archiveURL)
        try writeEntry(writer, path: "../.", type: .regular, data: Data("escape".utf8))
        try writeEntry(writer, path: "ok.txt", type: .regular, data: Data("ok".utf8))
        try writer.finishEncoding()

        let extractDir = dir.appendingPathComponent("out")
        let reader = try ArchiveReader(format: .paxRestricted, filter: .none, file: archiveURL)
        let rejected = try reader.extractContents(to: extractDir)
        #expect(rejected == ["../."])
        #expect(try String(contentsOf: extractDir.appendingPathComponent("ok.txt"), encoding: .utf8) == "ok")
    }

    // MARK: - Streaming & sequence reader tests

    @Test func sequenceReaderHandlesZeroSmallAndMultiMiBEntries() throws {
        let dir = try makeTempDir(name: "seq")
        defer { try? FileManager.default.removeItem(at: dir) }

        let archiveURL = dir.appendingPathComponent("seq.tar.gz")
        let writer = try ArchiveWriter(format: .paxRestricted, filter: .gzip, file: archiveURL)
        let big = Data((0..<(512 * 1024 + 99)).map { UInt8($0 & 0xFF) })
        let small = Data("hello world".utf8)
        try writeEntry(writer, path: "empty.txt", type: .regular, data: Data())
        try writeEntry(writer, path: "small.txt", type: .regular, data: small)
        try writeEntry(writer, path: "big.bin", type: .regular, data: big)
        try writer.finishEncoding()

        let reader = try ArchiveReader(format: .paxRestricted, filter: .gzip, file: archiveURL)
        var seen: [String: Data] = [:]
        for (entry, data) in reader {
            if let path = entry.path {
                seen[path] = data
            }
        }
        try reader.throwIfStreamFailed()
        #expect(seen["empty.txt"] == Data())
        #expect(seen["small.txt"] == small)
        #expect(seen["big.bin"] == big)
    }

    @Test func streamingEntryReaderRecordsStreamFailureOnTruncatedGzip() throws {
        let dir = try makeTempDir(name: "trunc-stream")
        defer { try? FileManager.default.removeItem(at: dir) }

        let full = dir.appendingPathComponent("full.tar.gz")
        let writer = try ArchiveWriter(format: .paxRestricted, filter: .gzip, file: full)
        let payload = Data((0..<(1024 * 1024)).map { UInt8(($0 &* 13) & 0xFF) })
        try writeEntry(writer, path: "payload.bin", type: .regular, data: payload)
        try writer.finishEncoding()

        let raw = try Data(contentsOf: full)
        let truncated = dir.appendingPathComponent("truncated.tar.gz")
        try raw.prefix(raw.count / 2).write(to: truncated)

        let reader = try ArchiveReader(format: .paxRestricted, filter: .gzip, file: truncated)
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64 * 1024)
        defer { buf.deallocate() }

        var sawError = false
        for (_, entryReader) in reader.makeStreamingIterator() {
            while true {
                let n = entryReader.read(buf, maxLength: 64 * 1024)
                if n < 0 {
                    sawError = true
                    break
                }
                if n == 0 {
                    break
                }
            }
        }

        #expect(sawError)
        #expect(throws: ArchiveError.self) {
            try reader.throwIfStreamFailed()
        }
    }

    @Test func writeAllHandlesPartialPipeWrites() throws {
        var fds: [Int32] = [-1, -1]
        try #require(pipe(&fds) == 0)
        var readFd = fds[0]
        var writeFd = fds[1]

        let payload = Data((0..<(256 * 1024)).map { UInt8(($0 &* 7 &+ 3) & 0xFF) })
        let group = DispatchGroup()
        let receivedBox = LockedDataBox()

        let readerFd = readFd
        group.enter()
        DispatchQueue.global().async {
            defer { group.leave() }
            var chunk = [UInt8](repeating: 0, count: 4096)
            var collected = Data()
            while true {
                let n = read(readerFd, &chunk, chunk.count)
                if n > 0 {
                    collected.append(contentsOf: chunk[0..<n])
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            receivedBox.set(collected)
        }

        defer {
            // Close write end first so the reader thread sees EOF, wait for it to stop
            // using readerFd, and only then close readFd.
            if writeFd >= 0 {
                close(writeFd)
                writeFd = -1
            }
            group.wait()
            if readFd >= 0 {
                close(readFd)
                readFd = -1
            }
        }

        try payload.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            guard let base = ptr.baseAddress else { return }
            try ArchiveReader.writeAll(from: base, count: ptr.count, to: writeFd, memberPath: FilePath("pipe.bin"))
        }
        close(writeFd)
        writeFd = -1

        group.wait()
        #expect(receivedBox.get() == payload)
    }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ newData: Data) {
        lock.lock()
        data = newData
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

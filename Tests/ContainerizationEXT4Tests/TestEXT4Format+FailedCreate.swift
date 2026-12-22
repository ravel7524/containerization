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

import ContainerizationArchive
import Foundation
import SystemPackage
import Testing

@testable import ContainerizationEXT4

private final class FailingReadableStream: ReadableStream {
    private var emittedPartial = false

    func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) -> Int {
        if !emittedPartial && maxLength > 0 {
            emittedPartial = true
            let bytes = Array("partial".utf8)
            let count = min(bytes.count, maxLength)
            for i in 0..<count {
                buffer[i] = bytes[i]
            }
            return count
        }
        return -1
    }
}

/// Tests that a `Formatter.create` that throws adds nothing to the image.
@Suite
struct EXT4FormatFailedCreateTests {
    /// Runs `body` on a new formatter, closes it and returns a reader over the finished image.
    private func finishedImage(_ body: (EXT4.Formatter) throws -> Void) throws -> (reader: EXT4.EXT4Reader, url: URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ext4-failed-create-\(UUID().uuidString).img")
        let formatter = try EXT4.Formatter(FilePath(url.path), minDiskSize: 4 * 1024 * 1024)
        try body(formatter)
        try formatter.close()
        return (try EXT4.EXT4Reader(blockDevice: FilePath(url.path)), url)
    }

    @Test
    func streamReadErrorThrowsAndLeavesNoTruncatedFile() throws {
        let (reader, url) = try finishedImage { formatter in
            #expect(throws: EXT4.Formatter.Error.failedToReadStream) {
                try formatter.create(
                    path: FilePath("/truncated"),
                    mode: EXT4.Inode.Mode(.S_IFREG, 0o644),
                    buf: FailingReadableStream()
                )
            }
        }
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: EXT4.PathIOError.self) {
            _ = try reader.stat(FilePath("/truncated"))
        }
    }

    @Test
    func emptyFileBufferFallsBackSafelyWithoutForceUnwrap() throws {
        let payload = Data("hello world".utf8)
        let stream = InputStream(data: payload)
        stream.open()
        defer { stream.close() }

        let (reader, url) = try finishedImage { formatter in
            let emptyBuf = UnsafeMutableBufferPointer<UInt8>(start: nil, count: 0)
            try formatter.create(
                path: FilePath("/fallback.txt"),
                mode: EXT4.Inode.Mode(.S_IFREG, 0o644),
                buf: stream,
                fileBuffer: emptyBuf
            )
        }
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try reader.readFile(at: FilePath("/fallback.txt")) == payload)
    }

    @Test
    func zeroMinDiskSizeThrowsInsteadOfTrapping() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ext4-zero-\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: EXT4.Formatter.Error.cannotResizeFS(0)) {
            _ = try EXT4.Formatter(FilePath(url.path), minDiskSize: 0)
        }
    }

    @Test
    func symlinkBlocksLowAccountsForBlockSizeAndExternalXattrs() throws {
        let bigXattr: [String: Data] = ["user.big": Data(repeating: 0x41, count: 128)]

        // Fast symlink (<60 bytes) with external xattr block at 4096 B block size -> 1 block = 8 sectors.
        // Slow symlink (>=60 bytes) without xattrs -> 1 block = 8 sectors.
        // Slow symlink (>=60 bytes) with external xattr block -> 2 blocks = 16 sectors.
        // Multi-block slow symlink (>4096 bytes) without xattrs -> 2 blocks = 16 sectors (not hardcoded 8).
        let (r4k, u4k) = try finishedImage { formatter in
            try formatter.create(
                path: FilePath("/fast-xattr-link"),
                link: FilePath("target"),
                mode: EXT4.Inode.Mode(.S_IFLNK, 0o777),
                xattrs: bigXattr
            )
            try formatter.create(
                path: FilePath("/slow-link"),
                link: FilePath(String(repeating: "a", count: 80)),
                mode: EXT4.Inode.Mode(.S_IFLNK, 0o777)
            )
            try formatter.create(
                path: FilePath("/slow-xattr-link"),
                link: FilePath(String(repeating: "a", count: 80)),
                mode: EXT4.Inode.Mode(.S_IFLNK, 0o777),
                xattrs: bigXattr
            )
            try formatter.create(
                path: FilePath("/multiblock-link"),
                link: FilePath(String(repeating: "b", count: 4200)),
                mode: EXT4.Inode.Mode(.S_IFLNK, 0o777)
            )
        }
        defer { try? FileManager.default.removeItem(at: u4k) }
        let (_, fastInode) = try r4k.stat(FilePath("/fast-xattr-link"), followSymlinks: false)
        #expect(fastInode.blocksLow == 8)
        let (_, slowInode) = try r4k.stat(FilePath("/slow-link"), followSymlinks: false)
        #expect(slowInode.blocksLow == 8)
        let (_, slowXattrInode) = try r4k.stat(FilePath("/slow-xattr-link"), followSymlinks: false)
        #expect(slowXattrInode.blocksLow == 16)
        let (_, multiInode) = try r4k.stat(FilePath("/multiblock-link"), followSymlinks: false)
        #expect(multiInode.blocksLow == 16)
    }

    @Test
    func unsupportedFileTypeLeavesNoEntry() throws {
        let (reader, url) = try finishedImage { formatter in
            #expect(throws: EXT4.Formatter.Error.unsupportedFiletype) {
                try formatter.create(path: FilePath("/fifo"), mode: EXT4.Inode.Mode(.S_IFIFO, 0o644))
            }
        }
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: EXT4.PathIOError.self) {
            _ = try reader.stat(FilePath("/fifo"))
        }
    }

    @Test
    func unsupportedFileTypeDoesNotChangeTheInodeCount() throws {
        let (clean, cleanURL) = try finishedImage { formatter in
            try formatter.create(path: FilePath("/a"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
        }
        let (withFailure, failureURL) = try finishedImage { formatter in
            try formatter.create(path: FilePath("/a"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            #expect(throws: EXT4.Formatter.Error.unsupportedFiletype) {
                try formatter.create(path: FilePath("/b"), mode: EXT4.Inode.Mode(.S_IFIFO, 0o644))
            }
        }
        defer {
            try? FileManager.default.removeItem(at: cleanURL)
            try? FileManager.default.removeItem(at: failureURL)
        }

        #expect(withFailure.superBlock.inodesCount == clean.superBlock.inodesCount)
        #expect(withFailure.superBlock.freeInodesCount == clean.superBlock.freeInodesCount)
    }
}

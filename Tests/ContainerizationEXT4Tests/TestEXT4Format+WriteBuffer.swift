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

/// Returns its contents in chunks of at most `chunkSize` bytes.
private final class ChunkedStream: ReadableStream {
    private let contents: Data
    private let chunkSize: Int
    private var offset = 0

    init(_ contents: Data, chunkSize: Int) {
        self.contents = contents
        self.chunkSize = chunkSize
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) -> Int {
        let count = min(chunkSize, maxLength, contents.count - offset)
        contents.copyBytes(to: buffer, from: offset..<offset + count)
        offset += count
        return count
    }
}

/// Tests that what `Formatter` writes through its buffer ends up in the right place in the image.
@Suite
struct EXT4FormatWriteBufferTests {
    private static let bufferCapacity = EXT4.Formatter.writeBufferCapacity
    private static let directThreshold = EXT4.Formatter.directWriteThreshold

    private func temporaryImage() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ext4-write-buffer-\(UUID().uuidString).img")
    }

    /// Contents that differ between files and don't repeat at a block boundary, so misplaced data can't go unnoticed.
    private func contents(seed: Int, count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: ($0 &* 31) ^ ($0 >> 8) ^ (seed &* 97)) })
    }

    /// Mixes files on both sides of the buffer's limits with small ones, extended attributes and symbolic links, so that
    /// buffered writes, direct writes and seeks follow each other in many orders.
    @Test(arguments: [1000, 4096, directThreshold - 1, directThreshold, bufferCapacity + 1])
    func filesReadBackUnchanged(chunkSize: Int) throws {
        let url = temporaryImage()
        defer { try? FileManager.default.removeItem(at: url) }

        let sizes = [
            0, 1, 4095, 4096, 4097,
            Self.directThreshold - 1, Self.directThreshold, Self.directThreshold + 1,
            Self.bufferCapacity - 1, Self.bufferCapacity, Self.bufferCapacity + 1,
            2 * Self.bufferCapacity + 4097,
        ]
        let attribute = Data(repeating: 0x42, count: 200)
        let fileBuffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: chunkSize)
        defer { fileBuffer.deallocate() }

        let formatter = try EXT4.Formatter(FilePath(url.path), minDiskSize: 16 * 1024 * 1024)
        for (index, size) in sizes.enumerated() {
            try formatter.create(
                path: FilePath("/dir\(index)/file"),
                mode: EXT4.Inode.Mode(.S_IFREG, 0o644),
                buf: ChunkedStream(contents(seed: index, count: size), chunkSize: chunkSize),
                xattrs: ["user.large": attribute],
                fileBuffer: fileBuffer
            )
            // A target of 60 bytes or more is stored in a block of its own.
            try formatter.create(
                path: FilePath("/dir\(index)/link"),
                link: FilePath(String(repeating: "./", count: 40) + "small"),
                mode: EXT4.Inode.Mode(.S_IFLNK, 0o777)
            )
            try formatter.create(
                path: FilePath("/dir\(index)/small"),
                mode: EXT4.Inode.Mode(.S_IFREG, 0o644),
                buf: ChunkedStream(contents(seed: index + 100, count: 10 + index), chunkSize: chunkSize)
            )
        }
        try formatter.close()

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        let image = try Data(contentsOf: url, options: .alwaysMapped)
        for (index, size) in sizes.enumerated() {
            #expect(try reader.listDirectory(FilePath("/dir\(index)")).sorted() == ["file", "link", "small"])
            #expect(try reader.readFile(at: FilePath("/dir\(index)/file")) == contents(seed: index, count: size), "\(size) bytes")
            #expect(try reader.readFile(at: FilePath("/dir\(index)/link")) == contents(seed: index + 100, count: 10 + index))

            let (_, inode) = try reader.stat(FilePath("/dir\(index)/file"))
            let attributeBlock = Int(inode.xattrBlockLow) * Int(reader.blockSize)
            #expect(attributeBlock > 0)
            #expect(image[attributeBlock..<attributeBlock + Int(reader.blockSize)].range(of: attribute) != nil)
        }
    }

    /// Blocks of a deleted file are freed in every block group the file touches, and nothing else is.
    @Test func deletedFileAcrossBlockGroupsIsFreedInBoth() throws {
        let url = temporaryImage()
        defer { try? FileManager.default.removeItem(at: url) }

        let blockSize = 4096
        let blocksPerGroup = UInt32(8 * blockSize)
        let formatter = try EXT4.Formatter(FilePath(url.path), minDiskSize: 256 * 1024 * 1024)
        // Skip to just before the second block group, instead of writing 128 MiB to get there.
        try formatter.seek(block: blocksPerGroup - 2)
        try formatter.create(
            path: FilePath("/deleted"),
            mode: EXT4.Inode.Mode(.S_IFREG, 0o644),
            buf: ChunkedStream(contents(seed: 1, count: 5 * blockSize), chunkSize: blockSize)
        )
        let deleted = (blocksPerGroup - 2)..<(blocksPerGroup + 3)
        try #require(formatter.currentBlock == deleted.upperBound)
        let keptContents = contents(seed: 2, count: 3 * blockSize)
        try formatter.create(
            path: FilePath("/kept"),
            mode: EXT4.Inode.Mode(.S_IFREG, 0o644),
            buf: ChunkedStream(keptContents, chunkSize: blockSize)
        )
        let kept = deleted.upperBound..<formatter.currentBlock
        try formatter.unlink(path: FilePath("/deleted"))
        try formatter.close()

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(url.path))
        #expect(try reader.readFile(at: FilePath("/kept")) == keptContents)

        let image = try Data(contentsOf: url, options: .alwaysMapped)
        var used: [Bool] = []
        for group in 0..<UInt32(2) {
            let descriptor = try reader.getGroupDescriptor(group)
            let start = Int(descriptor.blockBitmapLow) * blockSize
            let bits = image[start..<start + blockSize].flatMap { byte in (0..<8).map { byte & (1 << $0) != 0 } }
            #expect(bits.count(where: { !$0 }) == Int(descriptor.freeBlocksCountLow), "group \(group)")
            used.append(contentsOf: bits)
        }
        #expect(deleted.allSatisfy { !used[Int($0)] })
        #expect(kept.allSatisfy { used[Int($0)] })
        #expect(used[Int(deleted.lowerBound) - 1])
    }
}

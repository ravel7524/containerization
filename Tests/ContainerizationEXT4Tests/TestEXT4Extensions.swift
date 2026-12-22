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

import Testing

@testable import ContainerizationEXT4

@Suite
struct TestEXT4Extensions {
    @Test func tupleToArrayCopiesInodeBlockAndInlineXattrsIdentically() {
        var inode = EXT4.Inode()
        let expectedBlock = (0..<60).map { UInt8(($0 * 17 + 3) & 0xFF) }
        withUnsafeMutableBytes(of: &inode.block) { dst in
            for i in 0..<expectedBlock.count {
                dst[i] = expectedBlock[i]
            }
        }
        #expect(EXT4.tupleToArray(inode.block) == expectedBlock)

        let expectedXattrs = (0..<96).map { UInt8(($0 * 29 + 11) & 0xFF) }
        withUnsafeMutableBytes(of: &inode.inlineXattrs) { dst in
            for i in 0..<expectedXattrs.count {
                dst[i] = expectedXattrs[i]
            }
        }
        #expect(EXT4.tupleToArray(inode.inlineXattrs) == expectedXattrs)
    }

    @Test func xattrEntryDecodesLittleEndianFieldsAndRejectsWrongLength() throws {
        let raw: [UInt8] = [
            0x07,  // nameLength
            0x04,  // nameIndex
            0x34, 0x12,  // valueOffset = 0x1234
            0x78, 0x56, 0x34, 0x12,  // valueInum = 0x12345678
            0xEF, 0xCD, 0xAB, 0x89,  // valueSize = 0x89ABCDEF
            0x01, 0x23, 0x45, 0x67,  // hash = 0x67452301
        ]
        let entry = try EXT4.XAttrEntry(using: raw)
        #expect(entry.nameLength == 0x07)
        #expect(entry.nameIndex == 0x04)
        #expect(entry.valueOffset == 0x1234)
        #expect(entry.valueInum == 0x1234_5678)
        #expect(entry.valueSize == 0x89AB_CDEF)
        #expect(entry.hash == 0x6745_2301)

        for badLen in [0, 15, 17] {
            #expect(throws: EXT4.Error.self) {
                _ = try EXT4.XAttrEntry(using: [UInt8](repeating: 0, count: badLen))
            }
        }
    }
}

//===----------------------------------------------------------------------===//
// Copyright © 2025-2026 Apple Inc. and the Containerization project authors.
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

extension EXT4.InodeFlag {
    public static func | (lhs: Self, rhs: Self) -> Self {
        Self(rawValue: lhs.rawValue | rhs.rawValue)
    }

    public static func | (lhs: Self, rhs: Self) -> UInt32 {
        lhs.rawValue | rhs.rawValue
    }

    public static func | (lhs: Self, rhs: UInt32) -> UInt32 {
        lhs.rawValue | rhs
    }
}

extension EXT4.CompatFeature {
    public static func | (lhs: Self, rhs: Self) -> Self {
        EXT4.CompatFeature(rawValue: lhs.rawValue | rhs.rawValue)
    }

    public static func | (lhs: Self, rhs: Self) -> UInt32 {
        lhs.rawValue | rhs.rawValue
    }
}

extension EXT4.IncompatFeature {
    public static func | (lhs: Self, rhs: Self) -> Self {
        EXT4.IncompatFeature(rawValue: lhs.rawValue | rhs.rawValue)
    }

    public static func | (lhs: Self, rhs: Self) -> UInt32 {
        lhs.rawValue | rhs.rawValue
    }
}

extension EXT4.RoCompatFeature {
    public static func | (lhs: Self, rhs: Self) -> Self {
        EXT4.RoCompatFeature(rawValue: lhs.rawValue | rhs.rawValue)
    }

    public static func | (lhs: Self, rhs: Self) -> UInt32 {
        lhs.rawValue | rhs.rawValue
    }
}

extension EXT4.FileModeFlag {
    public static func | (lhs: Self, rhs: Self) -> Self {
        Self(rawValue: lhs.rawValue | rhs.rawValue)
    }

    public static func | (lhs: Self, rhs: Self) -> UInt16 {
        lhs.rawValue | rhs.rawValue
    }
}

extension EXT4.XAttrEntry {
    init(using bytes: [UInt8]) throws {
        guard bytes.count == 16 else {
            throw EXT4.Error.invalidXattrEntry
        }
        nameLength = bytes[0]
        nameIndex = bytes[1]
        let decoded: (valueOffset: UInt16, valueInum: UInt32, valueSize: UInt32, hash: UInt32) =
            bytes.withUnsafeBytes { raw in
                (
                    UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: 2, as: UInt16.self)),
                    UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self)),
                    UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)),
                    UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self)),
                )
            }
        valueOffset = decoded.valueOffset
        valueInum = decoded.valueInum
        valueSize = decoded.valueSize
        hash = decoded.hash
    }
}

extension EXT4 {
    /// Copies the contiguous bytes of a homogeneous `UInt8` tuple into an array.
    ///
    /// Callers must pass only homogeneous `UInt8` tuples (such as `Inode.block` or `Inode.inlineXattrs`).
    static func tupleToArray<T: BitwiseCopyable>(_ tuple: T) -> [UInt8] {
        precondition(
            MemoryLayout<T>.alignment == MemoryLayout<UInt8>.alignment,
            "tupleToArray requires a byte-aligned tuple of UInt8"
        )
        return withUnsafeBytes(of: tuple) { Array($0) }
    }
}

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
import SystemPackage

/// The directories an extraction has opened beneath its root, kept open so that the next entry in
/// the same directory doesn't have to open every parent again.
///
/// Directories are opened only through `FileDescriptorOps`, one component at a time, so a symbolic
/// link is never followed. The cache closes the descriptors it opened, but never `root`.
internal struct ExtractedDirectoryCache: ~Copyable {
    /// The most directories kept open. The least recently used one is closed to make room for another.
    static let maxEntries = 64

    private struct Entry {
        let fd: FileDescriptor
        var lastUsed: UInt64
    }

    private let root: FileDescriptor
    private var entries: [[FilePath.Component]: Entry] = [:]
    private var clock: UInt64 = 0

    init(root: FileDescriptor) {
        self.root = root
    }

    deinit {
        for entry in entries.values {
            try? entry.fd.close()
        }
    }

    /// Returns the components of `path` without any `.`, and throws if it is absolute or contains `..`.
    static func validateAndNormalize(_ path: FilePath) throws -> [FilePath.Component] {
        guard !path.isAbsolute, !path.components.contains(where: { $0 == ".." }) else {
            throw FileDescriptorOps.Error.invalidRelativePath
        }
        return path.components.filter { $0 != "." }
    }

    /// Returns a descriptor for the directory at `path` beneath the root. Missing directories are created, and a
    /// file or symbolic link in the place of a directory is replaced by one.
    ///
    /// The caller must not close the descriptor. It is valid until the next call to a mutating method.
    mutating func directory(at path: FilePath) throws -> FileDescriptor {
        let components = try Self.validateAndNormalize(path)

        // Start from the deepest directory on the path that is still open.
        var current = root
        var depth = 0
        for length in stride(from: components.count, to: 0, by: -1) {
            let key = Array(components[..<length])
            if let entry = entries[key] {
                clock += 1
                entries[key]?.lastUsed = clock
                current = entry.fd
                depth = length
                break
            }
        }

        for index in depth..<components.count {
            let next = try Self.openOrCreateDirectory(current, components[index])
            insert(next, for: Array(components[...index]))
            current = next
        }
        return current
    }

    /// Closes every directory in the cache.
    mutating func removeAll() {
        for entry in entries.values {
            try? entry.fd.close()
        }
        entries.removeAll(keepingCapacity: true)
    }

    private mutating func insert(_ fd: FileDescriptor, for key: [FilePath.Component]) {
        if entries.count >= Self.maxEntries, let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            try? oldest.value.fd.close()
            entries.removeValue(forKey: oldest.key)
        }
        clock += 1
        entries[key] = Entry(fd: fd, lastUsed: clock)
    }

    private static func openOrCreateDirectory(_ parent: FileDescriptor, _ name: FilePath.Component) throws -> FileDescriptor {
        do {
            return try FileDescriptorOps.openDirectory(parent, name)
        } catch FileDescriptorOps.Error.notFound {
            // Created below.
        } catch FileDescriptorOps.Error.cannotFollowSymlink, FileDescriptorOps.Error.conflict {
            try FileDescriptorOps.unlink(parent, name)
        }
        try FileDescriptorOps.makeDirectory(parent, name)
        return try FileDescriptorOps.openDirectory(parent, name)
    }
}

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

/// A bounded LRU cache of verified, `O_NOFOLLOW`-opened directory descriptors rooted at
/// an extraction root directory.
///
/// Built strictly on public `FileDescriptorOps` primitives so every cached descriptor is
/// guaranteed to reside beneath `root` without ever following symbolic links. Owned as a
/// `~Copyable` value so all cached child descriptors are closed deterministically on exit
/// without ever closing the borrowed `root` descriptor.
internal struct ExtractedDirectoryCache: ~Copyable {
    internal typealias PathError = FileDescriptorOps.Error

    private struct CacheEntry {
        var fd: FileDescriptor
        var lastUsed: UInt64
    }

    private let root: FileDescriptor
    private let maxEntries: Int
    private var entries: [[FilePath.Component]: CacheEntry] = [:]
    private var componentCounts: [FilePath.Component: Int] = [:]
    private var clock: UInt64 = 0
    private var lastRawPath: FilePath?
    private var lastHitKey: [FilePath.Component]?

    internal init(root: FileDescriptor, maxEntries: Int = 64) {
        precondition(maxEntries >= 0, "maxEntries must be non-negative")
        self.root = root
        self.maxEntries = maxEntries
    }

    deinit {
        for entry in entries.values {
            try? entry.fd.close()
        }
    }

    /// Number of currently cached child directory descriptors (excludes `root`).
    internal var count: Int {
        entries.count
    }

    /// Returns whether `key` currently has a cached directory descriptor.
    internal func contains(_ key: [FilePath.Component]) -> Bool {
        entries[key] != nil
    }

    /// Validates that `path` is a plain relative path without `..` components, then
    /// canonicalizes it by omitting `.` components.
    internal static func validateAndNormalize(_ path: FilePath) throws -> [FilePath.Component] {
        guard !path.isAbsolute else {
            throw FileDescriptorOps.Error.invalidRelativePath
        }
        var normalized: [FilePath.Component] = []
        for component in path.components {
            if component == ".." {
                throw FileDescriptorOps.Error.invalidRelativePath
            }
            if component == "." {
                continue
            }
            normalized.append(component)
        }
        return normalized
    }

    /// Returns a directory descriptor for `rawPath` beneath `root`, creating missing
    /// components when `makeIntermediates` is true (or for the final component).
    ///
    /// When `owned` is `true` (only when `maxEntries == 0`), the caller must close `fd`.
    /// When `owned` is `false`, `fd` is borrowed from either `root` or this cache and
    /// remains valid until the next mutating call that evicts or invalidates `components`.
    internal mutating func directoryDescriptor(
        for rawPath: FilePath,
        permissions: FilePermissions? = nil,
        makeIntermediates: Bool = true
    ) throws -> (fd: FileDescriptor, owned: Bool, components: [FilePath.Component]) {
        if rawPath.isEmpty {
            return (root, false, [])
        }

        if maxEntries > 0, let lastRaw = lastRawPath, lastRaw == rawPath, let key = lastHitKey,
            let entry = entries[key]
        {
            clock &+= 1
            entries[key]?.lastUsed = clock
            return (entry.fd, false, key)
        }

        let components = try Self.validateAndNormalize(rawPath)
        if components.isEmpty {
            return (root, false, [])
        }

        if maxEntries == 0 {
            let walked = try walkUncached(
                components,
                permissions: permissions,
                makeIntermediates: makeIntermediates
            )
            return (walked, true, components)
        }

        if let entry = entries[components] {
            clock &+= 1
            entries[components]?.lastUsed = clock
            lastRawPath = rawPath
            lastHitKey = components
            return (entry.fd, false, components)
        }

        var currentFd = root
        var startIndex = 0
        if components.count > 1 {
            for prefixLen in stride(from: components.count - 1, through: 1, by: -1) {
                let prefix = Array(components[0..<prefixLen])
                if let entry = entries[prefix] {
                    clock &+= 1
                    entries[prefix]?.lastUsed = clock
                    currentFd = entry.fd
                    startIndex = prefixLen
                    break
                }
            }
        }

        for index in startIndex..<components.count {
            let isLast = index == components.count - 1
            let nextFd = try Self.openOrCreateDirectory(
                currentFd,
                components[index],
                permissions: permissions,
                allowCreate: makeIntermediates || isLast
            )
            let key = Array(components[0...index])
            insert(key: key, fd: nextFd)
            currentFd = nextFd
        }

        lastRawPath = rawPath
        lastHitKey = components
        return (currentFd, false, components)
    }

    /// Evicts and closes all cached directory descriptors at or beneath `prefix`.
    internal mutating func invalidatePrefix(_ prefix: [FilePath.Component]) {
        if prefix.isEmpty {
            let allKeys = Array(entries.keys)
            for key in allKeys {
                removeKey(key)
            }
            return
        }
        guard
            let first = prefix.first, (componentCounts[first] ?? 0) > 0,
            let last = prefix.last, (componentCounts[last] ?? 0) > 0
        else {
            return
        }

        let toRemove = entries.keys.filter { $0.starts(with: prefix) }
        for key in toRemove {
            removeKey(key)
        }
    }

    private mutating func insert(key: [FilePath.Component], fd: FileDescriptor) {
        if entries[key] != nil {
            removeKey(key)
        }
        while entries.count >= maxEntries {
            guard let victimKey = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key else {
                break
            }
            removeKey(victimKey)
        }

        clock &+= 1
        entries[key] = CacheEntry(fd: fd, lastUsed: clock)
        for component in key {
            componentCounts[component, default: 0] += 1
        }
    }

    private mutating func removeKey(_ key: [FilePath.Component]) {
        guard let removed = entries.removeValue(forKey: key) else {
            return
        }
        try? removed.fd.close()
        for component in key {
            if let count = componentCounts[component] {
                if count <= 1 {
                    componentCounts.removeValue(forKey: component)
                } else {
                    componentCounts[component] = count - 1
                }
            }
        }
        if lastHitKey == key {
            lastHitKey = nil
            lastRawPath = nil
        }
    }

    private func walkUncached(
        _ components: [FilePath.Component],
        permissions: FilePermissions?,
        makeIntermediates: Bool
    ) throws -> FileDescriptor {
        var current = root
        var ownsCurrent = false
        do {
            for (index, component) in components.enumerated() {
                let isLast = index == components.count - 1
                let next = try Self.openOrCreateDirectory(
                    current,
                    component,
                    permissions: permissions,
                    allowCreate: makeIntermediates || isLast
                )
                if ownsCurrent {
                    try? current.close()
                }
                current = next
                ownsCurrent = true
            }
            return current
        } catch {
            if ownsCurrent {
                try? current.close()
            }
            throw error
        }
    }

    private static func openOrCreateDirectory(
        _ parent: FileDescriptor,
        _ name: FilePath.Component,
        permissions: FilePermissions?,
        allowCreate: Bool
    ) throws -> FileDescriptor {
        do {
            return try FileDescriptorOps.openDirectory(parent, name)
        } catch let error as FileDescriptorOps.Error {
            switch error {
            case .notFound:
                guard allowCreate else {
                    throw FileDescriptorOps.Error.invalidPathComponent
                }
            case .cannotFollowSymlink, .conflict:
                guard allowCreate else {
                    throw FileDescriptorOps.Error.invalidPathComponent
                }
                try FileDescriptorOps.unlink(parent, name)
            default:
                throw error
            }
        }

        try FileDescriptorOps.makeDirectory(parent, name, permissions: permissions)
        return try FileDescriptorOps.openDirectory(parent, name)
    }
}

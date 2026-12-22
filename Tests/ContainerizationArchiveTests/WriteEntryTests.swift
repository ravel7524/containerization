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

import Foundation
import Testing

@testable import ContainerizationArchive

@Suite
struct WriteEntryTests {
    @Test func posixTimestampSplitsPostAndPre1970DatesAccurately() throws {
        let post = try #require(WriteEntry.posixTimestamp(for: Date(timeIntervalSince1970: 1_700_000_000.25)))
        #expect(post.seconds == 1_700_000_000)
        #expect(post.nanoseconds == 250_000_000)

        let pre = try #require(WriteEntry.posixTimestamp(for: Date(timeIntervalSince1970: -0.75)))
        #expect(pre.seconds == -1)
        #expect(pre.nanoseconds == 250_000_000)

        let moon = try #require(WriteEntry.posixTimestamp(for: Date(timeIntervalSince1970: -14_182_940.1)))
        #expect(moon.seconds == -14_182_941)
        // `Date` stores seconds since 2001-01-01 as `Double`, whose ULP in 1969 is ~24 ns.
        #expect(abs(moon.nanoseconds - 900_000_000) < 100)

        let preExact = try #require(WriteEntry.posixTimestamp(for: Date(timeIntervalSince1970: -14_182_940.25)))
        #expect(preExact.seconds == -14_182_941)
        #expect(preExact.nanoseconds == 750_000_000)

        let past = try #require(WriteEntry.posixTimestamp(for: Date.distantPast))
        #expect(past.seconds == -62_135_769_600)
        #expect(past.nanoseconds == 0)

        // Sub-nanosecond rounding carries cleanly to next second with nsec == 0
        let carry = try #require(WriteEntry.posixTimestamp(for: Date(timeIntervalSince1970: 0.999_999_999_9)))
        #expect(carry.seconds == 1)
        #expect(carry.nanoseconds == 0)

        let negTiny = try #require(WriteEntry.posixTimestamp(for: Date(timeIntervalSince1970: -Double.leastNonzeroMagnitude)))
        #expect(negTiny.seconds == 0)
        #expect(negTiny.nanoseconds == 0)
    }

    @Test func nonFiniteAndOutOfRangeDatesUnsetTimestampWithoutTrapping() {
        #expect(WriteEntry.posixTimestamp(for: Date(timeIntervalSince1970: .nan)) == nil)
        #expect(WriteEntry.posixTimestamp(for: Date(timeIntervalSince1970: .infinity)) == nil)
        #expect(WriteEntry.posixTimestamp(for: Date(timeIntervalSince1970: -.infinity)) == nil)
        #expect(WriteEntry.posixTimestamp(for: Date(timeIntervalSince1970: 1e20)) == nil)

        let entry = WriteEntry()
        entry.modificationDate = Date(timeIntervalSince1970: 1_700_000_000.5)
        #expect(entry.modificationDate != nil)
        entry.modificationDate = Date(timeIntervalSince1970: .nan)
        #expect(entry.modificationDate == nil)
    }

    @Test func paxArchiveRoundTripPreservesSubSecondTimestampsAndEmptyXattrs() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("write-entry-test-\(UUID().uuidString).tar")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let expectedDate = Date(timeIntervalSince1970: 1_700_000_000.25)
        let config = ArchiveWriterConfiguration(format: .paxRestricted, filter: .none, options: [.xattrformat(.schily)])
        let writer = try ArchiveWriter(configuration: config)
        try writer.open(file: tmp)

        let entry = WriteEntry()
        entry.path = "sample.txt"
        entry.fileType = .regular
        entry.permissions = 0o644
        entry.size = 4
        entry.modificationDate = expectedDate
        entry.xattrs = [
            "user.empty": Data(),
            "user.binary": Data([0x00, 0x01, 0xFF]),
        ]
        try writer.writeEntry(entry: entry, data: Data("test".utf8))
        try writer.finishEncoding()

        let reader = try ArchiveReader(format: .paxRestricted, filter: .none, file: tmp)
        var sawEntry = false
        for (readEntry, data) in reader {
            sawEntry = true
            #expect(data == Data("test".utf8))
            let readMtime = try #require(readEntry.modificationDate)
            #expect(abs(readMtime.timeIntervalSince1970 - expectedDate.timeIntervalSince1970) < 1e-6)
            #expect(readEntry.xattrs["user.empty"] == Data())
            #expect(readEntry.xattrs["user.binary"] == Data([0x00, 0x01, 0xFF]))
        }
        try reader.throwIfStreamFailed()
        #expect(sawEntry)
    }
}

//
//  Section.swift
//  Flagon
//
//  This file is part of Flagon (derived from Whisky).
//
//  Flagon is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Flagon is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Flagon.
//  If not, see https://www.gnu.org/licenses/.
//

import Foundation

extension PEFile {
    /// Section Table (Section Headers)
    ///
    /// https://learn.microsoft.com/en-us/windows/win32/debug/pe-format#section-table-section-headers
    public struct Section: Hashable, Equatable, Sendable {
        public let name: String
        public let virtualSize: UInt32
        public let virtualAddress: UInt32
        public let sizeOfRawData: UInt32
        public let pointerToRawData: UInt32

        init?(bytes: [UInt8], offset: Int) {
            guard offset >= 0, offset + 40 <= bytes.count else { return nil }
            let nameSlice = bytes[offset..<(offset + 8)]
            let trimmed = nameSlice.prefix(while: { $0 != 0 })
            self.name = String(decoding: trimmed, as: UTF8.self)
            self.virtualSize = bytes.extract(UInt32.self, offset: offset + 8) ?? 0
            self.virtualAddress = bytes.extract(UInt32.self, offset: offset + 12) ?? 0
            self.sizeOfRawData = bytes.extract(UInt32.self, offset: offset + 16) ?? 0
            self.pointerToRawData = bytes.extract(UInt32.self, offset: offset + 20) ?? 0
        }

        init?(handle: FileHandle, offset: UInt64) {
            guard let raw = handle.preadBytes(count: 40, offset: offset) else {
                return nil
            }
            self.init(bytes: raw, offset: 0)
        }
    }
}

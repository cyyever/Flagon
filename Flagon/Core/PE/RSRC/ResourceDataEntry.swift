//
//  ResourceDataEntry.swift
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

/// Each Resource Data entry describes an actual unit of raw data in the Resource Data area
///
/// https://learn.microsoft.com/en-us/windows/win32/debug/pe-format#resource-data-entry
public struct ResourceDataEntry: Hashable, Equatable {
    public let dataRVA: UInt32
    public let size: UInt32

    init?(handle: FileHandle, offset: UInt64) {
        self.dataRVA = handle.extract(UInt32.self, offset: offset) ?? 0
        self.size = handle.extract(UInt32.self, offset: offset + 4) ?? 0
        let reserved = handle.extract(UInt32.self, offset: offset + 12) ?? 0
        guard reserved == 0 else { return nil }
    }

    init?(bytes: [UInt8], offset: Int) {
        guard offset >= 0, offset + 16 <= bytes.count else { return nil }
        self.dataRVA = bytes.extract(UInt32.self, offset: offset) ?? 0
        self.size = bytes.extract(UInt32.self, offset: offset + 4) ?? 0
        let reserved = bytes.extract(UInt32.self, offset: offset + 12) ?? 0
        guard reserved == 0 else { return nil }
    }

    public func resolveRVA(sections: [PEFile.Section]) -> UInt32? {
        sections
            .first { section in
                section.virtualAddress <= dataRVA && dataRVA < (section.virtualAddress + section.virtualSize)
            }
            .map { section in
                section.pointerToRawData + (dataRVA - section.virtualAddress)
            }
    }
}

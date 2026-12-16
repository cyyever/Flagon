//
//  ResourceDirectoryTable.swift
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

/// This data structure should be considered the heading of a table,
/// because the table actually consists of directory entries
///
/// https://learn.microsoft.com/en-us/windows/win32/debug/pe-format#resource-directory-table
public struct ResourceDirectoryTable: Hashable, Equatable {
    public let subtables: [Self]
    public let entries: [ResourceDataEntry]

    /// Read the Resource Directory Table from an in-memory `.rsrc` buffer.
    init(bytes: [UInt8], offset initialOffset: Int = 0, types: [ResourceType]? = nil, depth: Int = 0) {
        guard depth < 16, initialOffset >= 0, initialOffset + 16 <= bytes.count else {
            self.subtables = []
            self.entries = []
            return
        }

        var offset = initialOffset + 12  // Skip characteristics, timestamp, version
        let numberOfNameEntries = Int(bytes.extract(UInt16.self, offset: offset) ?? 0)
        offset += 2
        let numberOfIdEntries = Int(bytes.extract(UInt16.self, offset: offset) ?? 0)
        offset += 2

        offset += numberOfNameEntries * 8

        var subtables: [Self] = []
        var entries: [ResourceDataEntry] = []

        for _ in 0..<numberOfIdEntries {
            guard offset + 8 <= bytes.count else { break }
            let directoryEntry = ResourceDirectoryEntry.ID(bytes: bytes, offset: offset)
            offset += 8

            if let types {
                guard types.contains(directoryEntry.type) else {
                    continue
                }
            }

            if directoryEntry.isDirectory {
                let subtable = Self(
                    bytes: bytes,
                    offset: Int(directoryEntry.offset),
                    depth: depth + 1
                )
                subtables.append(subtable)
            } else if let entry = ResourceDataEntry(
                bytes: bytes,
                offset: Int(directoryEntry.offset)
            ) {
                entries.append(entry)
            }
        }

        self.subtables = subtables
        self.entries = entries
    }

    /// Read the Resource Directory Table
    ///
    /// - Parameters:
    ///   - fileHandle: The file handle to read the data from.
    ///   - pointerToRawData: The offset to the Resource Directory Table in the file handle.
    ///   - types: Only read entrys of the given types. Only applies to the root table. Defaults to `nil`.
    init(handle: FileHandle, pointerToRawData: UInt64, types: [ResourceType]?) {
        self.init(handle: handle, pointerToRawData: pointerToRawData, offset: 0, types: types)
    }

    /// Read the Resource Directory Table
    ///
    /// - Parameters:
    ///   - fileHandle: The file handle to read the data from.
    ///   - pointerToRawData: The offset to the Resource Directory Table in the file handle.
    ///   - offset: Additional offset to the `pointerToRawData`.
    ///             Use only for sub-tables. The root-table has the offset 0.
    ///   - types: Only read entrys of the given types. Only applies to the root table. Defaults to `nil`.
    init(
        handle: FileHandle,
        pointerToRawData: UInt64,
        offset initialOffset: UInt64,
        types: [ResourceType]? = nil
    ) {
        var offset = pointerToRawData + initialOffset + 12  // Skip characteristics, timestamp, version
        let numberOfNameEntries = handle.extract(UInt16.self, offset: offset) ?? 0
        offset += 2
        let numberOfIdEntries = handle.extract(UInt16.self, offset: offset) ?? 0
        offset += 2

        var subtables: [Self] = []
        var entries: [ResourceDataEntry] = []

        for _ in 0..<numberOfNameEntries {
            // We don't care about named entries
            // the entries we're looking for are ID'd
            offset += 8
        }

        for _ in 0..<numberOfIdEntries {
            let directoryEntry = ResourceDirectoryEntry.ID(handle: handle, offset: offset)
            offset += 8

            if let types {
                // If we filter for specific types the directory entry type must be included
                guard types.contains(directoryEntry.type) else {
                    continue
                }
            }

            if directoryEntry.isDirectory {
                let subtable = Self(
                    handle: handle,
                    pointerToRawData: pointerToRawData,
                    offset: UInt64(directoryEntry.offset)
                )
                subtables.append(subtable)
            } else if let entry = ResourceDataEntry(
                handle: handle,
                offset: pointerToRawData + UInt64(directoryEntry.offset)
            ) {
                entries.append(entry)
            }
        }

        self.subtables = subtables
        self.entries = entries
    }

    /// Access all entries from this table and all its subtables
    public var allEntries: [ResourceDataEntry] {
        var entries = self.entries
        for subtable in subtables {
            entries.append(contentsOf: subtable.allEntries)
        }
        return entries
    }
}

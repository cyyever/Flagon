//
//  PortableExecutable.swift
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

import AppKit
import Foundation

public struct PEError: Error {
    public let message: String

    static let invalidPEFile = Self(message: "Invalid PE file")
}

/// Microsoft Portable Executable
///
/// https://learn.microsoft.com/en-us/windows/win32/debug/pe-format
public struct PEFile: Hashable, Equatable, Sendable {
    /// URL to the file
    public let url: URL
    /// COFF File Header (Object and Image)
    public let coffFileHeader: COFFFileHeader
    /// The Section Table (Section Headers)
    public let sections: [Section]

    public init(url: URL) throws {
        self.url = url
        let fileHandle = try FileHandle(forReadingFrom: url)
        defer {
            try? fileHandle.close()
        }

        // (0x3C) Pointer to PE Header
        guard let peOffset = fileHandle.extract(UInt32.self, offset: 0x3C) else {
            throw PEError.invalidPEFile
        }
        var offset = UInt64(peOffset)
        guard let coffBytes = fileHandle.preadBytes(count: 24, offset: offset),
              let peHeader = coffBytes.extract(UInt32.self, offset: 0),
              peHeader.bigEndian == 0x5045_0000
        else {
            throw PEError.invalidPEFile
        }

        let coffFileHeader = COFFFileHeader(bytes: coffBytes, offset: 0)
        offset += 24  // Size of COFFHeader
        self.coffFileHeader = coffFileHeader
        offset += UInt64(coffFileHeader.sizeOfOptionalHeader)

        let sectionCount = Int(coffFileHeader.numberOfSections)
        var sections: [Section] = []
        sections.reserveCapacity(sectionCount)
        if sectionCount > 0, let sectionBytes = fileHandle.preadBytes(count: sectionCount * 40, offset: offset) {
            for idx in 0..<sectionCount {
                if let section = Section(bytes: sectionBytes, offset: idx * 40) {
                    sections.append(section)
                }
            }
        } else {
            for _ in 0..<sectionCount {
                if let section = Section(handle: fileHandle, offset: offset) {
                    sections.append(section)
                }
                offset += 40  // Size of Section
            }
        }
        self.sections = sections
    }

    /// Read the resource section
    ///
    /// - Parameters:
    ///   - handle: The `FileHandle` to read the resource table section from.
    ///   - types: Only read entrys of the given types. Only applies to the root table. Default includes all types.
    /// - Returns: The resource table section
    private func rsrc(handle: FileHandle, types: [ResourceType] = ResourceType.allCases) -> ResourceDirectoryTable? {
        if let resourceSection = sections.first(where: { $0.name == ".rsrc" }) {
            return ResourceDirectoryTable(
                handle: handle,
                pointerToRawData: UInt64(resourceSection.pointerToRawData),
                types: types
            )
        } else {
            return nil
        }
    }

    /// The best icon for this executable
    /// - Returns: An `NSImage` if there is a renderable icon in the resource directory table
    public func bestIcon() -> NSImage? {
        guard let resourceSection = sections.first(where: { $0.name == ".rsrc" }) else {
            return nil
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer {
            try? handle.close()
        }

        // Batch-read the `.rsrc` section in a single pread when it is reasonably sized (<= 16 MiB)
        // so resource tree traversal and icon decoding avoid dozens of small pread syscalls.
        let rsrcBytes: [UInt8]? =
            if resourceSection.sizeOfRawData > 0, resourceSection.sizeOfRawData <= 16 * 1024 * 1024 {
                handle.preadBytes(
                    count: Int(resourceSection.sizeOfRawData),
                    offset: UInt64(resourceSection.pointerToRawData)
                )
            } else {
                nil
            }

        let rsrcTable: ResourceDirectoryTable? =
            if let rsrcBytes {
                ResourceDirectoryTable(bytes: rsrcBytes, offset: 0, types: [.icon])
            } else {
                rsrc(handle: handle, types: [.icon])
            }
        guard let rsrcTable else { return nil }

        let icons = rsrcTable.allEntries
            .compactMap { entry -> NSImage? in
                guard let fileOffset = entry.resolveRVA(sections: sections) else { return nil }
                if let rsrcBytes, fileOffset >= resourceSection.pointerToRawData {
                    let relOffset = Int(fileOffset - resourceSection.pointerToRawData)
                    let entrySize = Int(entry.size)
                    if relOffset >= 0, entrySize >= 0, relOffset <= rsrcBytes.count - entrySize {
                        let bitmapInfo = BitmapInfoHeader(bytes: rsrcBytes, offset: relOffset)
                        if bitmapInfo.size != 40 {
                            let iconData = Data(rsrcBytes[relOffset..<(relOffset + entrySize)])
                            if let rep = NSBitmapImageRep(data: iconData) {
                                let image = NSImage(size: rep.size)
                                image.addRepresentation(rep)
                                return image
                            }
                        } else if bitmapInfo.colorFormat != .unknown {
                            return bitmapInfo.renderBitmap(
                                bytes: rsrcBytes, offset: relOffset + Int(bitmapInfo.size)
                            )
                        }
                        return nil
                    }
                }

                let bitmapInfo = BitmapInfoHeader(handle: handle, offset: UInt64(fileOffset))
                if bitmapInfo.size != 40 {
                    if let iconBytes = handle.preadBytes(count: Int(entry.size), offset: UInt64(fileOffset)),
                       let rep = NSBitmapImageRep(data: Data(iconBytes)) {
                        let image = NSImage(size: rep.size)
                        image.addRepresentation(rep)
                        return image
                    }
                } else if bitmapInfo.colorFormat != .unknown {
                    return bitmapInfo.renderBitmap(handle: handle, offset: UInt64(fileOffset + bitmapInfo.size))
                }

                return nil
            }
            .filter { $0.isValid }

        if !icons.isEmpty {
            return icons.max(by: { $0.size.height < $1.size.height })
        } else {
            return NSImage()
        }
    }
}

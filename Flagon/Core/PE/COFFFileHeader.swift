//
//  COFFFileHeader.swift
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
    /// COFF File Header (Object and Image)
    ///
    /// https://learn.microsoft.com/en-us/windows/win32/debug/pe-format#coff-file-header-object-and-image
    public struct COFFFileHeader: Hashable, Equatable, Sendable {
        public let numberOfSections: UInt16
        public let sizeOfOptionalHeader: UInt16

        init(handle: FileHandle, offset: UInt64) {
            self.numberOfSections = handle.extract(UInt16.self, offset: offset + 6) ?? 0
            self.sizeOfOptionalHeader = handle.extract(UInt16.self, offset: offset + 20) ?? 0
        }

        init(bytes: [UInt8], offset: Int = 0) {
            self.numberOfSections = bytes.extract(UInt16.self, offset: offset + 6) ?? 0
            self.sizeOfOptionalHeader = bytes.extract(UInt16.self, offset: offset + 20) ?? 0
        }
    }
}

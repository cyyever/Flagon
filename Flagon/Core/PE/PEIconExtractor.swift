// Copyright (c) 2026 cyy. All rights reserved.

import AppKit
import CoreGraphics
import Darwin
import Foundation

public struct PEFile: Hashable, Equatable, Sendable {
    public enum Error: Swift.Error, Sendable {
        case unreadableFile
        case invalidDOSHeader
        case invalidPESignature
        case invalidCOFFHeader
        case invalidSectionTable
    }

    private struct Section: Hashable, Sendable {
        let name: String
        let virtualSize: UInt32
        let virtualAddress: UInt32
        let sizeOfRawData: UInt32
        let pointerToRawData: UInt32
    }

    private struct ResourceDataEntry {
        let rva: UInt32
        let size: UInt32
    }

    private static let maxResourceSectionBytes = 32 * 1024 * 1024
    private static let maxIconBytes = 16 * 1024 * 1024
    private static let maxResourceDepth = 8
    private static let maxIconEntries = 256
    private static let maxIconDimension = 4096
    private static let rtIconTypeID: UInt32 = 3
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    private let url: URL
    private let sections: [Section]
    private let resourceDirectoryRVA: UInt32?
    private let resourceDirectorySize: UInt32?

    public init(url: URL) throws {
        guard let file = FileReader(url: url) else {
            throw Error.unreadableFile
        }

        // DOS header: "MZ" magic and e_lfanew at 0x3C.
        guard let dosHeader = file.read(at: 0, count: 64),
              dosHeader.byte(at: 0) == 0x4D,
              dosHeader.byte(at: 1) == 0x5A,
              let peOffset32 = dosHeader.uint32(at: 0x3C) else {
            throw Error.invalidDOSHeader
        }
        let peOffset = UInt64(peOffset32)

        // PE signature ("PE\0\0") + 20-byte COFF header.
        guard let peAndCoff = file.read(at: peOffset, count: 24),
              peAndCoff.byte(at: 0) == 0x50,
              peAndCoff.byte(at: 1) == 0x45,
              peAndCoff.byte(at: 2) == 0x00,
              peAndCoff.byte(at: 3) == 0x00 else {
            throw Error.invalidPESignature
        }

        guard let numberOfSections = peAndCoff.uint16(at: 4 + 2),
              let sizeOfOptionalHeader = peAndCoff.uint16(at: 4 + 16) else {
            throw Error.invalidCOFFHeader
        }

        // Optional header: check Data Directory entry #2 (Resource Table).
        var resRVA: UInt32?
        var resSize: UInt32?
        let optOffset = peOffset + 24
        if sizeOfOptionalHeader >= 2,
           let optData = file.read(at: optOffset, count: Int(sizeOfOptionalHeader)),
           let magic = optData.uint16(at: 0) {
            let numRvaOffset: Int?
            let dataDirOffset: Int?
            switch magic {
            case 0x010B: // PE32
                numRvaOffset = 92
                dataDirOffset = 96
            case 0x020B: // PE32+
                numRvaOffset = 108
                dataDirOffset = 112
            default:
                numRvaOffset = nil
                dataDirOffset = nil
            }
            if let numOff = numRvaOffset,
               let dirOff = dataDirOffset,
               let numDirs = optData.uint32(at: numOff),
               numDirs > 2,
               let rva = optData.uint32(at: dirOff + 16),
               let size = optData.uint32(at: dirOff + 20),
               rva != 0 {
                resRVA = rva
                resSize = size
            }
        }

        // Section headers: 40 bytes each.
        let sectionTableOffset = optOffset + UInt64(sizeOfOptionalHeader)
        let sectionTableBytes = Int(numberOfSections) * 40
        guard let secData = file.read(at: sectionTableOffset, count: sectionTableBytes) else {
            throw Error.invalidSectionTable
        }

        var parsedSections: [Section] = []
        parsedSections.reserveCapacity(Int(numberOfSections))
        for i in 0 ..< Int(numberOfSections) {
            let base = i * 40
            guard let nameBytes = secData.slice(at: base, count: 8),
                  let virtualSize = secData.uint32(at: base + 8),
                  let virtualAddress = secData.uint32(at: base + 12),
                  let sizeOfRawData = secData.uint32(at: base + 16),
                  let pointerToRawData = secData.uint32(at: base + 20) else {
                throw Error.invalidSectionTable
            }
            let trimmed = nameBytes.prefix { $0 != 0 }
            let name = String(decoding: trimmed, as: UTF8.self)
            parsedSections.append(Section(
                name: name,
                virtualSize: virtualSize,
                virtualAddress: virtualAddress,
                sizeOfRawData: sizeOfRawData,
                pointerToRawData: pointerToRawData
            ))
        }

        self.url = url
        self.sections = parsedSections
        self.resourceDirectoryRVA = resRVA
        self.resourceDirectorySize = resSize
    }

    public func bestIcon() -> NSImage? {
        guard let file = FileReader(url: url),
              let (rsrcFileOffset, rsrcByteCount) = locateResourceDirectory(fileSize: file.fileSize),
              let rsrcData = file.read(at: rsrcFileOffset, count: rsrcByteCount) else {
            return nil
        }

        let entries = collectIconEntries(in: rsrcData)
        guard !entries.isEmpty else { return nil }

        var bestImage: NSImage?
        var bestMaxDim = 0
        var bestArea = 0

        for entry in entries {
            guard entry.size > 0,
                  Int(entry.size) <= Self.maxIconBytes,
                  let fileOffset = rvaToFileOffset(entry.rva),
                  let payload = file.read(at: fileOffset, count: Int(entry.size)),
                  let decoded = Self.decodeIcon(payload) else {
                continue
            }
            let maxDim = max(decoded.width, decoded.height)
            let area = decoded.width * decoded.height
            if maxDim > bestMaxDim || (maxDim == bestMaxDim && area > bestArea) {
                bestMaxDim = maxDim
                bestArea = area
                bestImage = decoded.image
            }
        }

        return bestImage
    }

    // MARK: - Section & Resource Directory Traversal

    private func rvaToFileOffset(_ rva: UInt32) -> UInt64? {
        let rva64 = UInt64(rva)
        for section in sections {
            let va = UInt64(section.virtualAddress)
            let span = UInt64(max(section.virtualSize, section.sizeOfRawData))
            guard rva64 >= va, rva64 < va + span else { continue }
            let delta = rva64 - va
            guard delta < UInt64(section.sizeOfRawData) else { return nil }
            return UInt64(section.pointerToRawData) + delta
        }
        return nil
    }

    private func locateResourceDirectory(fileSize: UInt64) -> (offset: UInt64, count: Int)? {
        if let rva = resourceDirectoryRVA, let offset = rvaToFileOffset(rva), offset < fileSize {
            let available = fileSize - offset
            let rawSize: UInt64
            if let dirSize = resourceDirectorySize, dirSize > 0 {
                rawSize = min(UInt64(dirSize), available)
            } else {
                rawSize = available
            }
            let clamped = Int(min(rawSize, UInt64(Self.maxResourceSectionBytes)))
            if clamped >= 16 {
                return (offset, clamped)
            }
        }

        if let rsrc = sections.first(where: { $0.name == ".rsrc" }) {
            let offset = UInt64(rsrc.pointerToRawData)
            guard offset < fileSize else { return nil }
            let available = min(UInt64(rsrc.sizeOfRawData), fileSize - offset)
            let clamped = Int(min(available, UInt64(Self.maxResourceSectionBytes)))
            if clamped >= 16 {
                return (offset, clamped)
            }
        }

        return nil
    }

    private func collectIconEntries(in rsrc: BinaryView) -> [ResourceDataEntry] {
        guard let namedCount = rsrc.uint16(at: 12),
              let idCount = rsrc.uint16(at: 14) else {
            return []
        }

        var results: [ResourceDataEntry] = []
        var visited = Set<Int>([0])
        let total = Int(namedCount) + Int(idCount)

        for i in 0 ..< total {
            let entryOff = 16 + i * 8
            guard let nameOrId = rsrc.uint32(at: entryOff),
                  let offsetToData = rsrc.uint32(at: entryOff + 4) else {
                break
            }
            // Level 0: match integer ID == RT_ICON (3).
            guard (nameOrId & 0x8000_0000) == 0, nameOrId == Self.rtIconTypeID else {
                continue
            }
            walkResourceNode(
                rsrc: rsrc,
                offsetToData: offsetToData,
                depth: 1,
                visited: &visited,
                results: &results
            )
        }
        return results
    }

    private func walkResourceNode(
        rsrc: BinaryView,
        offsetToData: UInt32,
        depth: Int,
        visited: inout Set<Int>,
        results: inout [ResourceDataEntry]
    ) {
        guard depth <= Self.maxResourceDepth, results.count < Self.maxIconEntries else {
            return
        }

        let isSubdirectory = (offsetToData & 0x8000_0000) != 0
        let targetOffset = Int(offsetToData & 0x7FFF_FFFF)

        if !isSubdirectory {
            guard let dataRVA = rsrc.uint32(at: targetOffset),
                  let dataSize = rsrc.uint32(at: targetOffset + 4) else {
                return
            }
            results.append(ResourceDataEntry(rva: dataRVA, size: dataSize))
            return
        }

        guard visited.insert(targetOffset).inserted,
              let namedCount = rsrc.uint16(at: targetOffset + 12),
              let idCount = rsrc.uint16(at: targetOffset + 14) else {
            return
        }

        let total = Int(namedCount) + Int(idCount)
        for i in 0 ..< total {
            guard results.count < Self.maxIconEntries else { return }
            let entryOff = targetOffset + 16 + i * 8
            guard let childOffset = rsrc.uint32(at: entryOff + 4) else { break }
            walkResourceNode(
                rsrc: rsrc,
                offsetToData: childOffset,
                depth: depth + 1,
                visited: &visited,
                results: &results
            )
        }
    }

    // MARK: - Icon Decoding (PNG & DIB)

    private static func decodeIcon(_ view: BinaryView) -> (image: NSImage, width: Int, height: Int)? {
        if view.hasPrefix(pngSignature) {
            return decodePNG(view.data)
        }
        return decodeDIB(view)
    }

    private static func decodePNG(_ data: Data) -> (image: NSImage, width: Int, height: Int)? {
        guard let image = NSImage(data: data) else { return nil }
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return (image, rep.pixelsWide, rep.pixelsHigh)
        }
        let w = Int(image.size.width)
        let h = Int(image.size.height)
        guard w > 0, h > 0 else { return nil }
        return (image, w, h)
    }

    private static func decodeDIB(_ view: BinaryView) -> (image: NSImage, width: Int, height: Int)? {
        guard let biSize = view.uint32(at: 0), biSize == 40,
              let rawWidth = view.int32(at: 4),
              let rawHeight = view.int32(at: 8),
              let bitCount = view.uint16(at: 14),
              let compression = view.uint32(at: 16),
              let clrUsed = view.uint32(at: 32) else {
            return nil
        }

        // Only uncompressed BI_RGB DIB icons are supported.
        guard compression == 0 else { return nil }

        let width = Int(rawWidth)
        let isTopDown = rawHeight < 0
        let height = Int(abs(Int64(rawHeight)) / 2)
        guard width > 0, width <= maxIconDimension,
              height > 0, height <= maxIconDimension else {
            return nil
        }

        guard bitCount == 32 || bitCount == 24 || bitCount == 8 || bitCount == 4 || bitCount == 1 else {
            return nil
        }

        let paletteCount: Int
        if bitCount <= 8 {
            let maxColors = 1 << Int(bitCount)
            paletteCount = clrUsed == 0 ? maxColors : min(Int(clrUsed), maxColors)
        } else {
            paletteCount = Int(clrUsed)
        }

        let paletteOffset = 40
        let paletteBytes = paletteCount * 4
        let xorOffset = paletteOffset + paletteBytes
        let xorStride = ((width * Int(bitCount) + 31) / 32) * 4
        let xorSize = xorStride * height
        guard xorOffset <= view.count, xorSize <= view.count - xorOffset else {
            return nil
        }

        let andOffset = xorOffset + xorSize
        let andStride = ((width + 31) / 32) * 4
        let andSize = andStride * height
        let hasAndMask = andOffset <= view.count && andSize <= view.count - andOffset

        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        var anyNonZeroAlpha = false

        @inline(__always)
        func andMaskAlpha(srcRow: Int, x: Int) -> UInt8 {
            guard hasAndMask else { return 255 }
            let maskByte = view.byteUnchecked(at: andOffset + srcRow * andStride + (x >> 3))
            let transparent = (maskByte >> (7 - (x & 7))) & 1
            return transparent == 1 ? 0 : 255
        }

        @inline(__always)
        func paletteColor(index: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            guard index >= 0, index < paletteCount else { return (0, 0, 0) }
            let p = paletteOffset + index * 4
            return (
                r: view.byteUnchecked(at: p + 2),
                g: view.byteUnchecked(at: p + 1),
                b: view.byteUnchecked(at: p)
            )
        }

        for y in 0 ..< height {
            let srcRow = isTopDown ? y : (height - 1 - y)
            let srcRowBase = xorOffset + srcRow * xorStride
            let dstRowBase = y * width * 4

            switch bitCount {
            case 32:
                for x in 0 ..< width {
                    let s = srcRowBase + x * 4
                    let d = dstRowBase + x * 4
                    let a = view.byteUnchecked(at: s + 3)
                    if a != 0 { anyNonZeroAlpha = true }
                    rgba[d] = view.byteUnchecked(at: s + 2)
                    rgba[d + 1] = view.byteUnchecked(at: s + 1)
                    rgba[d + 2] = view.byteUnchecked(at: s)
                    rgba[d + 3] = a
                }
            case 24:
                for x in 0 ..< width {
                    let s = srcRowBase + x * 3
                    let d = dstRowBase + x * 4
                    rgba[d] = view.byteUnchecked(at: s + 2)
                    rgba[d + 1] = view.byteUnchecked(at: s + 1)
                    rgba[d + 2] = view.byteUnchecked(at: s)
                    rgba[d + 3] = andMaskAlpha(srcRow: srcRow, x: x)
                }
            case 8:
                for x in 0 ..< width {
                    let idx = Int(view.byteUnchecked(at: srcRowBase + x))
                    let c = paletteColor(index: idx)
                    let d = dstRowBase + x * 4
                    rgba[d] = c.r
                    rgba[d + 1] = c.g
                    rgba[d + 2] = c.b
                    rgba[d + 3] = andMaskAlpha(srcRow: srcRow, x: x)
                }
            case 4:
                for x in 0 ..< width {
                    let byte = view.byteUnchecked(at: srcRowBase + (x >> 1))
                    let idx = Int((x & 1) == 0 ? (byte >> 4) : (byte & 0x0F))
                    let c = paletteColor(index: idx)
                    let d = dstRowBase + x * 4
                    rgba[d] = c.r
                    rgba[d + 1] = c.g
                    rgba[d + 2] = c.b
                    rgba[d + 3] = andMaskAlpha(srcRow: srcRow, x: x)
                }
            case 1:
                for x in 0 ..< width {
                    let byte = view.byteUnchecked(at: srcRowBase + (x >> 3))
                    let idx = Int((byte >> (7 - (x & 7))) & 1)
                    let c = paletteColor(index: idx)
                    let d = dstRowBase + x * 4
                    rgba[d] = c.r
                    rgba[d + 1] = c.g
                    rgba[d + 2] = c.b
                    rgba[d + 3] = andMaskAlpha(srcRow: srcRow, x: x)
                }
            default:
                return nil
            }
        }

        // Legacy 32-bit icons may have an all-zero alpha channel; fall back to the 1-bit AND mask.
        if bitCount == 32 && !anyNonZeroAlpha {
            for y in 0 ..< height {
                let srcRow = isTopDown ? y : (height - 1 - y)
                let dstRowBase = y * width * 4
                for x in 0 ..< width {
                    rgba[dstRowBase + x * 4 + 3] = andMaskAlpha(srcRow: srcRow, x: x)
                }
            }
        }

        let rgbaData = Data(rgba)
        guard let provider = CGDataProvider(data: rgbaData as CFData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            return nil
        }

        let image = NSImage(cgImage: cgImage, size: NSSize(width: width, height: height))
        return (image, width, height)
    }
}

// MARK: - Bounded File & Binary Helpers

private final class FileReader {
    private let fd: Int32
    let fileSize: UInt64

    init?(url: URL) {
        let opened = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY)
        }
        guard opened >= 0 else { return nil }

        var st = stat()
        guard Darwin.fstat(opened, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0 else {
            Darwin.close(opened)
            return nil
        }

        self.fd = opened
        self.fileSize = UInt64(st.st_size)
    }

    deinit {
        Darwin.close(fd)
    }

    func read(at offset: UInt64, count: Int) -> BinaryView? {
        guard count >= 0,
              offset <= fileSize,
              UInt64(count) <= fileSize - offset,
              offset <= UInt64(off_t.max) else {
            return nil
        }
        if count == 0 {
            return BinaryView(data: Data())
        }

        var buffer = Data(count: count)
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var totalRead = 0
            while totalRead < count {
                let n = Darwin.pread(
                    fd,
                    base.advanced(by: totalRead),
                    count - totalRead,
                    off_t(offset) + off_t(totalRead)
                )
                if n > 0 {
                    totalRead += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        return ok ? BinaryView(data: buffer) : nil
    }
}

private struct BinaryView {
    let data: Data

    var count: Int { data.count }

    func byte(at offset: Int) -> UInt8? {
        guard offset >= 0, offset < data.count else { return nil }
        return data[data.startIndex + offset]
    }

    @inline(__always)
    func byteUnchecked(at offset: Int) -> UInt8 {
        data[data.startIndex + offset]
    }

    func uint16(at offset: Int) -> UInt16? {
        guard offset >= 0, data.count - offset >= 2 else { return nil }
        let i = data.startIndex + offset
        return UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    func uint32(at offset: Int) -> UInt32? {
        guard offset >= 0, data.count - offset >= 4 else { return nil }
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    func int32(at offset: Int) -> Int32? {
        uint32(at: offset).map(Int32.init(bitPattern:))
    }

    func slice(at offset: Int, count: Int) -> Data? {
        guard offset >= 0, count >= 0, data.count - offset >= count else { return nil }
        let start = data.startIndex + offset
        return data[start ..< (start + count)]
    }

    func hasPrefix(_ bytes: [UInt8]) -> Bool {
        guard data.count >= bytes.count else { return false }
        for (i, expected) in bytes.enumerated() where data[data.startIndex + i] != expected {
            return false
        }
        return true
    }
}

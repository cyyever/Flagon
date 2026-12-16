//
//  BitmapInfo.swift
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

public struct BitmapInfoHeader: Hashable {
    public let size: UInt32
    public let width: Int32
    public let height: Int32
    public let bitCount: UInt16
    public let clrUsed: UInt32

    public let originDirection: BitmapOriginDirection
    public let colorFormat: ColorFormat

    private init(size: UInt32, width: Int32, height: Int32, bitCount: UInt16, clrUsed: UInt32) {
        self.size = size
        self.width = width
        self.height = height
        self.bitCount = bitCount
        self.clrUsed = clrUsed
        self.originDirection = height < 0 ? .upperLeft : .bottomLeft
        self.colorFormat = ColorFormat(rawValue: bitCount) ?? .unknown
    }

    init(bytes: [UInt8], offset: Int) {
        self.init(
            size: bytes.extract(UInt32.self, offset: offset) ?? 0,
            width: bytes.extract(Int32.self, offset: offset + 4) ?? 0,
            height: bytes.extract(Int32.self, offset: offset + 8) ?? 0,
            bitCount: bytes.extract(UInt16.self, offset: offset + 14) ?? 0,
            clrUsed: bytes.extract(UInt32.self, offset: offset + 32) ?? 0
        )
    }

    init(handle: FileHandle, offset: UInt64) {
        if let raw = handle.preadBytes(count: 40, offset: offset) {
            self.init(bytes: raw, offset: 0)
        } else {
            self.init(
                size: handle.extract(UInt32.self, offset: offset) ?? 0,
                width: handle.extract(Int32.self, offset: offset + 4) ?? 0,
                height: handle.extract(Int32.self, offset: offset + 8) ?? 0,
                bitCount: handle.extract(UInt16.self, offset: offset + 14) ?? 0,
                clrUsed: handle.extract(UInt32.self, offset: offset + 32) ?? 0
            )
        }
    }

    func renderBitmap(bytes: [UInt8], offset: Int) -> NSImage? {
        var cursorOffset = offset
        let colorTable = buildColorTable(bytes: bytes, offset: &cursorOffset)
        return renderBitmapPixels(colorTable: colorTable) { byteCount in
            guard cursorOffset >= 0, cursorOffset <= bytes.count - byteCount else { return nil }
            return ArraySlice(bytes[cursorOffset..<(cursorOffset + byteCount)])
        }
    }

    func renderBitmap(handle: FileHandle, offset: UInt64) -> NSImage? {
        var cursorOffset = offset
        let colorTable = buildColorTable(offset: &cursorOffset, handle: handle)
        return renderBitmapPixels(colorTable: colorTable) { byteCount in
            guard let raw = handle.preadBytes(count: byteCount, offset: cursorOffset) else { return nil }
            return ArraySlice(raw)
        }
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func renderBitmapPixels(
        colorTable: [ColorQuad],
        loadPixels: (Int) -> ArraySlice<UInt8>?
    ) -> NSImage? {
        let rowCount = Int(height / 2)
        let colCount = Int(width)
        guard rowCount > 0, colCount > 0 else { return nil }

        let bytesPerPixel: Int
        switch colorFormat {
        case .indexed8: bytesPerPixel = 1
        case .sampled16: bytesPerPixel = 2
        case .sampled24: bytesPerPixel = 3
        case .sampled32: bytesPerPixel = 4
        case .indexed1, .indexed2, .indexed4, .unknown:
            return nil
        }

        let (pixelCount, ov1) = rowCount.multipliedReportingOverflow(by: colCount)
        let (byteCount, ov2) = pixelCount.multipliedReportingOverflow(by: bytesPerPixel)
        guard !ov1, !ov2, let raw = loadPixels(byteCount) else {
            return nil
        }

        var pixels = [ColorQuad](repeating: ColorQuad(red: 0, green: 0, blue: 0, alpha: 0), count: pixelCount)
        var cursor = raw.startIndex

        for row in 0..<rowCount {
            let dstRow = originDirection == .upperLeft ? row : (rowCount - 1 - row)
            let rowBase = dstRow * colCount
            for col in 0..<colCount {
                let quad: ColorQuad
                switch colorFormat {
                case .indexed8:
                    let index = Int(raw[cursor])
                    quad = index < colorTable.count
                        ? colorTable[index]
                        : ColorQuad(red: 0, green: 0, blue: 0, alpha: 0)
                case .sampled16:
                    let sample = UInt16(raw[cursor]) | (UInt16(raw[cursor + 1]) << 8)
                    let red = sample & 0x001F
                    let green = (sample & 0x03E0) >> 5
                    let blue = (sample & 0x7C00) >> 10
                    quad = ColorQuad(red: UInt8(red), green: UInt8(green), blue: UInt8(blue), alpha: 1)
                case .sampled24:
                    quad = ColorQuad(red: raw[cursor + 2], green: raw[cursor + 1], blue: raw[cursor], alpha: 1)
                case .sampled32:
                    quad = ColorQuad(
                        red: raw[cursor + 2], green: raw[cursor + 1], blue: raw[cursor], alpha: raw[cursor + 3]
                    )
                case .indexed1, .indexed2, .indexed4, .unknown:
                    quad = ColorQuad(red: 0, green: 0, blue: 0, alpha: 0)
                }
                pixels[rowBase + col] = quad
                cursor += bytesPerPixel
            }
        }

        return constructImage(pixels: pixels)
    }

    private func decodeColorTable(raw: ArraySlice<UInt8>, count: Int) -> [ColorQuad] {
        var colorTable: [ColorQuad] = []
        colorTable.reserveCapacity(count)
        let baseStart = raw.startIndex
        for idx in 0..<count {
            let base = baseStart + idx * 4
            let blue = raw[base]
            let green = raw[base + 1]
            let red = raw[base + 2]
            colorTable.append(
                ColorQuad(
                    red: red,
                    green: green,
                    blue: blue,
                    alpha: Int(red) + Int(green) + Int(blue) == 0 ? 0 : 255))
        }
        return colorTable
    }

    func buildColorTable(bytes: [UInt8], offset: inout Int) -> [ColorQuad] {
        let count = Int(clrUsed)
        let byteCount = count * 4
        guard count > 0, offset >= 0, offset <= bytes.count - byteCount else {
            return []
        }
        let slice = ArraySlice(bytes[offset..<(offset + byteCount)])
        offset += byteCount
        return decodeColorTable(raw: slice, count: count)
    }

    func buildColorTable(offset: inout UInt64, handle: FileHandle) -> [ColorQuad] {
        let count = Int(clrUsed)
        guard count > 0, let raw = handle.preadBytes(count: count * 4, offset: offset) else {
            return []
        }
        offset += UInt64(count * 4)
        return decodeColorTable(raw: ArraySlice(raw), count: count)
    }

    func constructImage(pixels: [ColorQuad]) -> NSImage? {
        var pixels = pixels

        if !pixels.isEmpty {
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
            let quadStride = MemoryLayout<ColorQuad>.stride

            let pixelData = Data(bytes: &pixels, count: pixels.count * quadStride) as CFData
            if let providerRef = CGDataProvider(data: pixelData) {
                let cgImg = CGImage(
                    width: Int(width),
                    height: Int(height / 2),
                    bitsPerComponent: 8,
                    bitsPerPixel: 32,
                    bytesPerRow: Int(width) * quadStride,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: bitmapInfo,
                    provider: providerRef,
                    decode: nil,
                    shouldInterpolate: true,
                    intent: .defaultIntent,
                )
                if let cgImg {
                    return NSImage(cgImage: cgImg, size: .zero)
                }
            }
        }

        return nil
    }
}

public struct ColorQuad {
    var red: UInt8
    var green: UInt8
    var blue: UInt8
    var alpha: UInt8
}

public enum BitmapOriginDirection {
    case bottomLeft
    case upperLeft
}

public enum ColorFormat: UInt16 {
    case unknown = 0
    case indexed1 = 1
    case indexed2 = 2
    case indexed4 = 4
    case indexed8 = 8
    case sampled16 = 16
    case sampled24 = 24
    case sampled32 = 32
}

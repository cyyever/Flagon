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

    init(handle: FileHandle, offset: UInt64) {
        self.size = handle.extract(UInt32.self, offset: offset) ?? 0
        self.width = handle.extract(Int32.self, offset: offset + 4) ?? 0
        self.height = handle.extract(Int32.self, offset: offset + 8) ?? 0
        self.bitCount = handle.extract(UInt16.self, offset: offset + 14) ?? 0
        self.clrUsed = handle.extract(UInt32.self, offset: offset + 32) ?? 0

        self.originDirection = self.height < 0 ? .upperLeft : .bottomLeft
        self.colorFormat = ColorFormat(rawValue: bitCount) ?? .unknown
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func renderBitmap(handle: FileHandle, offset: UInt64) -> NSImage? {
        var offset = offset
        let colorTable = buildColorTable(offset: &offset, handle: handle)

        var pixels: [ColorQuad] = []

        // Handle bitfields later if necessary

        for _ in 0..<Int(height / 2) {
            var pixelRow: [ColorQuad] = []

            for _ in 0..<width {
                switch colorFormat {
                case .indexed1:
                    // Swift has no data type equivelent to a single bit
                    // This will take some bitwise magic
                    break
                case .indexed2:
                    // Swift's smallest data type is 1 byte
                    // Ditto .indexed1
                    break
                case .indexed4:
                    // Swift's smallest data type is 1 byte
                    // Ditto .indexed1
                    break
                case .indexed8:
                    let index = Int(handle.extract(UInt8.self, offset: offset) ?? 0)
                    if index >= colorTable.count {
                        pixelRow.append(ColorQuad(red: 0, green: 0, blue: 0, alpha: 0))
                    } else {
                        pixelRow.append(colorTable[Int(index)])
                    }
                    offset += 1
                case .sampled16:
                    let sample = handle.extract(UInt16.self, offset: offset) ?? 0
                    let red = sample & 0x001F
                    let green = (sample & 0x03E0) >> 5
                    let blue = (sample & 0x7C00) >> 10
                    pixels.append(
                        ColorQuad(
                            red: UInt8(red),
                            green: UInt8(green),
                            blue: UInt8(blue),
                            alpha: 1))
                    offset += 2
                case .sampled24:
                    let blue = handle.extract(UInt8.self, offset: offset) ?? 0
                    offset += 1
                    let green = handle.extract(UInt8.self, offset: offset) ?? 0
                    offset += 1
                    let red = handle.extract(UInt8.self, offset: offset) ?? 0
                    offset += 1
                    pixelRow.append(
                        ColorQuad(
                            red: red,
                            green: green,
                            blue: blue,
                            alpha: 1))
                case .sampled32:
                    let blue = handle.extract(UInt8.self, offset: offset) ?? 0
                    offset += 1
                    let green = handle.extract(UInt8.self, offset: offset) ?? 0
                    offset += 1
                    let red = handle.extract(UInt8.self, offset: offset) ?? 0
                    offset += 1
                    let alpha = handle.extract(UInt8.self, offset: offset) ?? 0
                    offset += 1
                    pixelRow.append(
                        ColorQuad(
                            red: red,
                            green: green,
                            blue: blue,
                            alpha: alpha))
                case .unknown:
                    break
                }
            }

            if originDirection == .upperLeft {
                pixels.append(contentsOf: pixelRow)
            } else {
                pixels.insert(contentsOf: pixelRow, at: 0)
            }
        }

        return constructImage(pixels: pixels)
    }

    func buildColorTable(offset: inout UInt64, handle: FileHandle) -> [ColorQuad] {
        var colorTable: [ColorQuad] = []

        for _ in 0..<clrUsed {
            let blue = handle.extract(UInt8.self, offset: offset) ?? 0
            offset += 1
            let green = handle.extract(UInt8.self, offset: offset) ?? 0
            offset += 1
            let red = handle.extract(UInt8.self, offset: offset) ?? 0
            offset += 2

            colorTable.append(
                ColorQuad(
                    red: red,
                    green: green,
                    blue: blue,
                    alpha: Int(red) + Int(green) + Int(blue) == 0 ? 0 : 255))
        }

        return colorTable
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

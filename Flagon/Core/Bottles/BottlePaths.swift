//
//  BottlePaths.swift
//  Flagon
//
//  This file is part of Flagon.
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

/// File identity shared by bottle routing, platform discovery and explicit pins.
enum BottlePaths {
    static func components(_ url: URL) -> [String] {
        url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    }

    static func identity(_ url: URL) -> String {
        NSString.path(withComponents: components(url))
    }

    static func contains(_ file: URL, in directory: URL) -> Bool {
        file.isFileURL && components(file).starts(with: components(directory))
    }

    static func isRegularFile(_ url: URL) -> Bool {
        // URL resource values may remain cached after an installer removes a file.
        (try? FileManager.default.attributesOfItem(atPath: identity(url))[.type] as? FileAttributeType) == .typeRegular
    }
}

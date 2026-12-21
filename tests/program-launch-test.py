#!/usr/bin/env python3
"""Exercise actual Program launch methods with controlled installers and no Wine/UI."""

import argparse
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile


def method(source, signature):
    start = source.index(signature)
    opening = source.index('{', start)
    depth = 1
    end = opening + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--swiftc', required=True)
    parser.add_argument('--sdk', required=True)
    args = parser.parse_args()
    repo = Path(__file__).resolve().parents[1]
    production = (repo / 'Flagon/Core/Bottles/ProgramLauncher.swift').read_text()
    methods = '\n\n'.join(method(production, signature) for signature in (
        'public func launch() async {',
        'private nonisolated func performLaunch(environment: [String: String]) async {',
    ))
    strings = json.loads((repo / 'Flagon/Resources/Localizable.xcstrings').read_text())['strings']
    with tempfile.TemporaryDirectory(prefix='flagon-program-launch-') as temporary:
        work = Path(temporary)
        app = work / 'Flagon.app'
        binary = app / 'Contents/MacOS/Probe'
        binary.parent.mkdir(parents=True)
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'dev.cyyever.Flagon.ProgramTests',
            'CFBundleExecutable': 'Probe', 'CFBundlePackageType': 'APPL',
            'CFBundleDevelopmentRegion': 'en',
        }))
        for language in strings['menu.platformInstalling']['localizations']:
            localized = {}
            for key in ('menu.platformInstalling', 'launch.startingProgram', 'launch.preparingProgram'):
                localized[key] = strings[key]['localizations'][language]['stringUnit']['value']
            directory = app / 'Contents/Resources' / (language + '.lproj')
            directory.mkdir(parents=True)
            (directory / 'Localizable.strings').write_bytes(plistlib.dumps(localized))
        source = work / 'Probe.swift'
        source.write_text(r'''import Foundation

actor Gate {
    private var opened = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async { if !opened { await withCheckedContinuation { waiter = $0 } } }
    func open() { opened = true; waiter?.resume(); waiter = nil }
}
enum InstallerFailure: LocalizedError {
    case failed
    var errorDescription: String? { "Installer exited with status 37." }
}
struct Rule: Sendable {
    var gate: Gate?
    var fail = false
    var suspendUntilCancelled = false
    var writeClient = false
}
struct Call { let url: URL; let waitForExit: Bool; let environment: [String: String] }
@MainActor enum Events {
    static var calls: [Call] = []
    static var rules: [URL: Rule] = [:]
    static var windowWaits: [URL] = []
    static var errors: [String] = []
    static var errorSnapshots: [(Int, Bool)] = []
    static var runningRefreshes: [URL] = []
    static var epicRunning = false
    static var epicAlerts = 0
    static var epicReaps: [URL] = []
    static var epicWindowWaits: [URL] = []
}
final class Bottle: @unchecked Sendable {
    let url: URL
    var launching = false
    var status = ""
    var initialStatus = ""
    var refreshes = 0
    var installed = false
    var replacements: [URL: URL] = [:]
    private var languages: [URL: ProgramLocale] = [:]
    @MainActor subscript(localeFor executable: URL) -> ProgramLocale {
        get { languages[executable] ?? .auto }
        set { languages[executable] = newValue }
    }
    init(_ url: URL) { self.url = url }
    func resolvedProgramURL(for url: URL) -> URL { replacements[url] ?? url }
    @MainActor func beginLaunching(_ url: URL, status: String, progress: Double) {
        launching = true; initialStatus = status; self.status = status
    }
    @MainActor func updateLaunchingStatus(_ status: String, progress: Double) { self.status = status }
    @MainActor func endLaunching(_ url: URL) { launching = false }
    @MainActor func refreshProgramLibrary() {
        refreshes += 1
        installed = FileManager.default.fileExists(atPath: url.appending(path: "client.exe").path)
    }
}
@MainActor final class Program {
    nonisolated let url: URL
    nonisolated let bottle: Bottle
    init(_ url: URL, _ bottle: Bottle) { self.url = url; self.bottle = bottle }
    @MainActor func waitForLaunchWindow(isSteam: Bool, isEpic: Bool) {
        Events.windowWaits.append(url)
        if isEpic { Events.epicWindowWaits.append(url) }
    }
    @MainActor func showRunError(message: String) {
        Events.errors.append(message)
        Events.errorSnapshots.append((bottle.refreshes, bottle.launching))
    }
    @MainActor func showSteamAlreadyRunningAlert() { preconditionFailure("Unexpected Steam alert") }
    @MainActor func showEpicAlreadyRunningAlert() { Events.epicAlerts += 1 }
}
enum Steam {
    static func isSteamClient(_ url: URL) -> Bool { false }
    static func isSteamRunning() -> Bool { false }
    static func reapSteamProcesses(in bottle: Bottle) async throws {}
}
enum Epic {
    nonisolated(unsafe) static var running = false
    static func isEpicClient(_ url: URL) -> Bool {
        url.lastPathComponent.caseInsensitiveCompare("EpicGamesLauncher.exe") == .orderedSame
    }
    static func isEpicRunning(in bottle: Bottle) -> Bool { running }
    @MainActor static func reapEpicProcesses(in bottle: Bottle) async throws {
        Events.epicReaps.append(bottle.url)
    }
}
enum GogGalaxy {
    static func isGalaxyClient(_ url: URL) -> Bool { false }
    static func isGalaxyRunning(in bottle: Bottle) -> Bool { false }
    static func clearStaleLocks(in bottle: Bottle) {}
}
enum Wine {
    @MainActor static func runProgram(at url: URL, bottle: Bottle,
                                      environment: [String: String], waitForExit: Bool = false) async throws {
        Events.calls.append(Call(url: url, waitForExit: waitForExit, environment: environment))
        let rule = Events.rules[url] ?? Rule()
        if rule.writeClient { try Data("client".utf8).write(to: bottle.url.appending(path: "client.exe")) }
        if rule.suspendUntilCancelled { try await Task.sleep(for: .seconds(30)) }
        await rule.gate?.wait()
        try Task.checkCancellation()
        if rule.fail { throw InstallerFailure.failed }
    }
}
enum WineProcesses {
    @MainActor static func refreshRunningPrograms(in bottles: [Bottle]) async {
        Events.runningRefreshes += bottles.map(\.url)
    }
}

extension Program {
''' + methods + r'''
}

@main struct Probe {
    @MainActor static func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Launch did not reach expected state")
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        func bottle(_ name: String) throws -> Bottle {
            let url = root.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return Bottle(url)
        }
        if CommandLine.arguments[2] == "status" {
            let target = try bottle("localized")
            await Program(target.url.appending(path: "Setup.MSI"), target).launch()
            print(target.status)
            await Program(target.url.appending(path: "EpicGamesLauncher.exe"), target).launch()
            print(target.initialStatus)
            print(target.status)
            return
        }

        let first = try bottle("first"), independent = try bottle("independent")
        let installer = Program(first.url.appending(path: "Installer.MSI"), first)
        let gate = Gate()
        Events.rules[installer.url] = Rule(gate: gate, writeClient: true)
        let installing = Task { await installer.launch() }
        try await waitFor { Events.calls.contains { $0.url == installer.url } }
        precondition(first.launching && first.refreshes == 0 && !first.installed)
        precondition(Events.calls.first?.waitForExit == true && first.status == "Installing Installer...")
        precondition(FileManager.default.fileExists(atPath: first.url.appending(path: "client.exe").path))
        await Program(installer.url, first).launch()
        precondition(Events.calls.filter { $0.url == installer.url }.count == 1)
        let queuedProgram = Program(first.url.appending(path: "queued.exe"), first)
        first[localeFor: queuedProgram.url] = .japanese
        let queued = Task { await queuedProgram.launch() }
        let otherProgram = Program(independent.url.appending(path: "independent.exe"), independent)
        await otherProgram.launch()
        try await Task.sleep(for: .milliseconds(20))
        precondition(!Events.calls.contains { $0.url == queuedProgram.url })
        precondition(Events.calls.contains { $0.url == otherProgram.url && !$0.waitForExit })
        print("PASS MSI waits for installer exit, coalesces duplicates and holds only its bottle slot")
        first[localeFor: queuedProgram.url] = .french
        await gate.open()
        await installing.value
        await queued.value
        precondition(first.refreshes == 1 && first.installed && !first.launching)
        precondition(Events.calls.contains { $0.url == queuedProgram.url && !$0.waitForExit })
        precondition(Events.calls.first { $0.url == queuedProgram.url }?.environment == ["LC_ALL": "ja_JP.UTF-8"])
        precondition(!Events.windowWaits.contains(installer.url) && Events.windowWaits.contains(queuedProgram.url))
        precondition(independent.refreshes == 0 && Events.windowWaits.contains(otherProgram.url))
        precondition(Events.runningRefreshes.contains(first.url))
        print("PASS installer completion refreshes actual installed files; EXE window feedback remains unchanged")

        let partial = try bottle("partial")
        let failing = Program(partial.url.appending(path: "Partial.msi"), partial)
        Events.rules[failing.url] = Rule(fail: true, writeClient: true)
        await failing.launch()
        precondition(partial.refreshes == 1 && partial.installed && !partial.launching)
        precondition(Events.errors == ["Installer exited with status 37."])
        precondition(Events.errorSnapshots.last?.0 == 1 && Events.errorSnapshots.last?.1 == false)
        Events.rules[failing.url] = Rule()
        await failing.launch()
        precondition(partial.refreshes == 2 && Events.calls.filter { $0.url == failing.url }.count == 2)
        print("PASS failed MSI refreshes partial installation before reporting its exit error and permits retry")

        let cancelled = try bottle("cancelled")
        let held = Program(cancelled.url.appending(path: "Held.msi"), cancelled)
        Events.rules[held.url] = Rule(suspendUntilCancelled: true, writeClient: true)
        let holding = Task { await held.launch() }
        try await waitFor { Events.calls.contains { $0.url == held.url } }
        holding.cancel()
        await holding.value
        precondition(cancelled.refreshes == 1 && cancelled.installed && !cancelled.launching)
        precondition(Events.errors.count == 1 && !Events.windowWaits.contains(held.url))
        Events.rules[held.url] = Rule()
        await held.launch()
        precondition(cancelled.refreshes == 2 && Events.calls.filter { $0.url == held.url }.count == 2)
        print("PASS cancellation refreshes the current snapshot, clears feedback and releases the slot without an alert")

        let ordinary = try bottle("ordinary")
        let failingEXE = Program(ordinary.url.appending(path: "Failure.exe"), ordinary)
        Events.rules[failingEXE.url] = Rule(fail: true)
        await failingEXE.launch()
        precondition(ordinary.refreshes == 0 && !ordinary.launching && Events.errors.count == 2)
        precondition(Events.calls.last?.waitForExit == false)
        let cancelledEXE = Program(ordinary.url.appending(path: "Cancelled.exe"), ordinary)
        Events.rules[cancelledEXE.url] = Rule(suspendUntilCancelled: true)
        let cancellingEXE = Task { await cancelledEXE.launch() }
        try await waitFor { Events.calls.contains { $0.url == cancelledEXE.url } }
        cancellingEXE.cancel()
        await cancellingEXE.value
        precondition(ordinary.refreshes == 0 && !ordinary.launching && Events.errors.count == 3)
        print("PASS ordinary EXE errors and cancellation retain their existing feedback without rescanning the library")

        let epicBottle = try bottle("epic")
        let epic = Program(epicBottle.url.appending(path: "EpicGamesLauncher.exe"), epicBottle)
        Epic.running = true
        await epic.launch()
        precondition(Events.epicAlerts == 1 && !Events.calls.contains { $0.url == epic.url } && Events.epicReaps.isEmpty)
        Epic.running = false
        await epic.launch()
        precondition(Events.epicReaps == [epicBottle.url])
        precondition(Events.calls.contains { $0.url == epic.url && !$0.waitForExit })
        precondition(Events.epicWindowWaits == [epic.url])
        print("PASS Epic launch guard blocks duplicate instance, reaps stale helpers, and waits for Epic window")

        let staleEpic = epicBottle.url.appending(path: "Program Files/Epic Games/Launcher/Portal/Binaries/Win64/EpicGamesLauncher.exe")
        let currentEpic = epicBottle.url.appending(path: "drive_c/users/steamuser/AppData/Local/Epic Games/Launcher/EpicGamesLauncher.exe")
        epicBottle.replacements[staleEpic] = currentEpic
        await Program(staleEpic, epicBottle).launch()
        precondition(Events.calls.contains { $0.url == currentEpic && !$0.waitForExit })
        precondition(epicBottle.refreshes == 1)
        print("PASS stale Epic launch card resolves to the currently installed client and refreshes the library")
    }
}
''')
        subprocess.run([
            args.swiftc, '-swift-version', '6', '-sdk', args.sdk,
            '-module-cache-path', str(work / 'module-cache'), '-o', str(binary),
            str(repo / 'Flagon/Core/Bottles/ProgramLocale.swift'),
            str(repo / 'Flagon/Core/Wine/ProgramLaunchCoordinator.swift'), str(source),
        ], check=True)
        fixtures = work / 'fixtures'
        fixtures.mkdir()
        subprocess.run([str(binary), str(fixtures), 'behavior', '-AppleLanguages', '(en)'],
                       check=True, timeout=15)
        for language in strings['launch.preparingProgram']['localizations']:
            actual = subprocess.check_output([
                str(binary), str(fixtures), 'status', '-AppleLanguages', '(' + language + ')',
            ], text=True, timeout=5).splitlines()
            expected = [
                strings[key]['localizations'][language]['stringUnit']['value'].replace('%@', name)
                for key, name in [('menu.platformInstalling', 'Setup'), ('launch.preparingProgram', 'Epic Games'),
                                  ('launch.startingProgram', 'Epic Games')]
            ]
            assert actual == expected, (language, actual, expected)
        print('PASS MSI and Epic launch statuses use the compiled catalog in all supported languages')


if __name__ == '__main__':
    main()

// SPDX-License-Identifier: GPL-2.0-or-later
//
// Filakismenos.app: checks the Mac and the player's own game dump, builds the game with the bundled
// ps4-recomp and starts it. Everything it makes is in ~/Library/Application Support/Filakismenos.
// The game folder is only read. Built by scripts/make-dmg.sh, checks tested by app/test.swift.

import Metal
import SwiftUI

let titleID = "CUSA03627"
let appVersion = "01.00"
let neededGB = 6
let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Filakismenos")
let builtGame = support.appending(path: "build/eboot.app/Contents/MacOS/eboot")
let buildLog = support.appending(path: "build.log")
let gameLog = support.appending(path: "game.log")

// MARK: The game folder

func number(_ d: [UInt8], _ at: Int, _ size: Int) -> Int? {
    guard at >= 0, at + size <= d.count else { return nil }
    return (0..<size).reduce(0) { $0 | Int(d[at + $1]) << (8 * $1) }
}

/// The text values of a param.sfo, or nil if it is none.
func sfoValues(_ d: [UInt8]) -> [String: String]? {
    guard d.starts(with: [0, 0x50, 0x53, 0x46]), let keys = number(d, 8, 4), let data = number(d, 12, 4), let count = number(d, 16, 4)
    else { return nil }
    func text(_ at: Int) -> String { at < d.count ? String(decoding: d[at...].prefix { $0 != 0 }, as: UTF8.self) : "" }
    var values: [String: String] = [:]
    for i in 0..<count {
        guard let key = number(d, 20 + 16 * i, 2), let format = number(d, 22 + 16 * i, 2), let value = number(d, 32 + 16 * i, 4) else { return nil }
        if format == 0x0204 { values[text(keys + key)] = text(data + value) }
    }
    return values
}

/// Why a console executable or library cannot be used, or nil if it can.
func executableProblem(_ file: URL) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: file), let head = try? handle.read(upToCount: 1 << 16) else {
        return "\(file.lastPathComponent) cannot be read."
    }
    let d = [UInt8](head)
    if d.starts(with: [0x7F, 0x45, 0x4C, 0x46]) { return nil }
    guard d.starts(with: [0x4F, 0x15, 0x3D, 0x1D]), let count = number(d, 0x18, 2) else {
        return "\(file.lastPathComponent) is not an executable of the console."
    }
    // bit 1 of a segment's properties: encrypted
    let encrypted = (0..<count).contains { (number(d, 0x20 + 32 * $0, 1) ?? 0) & 2 != 0 }
    return encrypted ? "\(file.lastPathComponent) is encrypted. A decrypted dump of your own copy is needed." : nil
}

/// Why a folder is not the game this app works with, or nil if it is.
func gameProblem(_ folder: URL) -> String? {
    let sfo = folder.appending(path: "sce_sys/param.sfo"), eboot = folder.appending(path: "eboot.bin")
    guard FileManager.default.fileExists(atPath: sfo.path) else {
        return "There is no sce_sys/param.sfo here. Choose the folder that contains eboot.bin and sce_sys."
    }
    guard let data = try? Data(contentsOf: sfo), let values = sfoValues([UInt8](data)), let id = values["TITLE_ID"] else {
        return "sce_sys/param.sfo cannot be read. The dump is damaged or incomplete."
    }
    guard id == titleID else { return "This is \(id). The app works only with The Last Guardian, \(titleID)." }
    guard values["APP_VER"] == appVersion else {
        return "This is version \(values["APP_VER"] ?? "unknown"). The app works only with version \(appVersion), without a game update."
    }
    guard FileManager.default.fileExists(atPath: eboot.path) else { return "eboot.bin is missing in this folder." }
    return executableProblem(eboot)
}

struct Found {
    var game, module: URL?
    var package = false
}

/// Looks for the game and the sound library in what the player picked: the files themselves, a folder around them or a disk.
/// If no game fits, it is the first one that does not, for the reason.
func find(in picked: [URL]) -> Found {
    let files = FileManager.default, keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey]
    var found = Found(), other: URL?, level = picked
    for _ in 0...5 where found.game == nil || found.module == nil {
        for item in level {
            if item.lastPathComponent == "libSceNgs2.sprx" { found.module = found.module ?? item }
            if item.pathExtension.lowercased() == "pkg" { found.package = true }
            if files.fileExists(atPath: item.appending(path: "sce_sys/param.sfo").path) {
                if gameProblem(item) == nil { found.game = found.game ?? item } else { other = other ?? item }
            }
        }
        level = level.filter { (try? $0.resourceValues(forKeys: Set(keys))).map { $0.isDirectory == true && $0.isPackage != true } ?? false }
            .flatMap { (try? files.contentsOfDirectory(at: $0, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)) ?? [] }
    }
    found.game = found.game ?? other
    return found
}

// MARK: The Mac

struct Check: Identifiable {
    let id: String
    let ok: Bool
    var hint = ""
    var command: String?
}

let installTools = "xcode-select --install"

/// Only the tools of macOS and Apple: ninja is in the app.
var toolEnvironment: [String: String] {
    ProcessInfo.processInfo.environment.merging(["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]) { $1 }
}

func run(_ tool: String, _ arguments: [String]) -> (ok: Bool, output: String) {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(filePath: tool)
    p.arguments = arguments
    p.environment = toolEnvironment
    p.standardOutput = pipe
    p.standardError = pipe
    guard (try? p.run()) != nil else { return (false, "") }
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return (p.terminationStatus == 0, output.trimmingCharacters(in: .whitespacesAndNewlines))
}

func compilerCheck() -> Check {
    let name = "Xcode command line tools 26 or later"
    guard run("/usr/bin/xcode-select", ["-p"]).ok else {
        return Check(id: name, ok: false, hint: "Not installed. They are free, from Apple, and take more than 1 GB. This window goes on by itself when they are there.", command: installTools)
    }
    let sdk = run("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-version"])
    guard sdk.ok, let major = Int(sdk.output.prefix { $0 != "." }) else {
        return Check(id: name, ok: false, hint: String(sdk.output.prefix(300)), command: "sudo xcodebuild -license")
    }
    return Check(id: name, ok: major >= 26, hint: "Too old (SDK \(sdk.output)). Update them in System Settings, General, Software Update.")
}

func macChecks() -> [Check] {
    let free = (try? URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
    return [
        Check(id: "Apple Silicon, macOS 26 or later, Metal 4", ok: MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) ?? false,
              hint: "The graphics chip of this Mac does not support Metal 4."),
        compilerCheck(),
        Check(id: "\(neededGB) GB of free disk space", ok: free >= Int64(neededGB) * 1_000_000_000, hint: "\(free / 1_000_000_000) GB are free."),
    ]
}

// MARK: Build and play

func buildArguments(game: URL, module: URL?, resources: URL) -> [String] {
    var a = ["build", game.path, "-o", support.appending(path: "build").path, "--json",
             "--patches", resources.appending(path: "CUSA03627-01.00.xml").path, "--patch", "PAUSE in busy-wait loops"]
    if let module { a += ["--system-module", module.path] }
    // A profile of the renderer's hot paths; only a compiler at least as new as the one that wrote it reads it.
    let profile = resources.appending(path: "render.profdata").path
    if run("/usr/bin/xcrun", ["llvm-profdata", "show", profile]).ok { a += ["--profile", profile] }
    return a
}

func playEnvironment(game: URL) -> [String: String] {
    ProcessInfo.processInfo.environment.merging([
        "PS4_APP_DIR": game.path,
        "PS4RECOMP_CACHE_DIR": support.appending(path: "cache").path,
        "PS4RECOMP_DATA_DIR": support.appending(path: "data").path,
        "PS4_SAVEDATA_DIR": support.appending(path: "data/saves").path,
        "PS4_PRO": "1", "PS4_UPSCALE": "off", "PS4_FPS_CAP": "30",
        "PS4_GNM_METAL": "4", "PS4_GNM_CP_THREAD": "1", "PS4_GNM_METAL_THREAD": "1",
        "PS4_GNM_NO_ASYNC_SNAPSHOT": "1", // with the snapshots on, the picture goes black at some camera angles
        "PS4_SPIN_SLEEP_NS": "50000", "PS4_EFFICIENCY_THREADS": "workerThread", "PS4_EFFICIENCY_LATE": "1",
        "PS4_NGS2_REVERB": "1",
    ]) { $1 }
}

/// One line of ps4-recomp --json.
struct Event: Decodable {
    let event: String
    var stage, code, message: String?
    var done, total: Double?
}

@MainActor @Observable final class Model {
    var checks: [Check] = []
    var game = UserDefaults.standard.url(forKey: "game") { didSet { UserDefaults.standard.set(game, forKey: "game") } }
    var module = UserDefaults.standard.url(forKey: "module") { didSet { UserDefaults.standard.set(module, forKey: "module") } }
    var built = UserDefaults.standard.string(forKey: "built") { didSet { UserDefaults.standard.set(built, forKey: "built") } }
    var status = ""
    var failed = false
    var progress: Double?
    var builder: Process?
    var player: Process?

    var gameError: String? { game.flatMap(gameProblem) }
    var moduleError: String? { module.flatMap(executableProblem) }
    var gameFits: Bool { game != nil && gameError == nil }
    var macFits: Bool { !checks.isEmpty && checks.allSatisfy(\.ok) }
    /// What a finished game is made of: with another app version, game or sound library it is built again.
    var recipe: String { "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "") \(game?.path ?? "") \(module?.path ?? "")" }
    var ready: Bool { built == recipe && FileManager.default.fileExists(atPath: builtGame.path) }
    var canStart: Bool { gameFits && builder == nil && player == nil && (ready || macFits && moduleError == nil) }

    func check() async {
        checks = await Task.detached { macChecks() }.value
    }

    func add(_ picked: [URL]) async {
        guard builder == nil, player == nil else { return }
        failed = false
        status = "Looking for the game"
        let found = await Task.detached { find(in: picked) }.value
        game = found.game ?? game
        module = found.module ?? module
        failed = found.game == nil && found.module == nil
        status = !failed ? "" : found.package
            ? "This is a package (.pkg). Its content is encrypted, and this app does not open packages. It needs the folder with the decrypted dump of your own copy."
            : "The game is not in there. Choose the folder that contains eboot.bin and sce_sys, or one around it."
    }

    func start() async {
        if !ready { await build() }
        if ready { await play() }
    }

    func log(_ url: URL) throws -> FileHandle {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return try FileHandle(forWritingTo: url)
    }

    func build() async {
        guard let game, let resources = Bundle.main.resourceURL else { return }
        let p = Process(), out = Pipe(), recipe = recipe
        builder = p
        built = nil
        failed = false
        status = "Starting"
        var error: String?, done = false
        do {
            let module = module
            p.executableURL = resources.appending(path: "ps4-recomp")
            p.arguments = await Task.detached { buildArguments(game: game, module: module, resources: resources) }.value
            p.environment = toolEnvironment
            p.standardOutput = out
            let log = try log(buildLog)
            p.standardError = log
            p.currentDirectoryURL = support
            try log.write(contentsOf: Data("ps4-recomp \(p.arguments!.joined(separator: " "))\n".utf8))
            try p.run()
            for try await line in out.fileHandleForReading.bytes.lines {
                guard let e = try? JSONDecoder().decode(Event.self, from: Data(line.utf8)) else { continue }
                switch e.event {
                case "progress" where e.stage == "compile":
                    progress = (e.done ?? 0) / max(e.total ?? 1, 1)
                    status = "Compiling, \(Int(e.done ?? 0)) of \(Int(e.total ?? 0)) files"
                case "progress": status = "Translating the game: \(e.message ?? "")"
                case "error" where e.code == "cancelled": error = "cancelled"
                case "error": error = e.message
                case "done": done = true
                default: break
                }
            }
            await Task.detached { p.waitUntilExit() }.value
        } catch let e { error = e.localizedDescription }
        builder = nil
        progress = nil
        built = done ? recipe : nil
        failed = !done
        status = done ? "The game is ready." : "Not built: \((error ?? "ps4-recomp ended without a result").prefix(400))"
    }

    func cancel() { builder?.interrupt() }

    func play() async {
        guard let game else { return }
        let p = Process()
        player = p
        failed = false
        status = "The game is running."
        do {
            let log = try log(gameLog)
            p.executableURL = builtGame
            p.environment = playEnvironment(game: game)
            p.standardOutput = log
            p.standardError = log
            p.currentDirectoryURL = support
            try p.run()
            await Task.detached { p.waitUntilExit() }.value
            failed = p.terminationStatus != 0
            status = failed ? "The game ended with an error. See the game log." : ""
        } catch {
            failed = true
            status = error.localizedDescription
        }
        player = nil
    }
}

// MARK: Window

struct ContentView: View {
    @State var model: Model

    var body: some View {
        Form {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        if let game = model.game { mark(model.gameFits, game.path) } else { Text("Drop your game folder here").font(.title2) }
                        if let error = model.gameError { Text(error).foregroundStyle(.red) }
                    }
                    Spacer()
                    Button("Choose…") { choose() }.disabled(model.builder != nil || model.player != nil)
                }
                if let module = model.module {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            mark(model.moduleError == nil, module.path)
                            if let error = model.moduleError { Text(error).foregroundStyle(.red) }
                        }
                        Spacer()
                        Button("Go On Without It") { model.module = nil }.disabled(model.builder != nil || model.player != nil)
                    }
                } else if model.game != nil {
                    Text("Without the sound library libSceNgs2.sprx of your own console a built-in replacement mixes the sound, and part of the sound is missing. You can drop the file here.")
                        .foregroundStyle(.secondary)
                }
            } header: { Text("Your game") } footer: {
                Text("The decrypted dump of your own copy of The Last Guardian, \(titleID), version \(appVersion). A folder around it or a whole disk will do: the app finds the game in it, and libSceNgs2.sprx. The files are only read and have to stay where they are.")
            }
            Section("Your Mac") {
                if model.macFits { mark(true, "Everything the app needs is there.") }
                ForEach(model.checks.filter { !$0.ok }) { c in
                    VStack(alignment: .leading, spacing: 4) {
                        mark(false, c.id)
                        Text(c.hint).foregroundStyle(.secondary)
                        if c.command == installTools {
                            Button("Install…") { Task.detached { run("/usr/bin/xcode-select", ["--install"]) } }
                        } else if let command = c.command {
                            HStack {
                                Text(command).font(.body.monospaced()).textSelection(.enabled)
                                Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(command, forType: .string) }
                            }
                        }
                    }
                }
            }
            Section {
                HStack {
                    if model.builder == nil {
                        Button(model.ready ? "Play" : "Set Up and Play") { Task { await model.start() } }
                            .buttonStyle(.borderedProminent).disabled(!model.canStart)
                    } else {
                        Button("Cancel") { model.cancel() }
                    }
                    Spacer()
                    Button("Show Files and Logs") { NSWorkspace.shared.open(support) }.disabled(!FileManager.default.fileExists(atPath: support.path))
                }
                if model.builder != nil { ProgressView(value: model.progress) }
                if !model.status.isEmpty { Text(model.status).foregroundStyle(model.failed ? .red : .primary).textSelection(.enabled) }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("The first time, the app builds the game. That takes some minutes, then the game starts. In the first minutes of play, and in every new place, the picture stutters while shaders are compiled for the first time.")
                    Text("The finished game contains the game's code. It is for your own use: do not share it.").bold()
                    Text("Not affiliated with, endorsed by or supported by Sony Interactive Entertainment. Free software under the GNU GPL; source, licences and version are in the app's Resources folder.")
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 620, height: 640)
        .dropDestination(for: URL.self) { picked, _ in
            Task { await model.add(picked) }
            return true
        }
    }

    func mark(_ ok: Bool, _ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(ok ? .green : .red) }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { Task { await model.add(panel.urls) } }
    }
}

#if !TEST
@main struct FilakismenosApp: App {
    @State var model = Model()

    var body: some Scene {
        Window("Filakismenos", id: "main") {
            ContentView(model: model)
                .task {
                    repeat {
                        await model.check()
                        try? await Task.sleep(for: .seconds(5))
                    } while !model.macFits && !Task.isCancelled
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    // ps4-recomp stops its compilers before it ends
                    if let builder = model.builder, builder.isRunning {
                        builder.interrupt()
                        builder.waitUntilExit()
                    }
                }
        }
        .windowResizability(.contentSize)
    }
}
#endif

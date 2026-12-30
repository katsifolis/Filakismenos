// SPDX-License-Identifier: GPL-2.0-or-later
//
// Filakismenos.app: checks the Mac and the player's own game dump, builds the game with the bundled
// ps4-recomp and starts it. Everything it makes is in ~/Library/Application Support/Filakismenos.
// The game folder is only read. Built by scripts/make-dmg.sh, checks tested by app/test.swift.

import Combine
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
    guard at >= 0, at <= d.count - size else { return nil }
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

/// The archives of the game and their sizes in bytes. Every console installs all of them.
let archives = ["trico_boot": 2_903_783_755, "trico_001": 6_216_761_600, "trico_002": 5_743_801_247, "trico_003": 7_238_353_034,
                "trico_enu": 296_510_720, "trico_esl": 286_613_248, "trico_frc": 288_351_232, "trico_ptb": 288_843_008]
let askedForRights = "If macOS asked and the answer was no, allow it in System Settings, Privacy & Security, Files & Folders."

/// Why a console executable or library cannot be used, or nil if it can.
func executableProblem(_ file: URL) -> String? {
    guard FileManager.default.fileExists(atPath: file.path) else { return "\(file.lastPathComponent) is not there now. Connect its disk, or choose it again." }
    guard let handle = try? FileHandle(forReadingFrom: file), let head = try? handle.read(upToCount: 1 << 16) else {
        return "\(file.lastPathComponent) cannot be read."
    }
    let d = [UInt8](head), size = (try? handle.seekToEnd()) ?? 0
    // ps4-recomp takes a file that ends too early without a word
    func cutOff(_ segments: [(at: Int, size: Int)]) -> String? {
        segments.contains { $0.at &+ $0.size > size } ? "\(file.lastPathComponent) is cut off. The dump is incomplete: copy it again." : nil
    }
    if d.starts(with: [0x7F, 0x45, 0x4C, 0x46]) {
        let table = number(d, 0x20, 8) ?? 0
        return cutOff((0..<(number(d, 0x38, 2) ?? 0)).map { table &+ 56 * $0 }
            .filter { [1, 0x61000000, 0x61000010].contains(number(d, $0, 4)) } // code and data, linking data
            .map { (number(d, $0 &+ 8, 8) ?? 0, number(d, $0 &+ 32, 8) ?? 0) })
    }
    guard d.starts(with: [0x4F, 0x15, 0x3D, 0x1D]), let count = number(d, 0x18, 2) else {
        return "\(file.lastPathComponent) is not an executable of the console."
    }
    // bit 1 of a segment's properties: encrypted
    let encrypted = (0..<count).contains { (number(d, 0x20 + 32 * $0, 1) ?? 0) & 2 != 0 }
    if encrypted { return "\(file.lastPathComponent) is encrypted. A decrypted dump of your own copy is needed." }
    return cutOff((0..<count).map { (number(d, 0x28 + 32 * $0, 8) ?? 0, number(d, 0x30 + 32 * $0, 8) ?? 0) })
}

/// Why a folder is not the game this app works with, or nil if it is.
func gameProblem(_ folder: URL) -> String? {
    let sfo = folder.appending(path: "sce_sys/param.sfo"), eboot = folder.appending(path: "eboot.bin")
    guard FileManager.default.fileExists(atPath: folder.path) else { return "This folder is not there now. Connect its disk, or choose the folder again." }
    let data: Data
    do {
        _ = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        guard FileManager.default.fileExists(atPath: sfo.path) else {
            return "There is no sce_sys/param.sfo here. Choose the folder that contains eboot.bin and sce_sys."
        }
        data = try Data(contentsOf: sfo)
    } catch { return "The app may not read this folder. \(askedForRights)" }
    guard let values = sfoValues([UInt8](data)), let id = values["TITLE_ID"] else {
        return "sce_sys/param.sfo cannot be read. The dump is damaged or incomplete."
    }
    guard id == titleID else { return "This is \(id). The app works only with The Last Guardian, \(titleID)." }
    guard values["APP_VER"] == appVersion else {
        return "This is version \(values["APP_VER"] ?? "unknown"). The app works only with version \(appVersion), without a game update."
    }
    guard FileManager.default.fileExists(atPath: eboot.path) else { return "eboot.bin is missing in this folder." }
    if let problem = executableProblem(eboot) { return problem }
    for (name, size) in archives.sorted(by: { $0.key < $1.key }) {
        let there = (try? FileHandle(forReadingFrom: folder.appending(path: "\(name).psarc")).seekToEnd()) ?? 0
        if there < size { return "\(name).psarc is \(there == 0 ? "missing" : "cut off"). The dump is incomplete: copy it again." }
    }
    for name in ["libc.prx", "libSceFios2.prx"] {
        let module = folder.appending(path: "sce_module/\(name)")
        guard FileManager.default.fileExists(atPath: module.path) else { return "sce_module/\(name) is missing. The dump is incomplete: copy it again." }
        if let problem = executableProblem(module) { return problem }
    }
    return nil
}

func isOurGame(_ folder: URL) -> Bool {
    (try? Data(contentsOf: folder.appending(path: "sce_sys/param.sfo"))).flatMap { sfoValues([UInt8]($0)) }?["TITLE_ID"] == titleID
}

/// A package of the console, not an installer of the Mac.
func isPackage(_ file: URL) -> Bool {
    file.pathExtension.lowercased() == "pkg" && (try? FileHandle(forReadingFrom: file).read(upToCount: 4)) == Data([0x7F, 0x43, 0x4E, 0x54])
}

struct Found {
    var game, module: URL?
    var package = false
    var unreadable: URL?
}

/// Looks for the game and the sound library in what the player picked: the files themselves, a folder around them or a disk.
/// If none fits, it is one that does not, for the reason: The Last Guardian before another game.
func find(in picked: [URL]) -> Found {
    let files = FileManager.default, keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey]
    var found = Found(), otherGame: URL?, otherModule: URL?, level = picked
    for _ in 0...5 where found.game == nil || found.module == nil {
        for item in level where !Task.isCancelled {
            if item.lastPathComponent == "libSceNgs2.sprx" {
                if executableProblem(item) == nil { found.module = found.module ?? item } else { otherModule = otherModule ?? item }
            }
            if isPackage(item) { found.package = true }
            if files.fileExists(atPath: item.appending(path: "sce_sys/param.sfo").path) {
                if gameProblem(item) == nil { found.game = found.game ?? item }
                else if otherGame == nil || isOurGame(item) && !isOurGame(otherGame!) { otherGame = item }
            }
        }
        level = level.filter { (try? $0.resourceValues(forKeys: Set(keys))).map { $0.isDirectory == true && $0.isPackage != true } ?? false }
            .flatMap { folder in
                guard !Task.isCancelled else { return [URL]() }
                do {
                    return try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: .skipsHiddenFiles).sorted { $0.path < $1.path }
                } catch {
                    found.unreadable = found.unreadable ?? folder
                    return []
                }
            }
    }
    found.game = found.game ?? otherGame
    found.module = found.module ?? otherModule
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
let toolsMissing = "Not installed. They are free, from Apple, and take more than 1 GB. This window goes on by itself when they are there."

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

/// What helps when the tools are there but do not work. elsewhere: there are others that macOS does not use.
func brokenTools(_ message: String, elsewhere: Bool) -> (hint: String, command: String) {
    if message.contains("license") {
        return ("Apple's licence for them is not accepted yet. Open Terminal, paste this line and press Return:", "sudo xcodebuild -license")
    }
    if elsewhere {
        return ("macOS looks for them in the wrong place. Open Terminal, paste this line and press Return:", "sudo xcode-select --reset")
    }
    return ("They are damaged or only half installed. If Apple's window says that they are already there, delete the folder /Library/Developer/CommandLineTools and click Install… again. (\(message.prefix(200)))", installTools)
}

func compilerCheck() -> Check {
    let name = "Xcode command line tools 26 or later"
    let selected = run("/usr/bin/xcode-select", ["-p"])
    guard selected.ok else {
        return Check(id: name, ok: false, hint: toolsMissing, command: installTools)
    }
    let sdk = run("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-version"])
    let clang = run("/usr/bin/xcrun", ["--find", "clang"])
    guard sdk.ok, clang.ok, let major = Int(sdk.output.prefix { $0 != "." }) else {
        let spare = "/Library/Developer/CommandLineTools"
        let (hint, command) = brokenTools(clang.ok ? sdk.output : clang.output,
                                          elsewhere: selected.output != spare && FileManager.default.fileExists(atPath: "\(spare)/usr/bin/clang"))
        return Check(id: name, ok: false, hint: hint, command: command)
    }
    return Check(id: name, ok: major >= 26, hint: "Too old (SDK \(sdk.output)). Update them in System Settings, General, Software Update.")
}

func macChecks() -> [Check] {
    let free = (try? URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
    // building again writes over the files of the last build, about 1.2 GB
    let needed = FileManager.default.fileExists(atPath: builtGame.path) ? 2 : neededGB
    return [
        Check(id: "Apple Silicon, macOS 26 or later, Metal 4", ok: MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) ?? false,
              hint: "The graphics chip of this Mac does not support Metal 4."),
        compilerCheck(),
        Check(id: "\(needed) GB of free disk space", ok: free >= Int64(needed) * 1_000_000_000, hint: "\(free / 1_000_000_000) GB are free."),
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

struct Problem: LocalizedError { let errorDescription: String? }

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
    var search: Task<Found, Never>?
    var cancelled = false
    var looks = 0 // the files may have changed: look at them again

    var gameError: String? { _ = looks; return game.flatMap(gameProblem) }
    var moduleError: String? { module.flatMap(executableProblem) }
    var gameFits: Bool { game != nil && gameError == nil }
    var macFits: Bool { !checks.isEmpty && checks.allSatisfy(\.ok) }
    /// What a finished game is made of: with another app version, game or sound library it is built again.
    var recipe: String { "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "") \(game?.path ?? "") \(module?.path ?? "")" }
    var ready: Bool { built == recipe && FileManager.default.fileExists(atPath: builtGame.path) }
    var idle: Bool { search == nil && builder == nil && player == nil }
    var canBuild: Bool { idle && gameFits && macFits && moduleError == nil }
    var canStart: Bool { canBuild || idle && gameFits && ready }

    func check() async {
        checks = await Task.detached { macChecks() }.value
    }

    func add(_ picked: [URL]) async {
        guard idle else { return }
        cancelled = false
        failed = false
        status = "Looking for the game"
        let task = Task.detached { find(in: picked) }
        search = task
        let found = await task.value
        search = nil
        status = ""
        if cancelled { return }
        // What fits stays, unless something else that fits comes.
        var refused: [String] = []
        if let new = found.game {
            if let problem = gameProblem(new), gameFits { refused.append("“\(new.lastPathComponent)” was not taken. \(problem)") } else { game = new }
        }
        if let new = found.module {
            if let problem = executableProblem(new), module != nil, moduleError == nil { refused.append("The new sound library was not taken. \(problem)") } else { module = new }
        }
        if found.game == nil && found.module == nil {
            refused.append(found.package
                ? "This is a package (.pkg). Its content is encrypted, and this app does not open packages. It needs the folder with the decrypted dump of your own copy."
                : "The game is not in there. Choose the folder that contains eboot.bin and sce_sys, or one around it.")
            if let folder = found.unreadable { refused.append("The app may not read \(folder.path). \(askedForRights)") }
        }
        failed = !refused.isEmpty
        status = refused.joined(separator: " ")
    }

    func start(again: Bool = false) async {
        looks += 1
        guard again ? canBuild : canStart else { return }
        // The game goes on when the app quits.
        guard !NSWorkspace.shared.runningApplications.contains(where: { $0.executableURL?.resolvingSymlinksInPath() == builtGame.resolvingSymlinksInPath() }) else {
            failed = true
            status = "The game is already running."
            return
        }
        cancelled = false
        if again || !ready { await build() }
        if ready, gameFits, !cancelled { await play() }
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
            // Without ninja there is no fast build of the game.
            let ninja = resources.appending(path: "bin/ninja").path
            let ninjaStarts = await Task.detached { run(ninja, ["--version"]).ok }.value
            guard ninjaStarts else {
                throw Problem(errorDescription: "A part of the app (ninja) is missing or does not start. Drag the app from the disk image to Applications again.")
            }
            p.executableURL = resources.appending(path: "ps4-recomp")
            p.arguments = await Task.detached { buildArguments(game: game, module: module, resources: resources) }.value
            p.environment = toolEnvironment
            p.standardOutput = out
            let log = try log(buildLog)
            p.standardError = log
            p.currentDirectoryURL = support
            try log.write(contentsOf: Data("ps4-recomp \(p.arguments!.joined(separator: " "))\n".utf8))
            // ps4-recomp would go on with the libraries of the app version before
            try? FileManager.default.removeItem(at: support.appending(path: "build/3rdparty"))
            if cancelled { throw CancellationError() }
            try p.run()
            for try await line in out.fileHandleForReading.bytes.lines {
                guard let e = try? JSONDecoder().decode(Event.self, from: Data(line.utf8)) else { continue }
                switch e.event {
                case "progress" where e.stage == "compile":
                    progress = (e.done ?? 0) / max(e.total ?? 1, 1)
                    status = "Building the game, \(Int(e.done ?? 0)) of \(Int(e.total ?? 0)) files"
                case "progress": status = "Translating the game"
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
        failed = !done && !cancelled
        status = done ? "The game is ready." : cancelled ? "Cancelled." : "Not built: \((error ?? "ps4-recomp ended without a result").prefix(400))"
    }

    func cancel() {
        cancelled = true
        search?.cancel()
        if let builder, builder.isRunning { builder.interrupt() } // before it runs, build() sees it itself
    }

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
                    Button("Choose…") { choose() }.disabled(!model.idle)
                }
                if let module = model.module {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            mark(model.moduleError == nil, module.path)
                            if let error = model.moduleError { Text(error).foregroundStyle(.red) }
                        }
                        Spacer()
                        Button("Go On Without It") { model.module = nil }.disabled(!model.idle)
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
                    Button(model.ready ? "Play" : "Set Up and Play") { Task { await model.start() } }
                        .buttonStyle(.borderedProminent).disabled(!model.canStart)
                    Spacer()
                    if model.ready { Button("Build Again") { Task { await model.start(again: true) } }.disabled(!model.canBuild) }
                    Button("Show Files and Logs") { NSWorkspace.shared.open(support) }.disabled(!FileManager.default.fileExists(atPath: support.path))
                }
                if model.search != nil || model.builder != nil {
                    HStack {
                        ProgressView(value: model.progress).progressViewStyle(.linear)
                        Button("Cancel") { model.cancel() }
                    }
                }
                if !model.status.isEmpty { Text(model.status).foregroundStyle(model.failed ? .red : .primary).textSelection(.enabled) }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("The first time, the app builds the game. That takes some minutes, then the game starts. In the first minutes of play, and the first time in every new place, the picture stutters.")
                    Text("The finished game contains the game's code. It is for your own use: do not share it.").bold()
                    Text("Not affiliated with, endorsed by or supported by Sony Interactive Entertainment. Free software under the GNU GPL; source, licences and version are in the app's Resources folder.")
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 620, height: 640)
        .onReceive(filesMayHaveChanged) { _ in model.looks += 1 }
        .dropDestination(for: URL.self) { picked, _ in
            Task { await model.add(picked) }
            return true
        }
    }

    /// A disk came or went, or the player comes back from the Finder.
    let filesMayHaveChanged = Publishers.Merge3(
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification),
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification),
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))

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
                        if model.player == nil { await model.check() }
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

// SPDX-License-Identifier: GPL-2.0-or-later
//
// Tests of the app with made-up folders and a stand-in for ps4-recomp:
//   swiftc -D TEST -target arm64-apple-macos26.0 app/Filakismenos.swift app/test.swift -o test && ./test
// With a game folder, and optionally a libSceNgs2.sprx, it builds the game as the app does; it has to
// be inside a copy of the app then (Contents/MacOS), for its Resources.
// With --pictures <folder> it draws the window in its states into files there, light and dark.

import SwiftUI

func u16(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8 & 255)] }
func u32(_ v: Int) -> [UInt8] { u16(v & 0xFFFF) + u16(v >> 16) }

func makeSFO(_ values: [(String, String)]) -> [UInt8] {
    var keys: [UInt8] = [], data: [UInt8] = [], index: [UInt8] = []
    for (k, v) in values {
        index += u16(keys.count) + u16(0x0204) + u32(v.utf8.count + 1) + u32(v.utf8.count + 1) + u32(data.count)
        keys += Array(k.utf8) + [0]
        data += Array(v.utf8) + [0]
    }
    let keysAt = 20 + index.count
    return [0, 0x50, 0x53, 0x46] + u32(0x101) + u32(keysAt) + u32(keysAt + keys.count) + u32(values.count) + index + keys + data
}

func zeros(_ count: Int) -> [UInt8] { [UInt8](repeating: 0, count: count) }

/// Two segments; the second one is at 200 and has 100 bytes.
func makeSELF(properties: Int) -> [UInt8] {
    [0x4F, 0x15, 0x3D, 0x1D] + zeros(0x14) + u16(2) + zeros(6) + u32(0x110004) + zeros(28)
        + u32(properties) + zeros(4) + u32(200) + zeros(4) + u32(100) + zeros(12) + zeros(204)
}

/// One segment of the type, at 200 with 100 bytes.
func makeELF(type: Int) -> [UInt8] {
    [0x7F, 0x45, 0x4C, 0x46] + zeros(28) + u32(64) + zeros(20) + u16(1) + zeros(6)
        + u32(type) + zeros(4) + u32(200) + zeros(20) + u32(100) + zeros(20) + zeros(180)
}

/// The files of a complete dump around param.sfo and eboot.bin. The archives are empty, but take no space.
func makeRest(_ game: URL) throws {
    let files = FileManager.default
    try files.createDirectory(at: game.appending(path: "sce_module"), withIntermediateDirectories: true)
    for name in ["libc.prx", "libSceFios2.prx"] { try Data([0x7F, 0x45, 0x4C, 0x46]).write(to: game.appending(path: "sce_module/\(name)")) }
    for (name, size) in archives {
        let file = game.appending(path: "\(name).psarc")
        files.createFile(atPath: file.path, contents: nil)
        try FileHandle(forWritingTo: file).truncate(atOffset: UInt64(size))
    }
}

func testChecks() throws -> Int {
    let files = FileManager.default, root = files.temporaryDirectory.appending(path: "filakismenos-test-\(getpid())")
    defer { try? files.removeItem(at: root) }
    let elf: [UInt8] = [0x7F, 0x45, 0x4C, 0x46, 2, 1, 1, 9]
    let right = makeSFO([("APP_VER", "01.00"), ("TITLE_ID", "CUSA03627")])
    let cases: [(String, sfo: [UInt8]?, eboot: [UInt8]?, answer: String?)] = [
        ("right, ELF", right, elf, nil),
        ("right, decrypted container", right, makeSELF(properties: 0x2804), nil),
        ("container cut off", right, Array(makeSELF(properties: 0x2804).prefix(299)), "eboot.bin is cut off"),
        ("right, ELF with a segment", right, makeELF(type: 1), nil),
        ("ELF cut off", right, Array(makeELF(type: 1).prefix(299)), "eboot.bin is cut off"),
        ("ELF without its comment", right, Array(makeELF(type: 0x6FFFFF00).prefix(299)), nil),
        ("ELF with a wrong table", right, elf + zeros(24) + [UInt8](repeating: 0xFF, count: 7) + [0x7F] + zeros(16) + u16(2), nil),
        ("encrypted", right, makeSELF(properties: 0x2806), "eboot.bin is encrypted"),
        ("other file", right, [1, 2, 3, 4], "not an executable of the console"),
        ("no eboot", right, nil, "eboot.bin is missing"),
        ("no sfo", nil, elf, "There is no sce_sys/param.sfo"),
        ("cut sfo", Array(right.prefix(30)), elf, "cannot be read"),
        ("not an sfo", [1, 2, 3], elf, "cannot be read"),
        ("other game", makeSFO([("APP_VER", "01.00"), ("TITLE_ID", "CUSA00001")]), elf, "This is CUSA00001"),
        ("update", makeSFO([("APP_VER", "01.03"), ("TITLE_ID", "CUSA03627")]), elf, "This is version 01.03"),
        ("no version", makeSFO([("TITLE_ID", "CUSA03627")]), elf, "This is version unknown"),
    ]
    var wrong = 0
    for (name, sfo, eboot, answer) in cases {
        let dir = root.appending(path: name)
        try files.createDirectory(at: dir.appending(path: "sce_sys"), withIntermediateDirectories: true)
        if let sfo { try Data(sfo).write(to: dir.appending(path: "sce_sys/param.sfo")) }
        if let eboot { try Data(eboot).write(to: dir.appending(path: "eboot.bin")) }
        try makeRest(dir)
        wrong += test(name, dir, answer)
    }
    func test(_ name: String, _ dir: URL, _ answer: String?) -> Int {
        let got = gameProblem(dir)
        return report(answer == nil ? got == nil : got?.contains(answer!) == true, name, got ?? "fits")
    }
    // the same game, with one thing wrong at a time
    let game = root.appending(path: "right, ELF"), archive = game.appending(path: "trico_003.psarc"), module = game.appending(path: "sce_module/libc.prx")
    try FileHandle(forWritingTo: archive).truncate(atOffset: UInt64(archives["trico_003"]! - 1))
    wrong += test("archive cut off", game, "trico_003.psarc is cut off")
    try files.removeItem(at: archive)
    wrong += test("archive missing", game, "trico_003.psarc is missing")
    try makeRest(game)
    try files.removeItem(at: module)
    wrong += test("module missing", game, "sce_module/libc.prx is missing")
    try Data(makeSELF(properties: 0x2806)).write(to: module)
    wrong += test("module encrypted", game, "libc.prx is encrypted")
    try makeRest(game)
    let sfo = game.appending(path: "sce_sys/param.sfo")
    try files.setAttributes([.posixPermissions: 0], ofItemAtPath: sfo.path)
    wrong += test("sfo not allowed", game, "may not read this folder")
    try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sfo.path)
    try files.setAttributes([.posixPermissions: 0], ofItemAtPath: game.path)
    wrong += test("folder not allowed", game, "may not read this folder")
    try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: game.path)
    try files.moveItem(at: game, to: root.appending(path: "away"))
    wrong += test("folder away", game, "is not there now")
    wrong += report(executableProblem(game.appending(path: "libSceNgs2.sprx"))?.contains("is not there now") == true, "library away", "")
    return wrong
}

func report(_ fits: Bool, _ name: String, _ got: String) -> Int {
    print(fits ? "ok  " : "FAIL", name, "->", got)
    return fits ? 0 : 1
}

/// What the app finds in a folder, and what it says when there is nothing.
@MainActor func testFind() async throws -> Int {
    let files = FileManager.default, root = files.temporaryDirectory.appending(path: "filakismenos-find-\(getpid())").resolvingSymlinksInPath()
    defer { try? files.removeItem(at: root) }
    let elf: [UInt8] = [0x7F, 0x45, 0x4C, 0x46, 2, 1, 1, 9]
    func put(_ bytes: [UInt8], _ path: String) throws {
        let file = root.appending(path: path)
        try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes).write(to: file)
    }
    func game(_ path: String, _ id: String, version: String = "01.00") throws {
        try put(makeSFO([("APP_VER", version), ("TITLE_ID", id)]), "\(path)/sce_sys/param.sfo")
        try put(elf, "\(path)/eboot.bin")
        if id == titleID { try makeRest(root.appending(path: path)) }
    }
    try game("disk/A other game", "CUSA00001")
    try game("disk/ps4/dumps/The Last Guardian", titleID)
    try put(elf, "disk/console/lib/libSceNgs2.sprx")
    try game("disk/Tool.app/game", titleID)
    try game("disk/.hidden/game", titleID)
    try put([0x7F, 0x43, 0x4E, 0x54], "download/game.pkg")
    try put([0x78, 0x61, 0x72, 0x21], "downloads/Mac program.pkg")
    try game("deep/1/2/3/4/5/6/game", titleID)
    for i in (1...9).reversed() { try game("copies/copy \(i)", titleID) }
    try game("wrong/A other game", "CUSA00001")
    try game("wrong/The Last Guardian", titleID, version: "01.03")
    try put(makeSELF(properties: 0x2806), "wrong/libSceNgs2.sprx")
    try put(makeSELF(properties: 0x2806), "libraries/A/libSceNgs2.sprx")
    try put(elf, "libraries/B/libSceNgs2.sprx")
    try put(elf, "closed/folder/file")
    try files.setAttributes([.posixPermissions: 0], ofItemAtPath: root.appending(path: "closed/folder").path)
    defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appending(path: "closed/folder").path) }

    func short(_ url: URL?) -> String { url.map { $0.standardizedFileURL.path.replacingOccurrences(of: root.path + "/", with: "") } ?? "none" }
    let cases: [(String, [String], game: String, module: String)] = [
        ("a disk", ["disk"], "disk/ps4/dumps/The Last Guardian", "disk/console/lib/libSceNgs2.sprx"),
        ("the game folder", ["disk/ps4/dumps/The Last Guardian"], "disk/ps4/dumps/The Last Guardian", "none"),
        ("game folder and library", ["disk/ps4/dumps/The Last Guardian", "disk/console/lib/libSceNgs2.sprx"], "disk/ps4/dumps/The Last Guardian", "disk/console/lib/libSceNgs2.sprx"),
        ("only another game", ["disk/A other game"], "disk/A other game", "none"),
        ("only the library", ["disk/console"], "none", "disk/console/lib/libSceNgs2.sprx"),
        ("a package", ["download/game.pkg"], "none", "none"),
        ("too deep", ["deep"], "none", "none"),
        ("copies", ["copies"], "copies/copy 1", "none"),
        ("only wrong ones", ["wrong"], "wrong/The Last Guardian", "wrong/libSceNgs2.sprx"),
        ("an encrypted and a good library", ["libraries"], "none", "libraries/B/libSceNgs2.sprx"),
    ]
    var wrong = 0
    for (name, picked, game, module) in cases {
        let found = find(in: picked.map { root.appending(path: $0) })
        wrong += report(short(found.game) == game && short(found.module) == module, "find: \(name)", "\(short(found.game)), \(short(found.module))")
    }
    let model = Model()
    for (picked, answer) in [("download", "does not open packages"), ("downloads", "The game is not in there"), ("deep", "The game is not in there"),
                             ("closed", "/closed/folder. If macOS asked"), ("disk", "")] {
        await model.add([root.appending(path: picked)])
        wrong += report(answer.isEmpty ? model.status.isEmpty && model.gameFits : model.failed && model.status.contains(answer), "add: \(picked)", model.status)
    }
    // the game and the library of "disk" are set now
    await model.add([root.appending(path: "wrong")])
    wrong += report(model.gameFits && model.moduleError == nil && short(model.game).hasPrefix("disk") && short(model.module).hasPrefix("disk"),
                    "add: wrong ones do not replace good ones", "\(short(model.game)), \(short(model.module))")
    wrong += report(model.failed && model.status.contains("“The Last Guardian” was not taken. This is version 01.03") && model.status.contains("is encrypted"),
                    "add: and it says why", model.status)
    await model.add([root.appending(path: "copies"), root.appending(path: "libraries")])
    wrong += report(short(model.game) == "copies/copy 1" && short(model.module) == "libraries/B/libSceNgs2.sprx" && model.status.isEmpty,
                    "add: good ones do", "\(short(model.game)), \(short(model.module))")

    // While it looks, nothing else starts.
    model.checks = [Check(id: "all", ok: true)]
    var search = Task { await model.add([root.appending(path: "disk")]) }
    while model.search == nil { await Task.yield() }
    wrong += report(!model.canStart && !model.canBuild, "search: the button is off", "")
    await model.add([root.appending(path: "deep")])
    await search.value
    wrong += report(short(model.game).hasPrefix("disk") && model.status.isEmpty && model.canStart, "search: a second drop does nothing", "\(short(model.game)) \(model.status)")
    search = Task { await model.add([root.appending(path: "copies")]) }
    while model.search == nil { await Task.yield() }
    model.cancel()
    await search.value
    wrong += report(short(model.game).hasPrefix("disk") && model.status.isEmpty && model.canStart, "search: Cancel", "\(short(model.game)) \(model.status)")
    return wrong
}

/// The advice for the tools of Apple. xcrun is the real one, sent to a folder that is not there.
func testTools() -> Int {
    var wrong = 0
    for (message, elsewhere, command) in [("You have not agreed to the Xcode license agreements.", true, "sudo xcodebuild -license"),
                                          ("xcrun: error: invalid active developer path (/Applications/Xcode.app)", true, "sudo xcode-select --reset"),
                                          ("xcrun: error: invalid active developer path (/Library/Developer/CommandLineTools)", false, installTools)] {
        let got = brokenTools(message, elsewhere: elsewhere)
        wrong += report(got.command == command, "tools: \(message)", "\(got.command). \(got.hint)")
    }
    setenv("DEVELOPER_DIR", "/nonexistent/dev", 1)
    let broken = compilerCheck()
    unsetenv("DEVELOPER_DIR")
    wrong += report(!broken.ok && broken.command?.contains("license") == false, "tools: folder deleted", "\(broken.command ?? "")")
    return wrong
}

/// The button: it builds once, then plays; a new sound library or a failed build needs a build again.
@MainActor func testStart() async throws -> Int {
    let files = FileManager.default, game = support.appending(path: "game"), calls = support.appending(path: "calls")
    try files.createDirectory(at: game.appending(path: "sce_sys"), withIntermediateDirectories: true)
    try Data(makeSFO([("APP_VER", "01.00"), ("TITLE_ID", titleID)])).write(to: game.appending(path: "sce_sys/param.sfo"))
    for file in ["eboot.bin", "libSceNgs2.sprx"] { try Data([0x7F, 0x45, 0x4C, 0x46]).write(to: game.appending(path: file)) }
    try makeRest(game)
    let tool = Bundle.main.resourceURL!.appending(path: "ps4-recomp"), bin = Bundle.main.resourceURL!.appending(path: "bin")
    guard !files.fileExists(atPath: tool.path), !files.fileExists(atPath: bin.path) else { return report(false, "button", "run this test in a folder of its own") }
    defer { try? files.removeItem(at: tool); try? files.removeItem(at: bin) }
    func ninja(_ script: String) throws {
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        try script.write(to: bin.appending(path: "ninja"), atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appending(path: "ninja").path)
    }
    /// interrupt: it takes a second, and does this when it is interrupted
    func standIn(_ result: String, interrupt: String? = nil) throws {
        try """
        #!/bin/sh
        \(interrupt.map { "trap '\($0)' INT" } ?? "")
        echo build >> calls
        [ -e build/3rdparty ] && echo old libraries >> calls
        \(interrupt == nil ? "" : "for i in 1 2 3 4 5 6 7 8 9 10; do sleep 0.1; done")
        mkdir -p build/eboot.app/Contents/MacOS
        printf '#!/bin/sh\\necho play >> calls\\n' > build/eboot.app/Contents/MacOS/eboot
        chmod +x build/eboot.app/Contents/MacOS/eboot
        mkdir -p build/3rdparty
        echo '{"event":"progress","stage":"compile","done":1,"total":2}'
        echo '\(result)'
        """.write(to: tool, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    }
    let model = Model()
    var wrong = 0
    func press(_ name: String, _ want: String, again: Bool = false, cancelWhen: (() -> Bool)? = nil) async {
        try? files.removeItem(at: calls)
        let start = Task { await model.start(again: again) }
        if let cancelWhen {
            while !cancelWhen() { await Task.yield() }
            model.cancel()
        }
        await start.value
        let got = ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").joined(separator: " ")
        wrong += report(got == want, "button: \(name)", "\(got). \(model.status)")
    }
    model.game = game
    model.module = nil
    wrong += report(!model.canStart, "button: tools missing", "disabled")
    model.checks = [Check(id: "all", ok: true)]
    wrong += report(model.canStart && !model.ready, "button: ready to build", "enabled")
    try standIn(#"{"event":"done"}"#)
    await press("ninja missing", "")
    wrong += report(model.failed && model.status.contains("ninja"), "button: it says that ninja is missing", model.status)
    try ninja("#!/bin/sh\nexit 1\n")
    await press("ninja does not start", "")
    wrong += report(model.failed && model.status.contains("ninja"), "button: it says that ninja does not start", model.status)
    try ninja("#!/bin/sh\necho 1.13.2\n")
    wrong += report(macChecks().last!.id.hasPrefix("6 GB"), "space for the first build", macChecks().last!.id)
    await press("first time", "build play")
    wrong += report(macChecks().last!.id.hasPrefix("2 GB"), "space to build again", macChecks().last!.id)
    await press("second time", "play")
    await press("Build Again", "build play", again: true)

    // Cancel: before ps4-recomp runs, while it runs, and too late to stop it
    await press("Cancel at once", "", again: true, cancelWhen: { model.builder != nil })
    wrong += report(!model.failed && !model.ready && model.status == "Cancelled.", "button: after Cancel", model.status)
    let runs = { (try? Data(contentsOf: calls))?.isEmpty == false }
    try standIn(#"{"event":"done"}"#, interrupt: #"echo "{\"event\":\"error\",\"code\":\"cancelled\"}"; exit 1"#)
    await press("Cancel while it builds", "build", cancelWhen: runs)
    wrong += report(!model.failed && !model.ready && model.status == "Cancelled.", "button: after Cancel", model.status)
    try standIn(#"{"event":"done"}"#, interrupt: "")
    await press("Cancel too late", "build", cancelWhen: runs)
    wrong += report(model.ready, "button: built, not played", model.status)
    try standIn(#"{"event":"done"}"#)

    // The disk of the game goes and comes back.
    let away = support.appending(path: "away")
    try files.moveItem(at: game, to: away)
    await press("game folder away", "")
    await press("Build Again, game folder away", "", again: true)
    wrong += report(!model.canStart && model.gameError?.contains("Connect its disk") == true, "button: it is off", model.gameError ?? "")
    try files.moveItem(at: away, to: game)
    await press("game folder back", "play")

    // The app was quit and opened again while the game runs.
    let eboot = try Data(contentsOf: builtGame), running = Process()
    try files.removeItem(at: builtGame)
    try files.copyItem(at: Bundle.main.executableURL!, to: builtGame)
    running.executableURL = builtGame
    running.arguments = ["--game"]
    try running.run()
    for _ in 0..<100 where !NSWorkspace.shared.runningApplications.contains(where: { $0.processIdentifier == running.processIdentifier }) {
        try await Task.sleep(for: .milliseconds(100))
    }
    try? files.removeItem(at: gameLog)
    await model.start()
    wrong += report(model.failed && model.status.contains("already running") && !files.fileExists(atPath: gameLog.path), "button: the game runs already", model.status)
    running.terminate()
    running.waitUntilExit()
    try files.removeItem(at: builtGame)
    try eboot.write(to: builtGame)
    try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: builtGame.path)
    try await Task.sleep(for: .seconds(1))
    await press("the game has ended", "play")
    model.checks = []
    wrong += report(model.canStart && !model.canBuild, "button: built, tools gone", "enabled")
    model.checks = [Check(id: "all", ok: true)]
    model.module = game.appending(path: "libSceNgs2.sprx")
    await press("with the sound library", "build play")
    model.module = nil
    try standIn(#"{"event":"error","message":"no luck"}"#)
    await press("build fails", "build")
    wrong += report(model.failed && !model.ready && model.status.contains("no luck"), "button: after the failure", "not ready")
    return wrong
}

@MainActor func show(_ model: Model) -> NSWindow {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = NSHostingView(rootView: ContentView(model: model))
    window.contentView!.layoutSubtreeIfNeeded()
    return window
}

/// The window looks at the files again when a disk came or went and when the player comes back to it.
@MainActor func testWindow() async throws -> Int {
    let model = Model(), window = show(model), disks = NSWorkspace.shared.notificationCenter
    var wrong = 0
    for (center, name) in [(disks, NSWorkspace.didMountNotification), (disks, NSWorkspace.didUnmountNotification),
                           (.default, NSApplication.didBecomeActiveNotification)] {
        try await Task.sleep(for: .milliseconds(200))
        let before = model.looks
        center.post(name: name, object: nil)
        try await Task.sleep(for: .milliseconds(200))
        wrong += report(model.looks > before, "window: \(name.rawValue)", "looks again")
    }
    window.contentView = nil
    return wrong
}

@MainActor func drawPictures(_ folder: URL) async throws {
    let files = FileManager.default, game = support.appending(path: "Games/The Last Guardian"), module = support.appending(path: "Games/libSceNgs2.sprx")
    try files.createDirectory(at: game.appending(path: "sce_sys"), withIntermediateDirectories: true)
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(makeSFO([("APP_VER", appVersion), ("TITLE_ID", titleID)])).write(to: game.appending(path: "sce_sys/param.sfo"))
    for file in [game.appending(path: "eboot.bin"), module] { try Data([0x7F, 0x45, 0x4C, 0x46]).write(to: file) }
    try makeRest(game)
    let fits = [Check(id: "all", ok: true)]
    func built(_ m: Model) throws {
        try files.createDirectory(at: builtGame.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: builtGame)
        m.built = m.recipe
    }
    let states: [(String, (Model) async throws -> Void)] = [
        ("1-start", { $0.game = nil; $0.module = nil }),
        ("2-looking", { $0.game = nil; $0.module = nil; $0.search = Task { Found() }; $0.status = "Looking for the game" }),
        ("3-game-without-library", { $0.module = nil }),
        ("4-game-and-library", { _ in }),
        ("5-translating", { $0.builder = Process(); $0.status = "Translating the game" }),
        ("6-building", { $0.builder = Process(); $0.progress = 0.4; $0.status = "Building the game, 212 of 530 files" }),
        ("7-built", { try built($0); $0.status = "The game is ready." }),
        ("8-playing", { try built($0); $0.player = Process(); $0.status = "The game is running." }),
        ("9-not-built", { $0.failed = true; $0.status = "Not built: A part of the app (ninja) is missing or does not start. Drag the app from the disk image to Applications again." }),
        ("10-tools-missing", { $0.checks = [Check(id: "Xcode command line tools 26 or later", ok: false, hint: toolsMissing, command: installTools)] }),
        ("11-licence", { let b = brokenTools("license", elsewhere: false); $0.checks = [Check(id: "Xcode command line tools 26 or later", ok: false, hint: b.hint, command: b.command)] }),
        ("12-tools-damaged", {
            let b = brokenTools("xcrun: error: invalid active developer path (/Library/Developer/CommandLineTools), missing xcrun at: /Library/Developer/CommandLineTools/usr/bin/xcrun", elsewhere: false)
            $0.checks = [Check(id: "Xcode command line tools 26 or later", ok: false, hint: b.hint, command: b.command),
                         Check(id: "6 GB of free disk space", ok: false, hint: "3 GB are free.")]
        }),
        ("13-disk-away", { $0.game = URL(filePath: "/Volumes/<disk>/PS4/The Last Guardian"); $0.module = URL(filePath: "/Volumes/<disk>/PS4/libSceNgs2.sprx"); try built($0) }),
        ("14-wrong-drop", {
            try built($0)
            let other = support.appending(path: "Other/The Last Guardian update"), sfo = other.appending(path: "sce_sys/param.sfo")
            try files.createDirectory(at: sfo.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(makeSFO([("APP_VER", "01.03"), ("TITLE_ID", titleID)])).write(to: sfo)
            try Data(makeSELF(properties: 0x2806)).write(to: support.appending(path: "Other/libSceNgs2.sprx"))
            await $0.add([support.appending(path: "Other")])
        }),
    ]
    for (name, set) in states {
        let model = Model()
        model.checks = fits
        model.game = game
        model.module = module
        model.built = nil
        try await set(model)
        for (look, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let window = show(model), view = window.contentView!
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .seconds(1))
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!.write(to: folder.appending(path: "\(name)-\(look).png"))
        }
    }
}

@main struct Test {
    @MainActor static func main() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--game"] { // stands in for the running game in testStart
            NSApplication.shared.setActivationPolicy(.accessory)
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { exit(0) }
            NSApplication.shared.run()
        }
        let home = FileManager.default.temporaryDirectory.appending(path: "filakismenos-home-\(getpid())")
        if arguments.isEmpty || arguments.first == "--pictures" {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            setenv("CFFIXED_USER_HOME", home.path, 1) // before the first use of `support`
        }
        if arguments.first == "--pictures" {
            try await drawPictures(URL(filePath: arguments[1]))
            try? FileManager.default.removeItem(at: home)
            UserDefaults.standard.removePersistentDomain(forName: ProcessInfo.processInfo.processName)
        } else if !arguments.isEmpty {
            let model = Model()
            await model.check()
            model.game = nil
            model.module = nil
            await model.add(arguments.map { URL(filePath: $0) })
            for c in model.checks { print(c.ok ? "ok  " : "FAIL", c.id, c.ok ? "" : c.hint) }
            guard model.canStart else { print(model.gameError ?? "", model.moduleError ?? ""); exit(1) }
            let start = Date()
            await model.build()
            print(model.status, "after \(Int(Date().timeIntervalSince(start))) s, ready: \(model.ready)")
            exit(model.failed ? 1 : 0)
        } else {
            for c in macChecks() { print("this Mac:", c.ok, c.id, c.ok ? "" : "\(c.hint) \(c.command ?? "")") }
            var wrong = try testChecks()
            wrong += try await testFind()
            wrong += testTools()
            wrong += try await testStart()
            wrong += try await testWindow()
            try? FileManager.default.removeItem(at: home)
            UserDefaults.standard.removePersistentDomain(forName: ProcessInfo.processInfo.processName)
            print("\(wrong) wrong")
            exit(wrong == 0 ? 0 : 1)
        }
    }
}

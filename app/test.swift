// SPDX-License-Identifier: GPL-2.0-or-later
//
// Tests of the app with made-up folders and a stand-in for ps4-recomp:
//   swiftc -D TEST -target arm64-apple-macos26.0 app/Filakismenos.swift app/test.swift -o test && ./test
// With a game folder, and optionally a libSceNgs2.sprx, it builds the game as the app does; it has to
// be inside a copy of the app then (Contents/MacOS), for its Resources.
// With --picture <file.png> [folder…] it draws the window into a file, after looking for the game there.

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

func makeSELF(properties: Int) -> [UInt8] {
    [0x4F, 0x15, 0x3D, 0x1D] + [UInt8](repeating: 0, count: 0x14) + u16(2) + [UInt8](repeating: 0, count: 6)
        + u32(0x110004) + [UInt8](repeating: 0, count: 28) + u32(properties) + [UInt8](repeating: 0, count: 28)
}

func testChecks() throws -> Int {
    let files = FileManager.default, root = files.temporaryDirectory.appending(path: "filakismenos-test-\(getpid())")
    defer { try? files.removeItem(at: root) }
    let elf: [UInt8] = [0x7F, 0x45, 0x4C, 0x46, 2, 1, 1, 9]
    let right = makeSFO([("APP_VER", "01.00"), ("TITLE_ID", "CUSA03627")])
    let cases: [(String, sfo: [UInt8]?, eboot: [UInt8]?, answer: String?)] = [
        ("right, ELF", right, elf, nil),
        ("right, decrypted container", right, makeSELF(properties: 0x2804), nil),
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
        let got = gameProblem(dir)
        let fits = answer == nil ? got == nil : got?.contains(answer!) == true
        print(fits ? "ok  " : "FAIL", name, "->", got ?? "fits")
        if !fits { wrong += 1 }
    }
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
    func game(_ path: String, _ id: String) throws {
        try put(makeSFO([("APP_VER", "01.00"), ("TITLE_ID", id)]), "\(path)/sce_sys/param.sfo")
        try put(elf, "\(path)/eboot.bin")
    }
    try game("disk/A other game", "CUSA00001")
    try game("disk/ps4/dumps/The Last Guardian", titleID)
    try put(elf, "disk/console/lib/libSceNgs2.sprx")
    try game("disk/Tool.app/game", titleID)
    try game("disk/.hidden/game", titleID)
    try put([0x7F, 0x43, 0x4E, 0x54], "download/game.pkg")
    try game("deep/1/2/3/4/5/6/game", titleID)

    func short(_ url: URL?) -> String { url.map { $0.standardizedFileURL.path.replacingOccurrences(of: root.path + "/", with: "") } ?? "none" }
    let cases: [(String, [String], game: String, module: String)] = [
        ("a disk", ["disk"], "disk/ps4/dumps/The Last Guardian", "disk/console/lib/libSceNgs2.sprx"),
        ("the game folder", ["disk/ps4/dumps/The Last Guardian"], "disk/ps4/dumps/The Last Guardian", "none"),
        ("game folder and library", ["disk/ps4/dumps/The Last Guardian", "disk/console/lib/libSceNgs2.sprx"], "disk/ps4/dumps/The Last Guardian", "disk/console/lib/libSceNgs2.sprx"),
        ("only another game", ["disk/A other game"], "disk/A other game", "none"),
        ("only the library", ["disk/console"], "none", "disk/console/lib/libSceNgs2.sprx"),
        ("a package", ["download/game.pkg"], "none", "none"),
        ("too deep", ["deep"], "none", "none"),
    ]
    var wrong = 0
    for (name, picked, game, module) in cases {
        let found = find(in: picked.map { root.appending(path: $0) })
        wrong += report(short(found.game) == game && short(found.module) == module, "find: \(name)", "\(short(found.game)), \(short(found.module))")
    }
    let model = Model()
    for (picked, answer) in [("download", "does not open packages"), ("deep", "The game is not in there"), ("disk", "")] {
        await model.add([root.appending(path: picked)])
        wrong += report(answer.isEmpty ? model.status.isEmpty && model.gameFits : model.failed && model.status.contains(answer), "add: \(picked)", model.status)
    }
    return wrong
}

/// The button: it builds once, then plays; a new sound library or a failed build needs a build again.
@MainActor func testStart() async throws -> Int {
    let files = FileManager.default, game = support.appending(path: "game"), calls = support.appending(path: "calls")
    try files.createDirectory(at: game.appending(path: "sce_sys"), withIntermediateDirectories: true)
    try Data(makeSFO([("APP_VER", "01.00"), ("TITLE_ID", titleID)])).write(to: game.appending(path: "sce_sys/param.sfo"))
    for file in ["eboot.bin", "libSceNgs2.sprx"] { try Data([0x7F, 0x45, 0x4C, 0x46]).write(to: game.appending(path: file)) }
    let tool = Bundle.main.resourceURL!.appending(path: "ps4-recomp")
    guard !files.fileExists(atPath: tool.path) else { return report(false, "button", "run this test outside of the app") }
    defer { try? files.removeItem(at: tool) }
    func standIn(_ result: String) throws {
        try """
        #!/bin/sh
        echo build >> calls
        mkdir -p build/eboot.app/Contents/MacOS
        printf '#!/bin/sh\\necho play >> calls\\n' > build/eboot.app/Contents/MacOS/eboot
        chmod +x build/eboot.app/Contents/MacOS/eboot
        echo '{"event":"progress","stage":"compile","done":1,"total":2}'
        echo '\(result)'
        """.write(to: tool, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    }
    let model = Model()
    var wrong = 0
    func press(_ name: String, _ want: String) async {
        try? files.removeItem(at: calls)
        await model.start()
        let got = ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").joined(separator: " ")
        wrong += report(got == want, "button: \(name)", "\(got). \(model.status)")
    }
    model.game = game
    model.module = nil
    wrong += report(!model.canStart, "button: tools missing", "disabled")
    model.checks = [Check(id: "all", ok: true)]
    wrong += report(model.canStart && !model.ready, "button: ready to build", "enabled")
    try standIn(#"{"event":"done"}"#)
    await press("first time", "build play")
    await press("second time", "play")
    model.checks = []
    wrong += report(model.canStart, "button: built, tools gone", "enabled")
    model.module = game.appending(path: "libSceNgs2.sprx")
    await press("with the sound library", "build play")
    model.module = nil
    try standIn(#"{"event":"error","message":"no luck"}"#)
    await press("build fails", "build")
    wrong += report(model.failed && !model.ready && model.status.contains("no luck"), "button: after the failure", "not ready")
    return wrong
}

@main struct Test {
    @MainActor static func main() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let home = FileManager.default.temporaryDirectory.appending(path: "filakismenos-home-\(getpid())")
        if arguments.isEmpty {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            setenv("CFFIXED_USER_HOME", home.path, 1) // before the first use of `support`
        }
        if arguments.first == "--picture" {
            let model = Model()
            await model.check()
            if arguments.count > 2 { await model.add(arguments[2...].map { URL(filePath: $0) }) }
            _ = NSApplication.shared
            let view = NSHostingView(rootView: ContentView(model: model))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .seconds(1))
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: arguments[1]))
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
            wrong += try await testStart()
            try? FileManager.default.removeItem(at: home)
            print("\(wrong) wrong")
            exit(wrong == 0 ? 0 : 1)
        }
    }
}

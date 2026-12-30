// SPDX-License-Identifier: GPL-2.0-or-later
//
// Tests of the app's checks, with made-up folders:
//   swiftc -D TEST -target arm64-apple-macos26.0 app/Filakismenos.swift app/test.swift -o test && ./test
// With a game folder, and optionally a libSceNgs2.sprx, it builds the game as the app does; it has to
// be inside a copy of the app then (Contents/MacOS), for its Resources.
// With --picture <file.png> it draws the window into a file.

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
    // a Homebrew folder with one of the three packages
    let brew = root.appending(path: "brew")
    try files.createDirectory(at: brew.appending(path: "opt/ninja/bin"), withIntermediateDirectories: true)
    try Data().write(to: brew.appending(path: "opt/ninja/bin/ninja"))
    let check = homebrewCheck(prefix: brew.path)
    let fits = !check.ok && check.command == "brew install freetype ffmpeg" && check.hint.contains("brew.sh")
    print(fits ? "ok  " : "FAIL", "Homebrew ->", check.hint, check.command ?? "")
    return wrong + (fits ? 0 : 1)
}

@main struct Test {
    @MainActor static func main() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "--picture" {
            let model = Model()
            await model.check()
            _ = NSApplication.shared
            let view = NSHostingView(rootView: ContentView(model: model))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .seconds(1))
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: arguments[1]))
        } else if let game = arguments.first {
            let model = Model()
            await model.check()
            model.game = URL(filePath: game)
            model.module = arguments.count > 1 ? URL(filePath: arguments[1]) : nil
            for c in model.checks { print(c.ok ? "ok  " : "FAIL", c.id, c.ok ? "" : c.hint) }
            guard model.canBuild else { print(model.gameError ?? "", model.moduleError ?? ""); exit(1) }
            let start = Date()
            await model.build()
            print(model.status, "after \(Int(Date().timeIntervalSince(start))) s, can play: \(model.canPlay)")
            exit(model.failed ? 1 : 0)
        } else {
            for c in macChecks() { print("this Mac:", c.ok, c.id, c.ok ? "" : "\(c.hint) \(c.command ?? "")") }
            let wrong = try testChecks()
            print("\(wrong) wrong")
            exit(wrong == 0 ? 0 : 1)
        }
    }
}

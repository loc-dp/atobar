//
// Renders the menu bar items, popovers, HUD, fan curve editor, Settings and setup windows to PNG
// files in light and dark appearance, so the UI can be reviewed (or put on the website) without
// touching the real menu bar.
//
//   swift run AtoBarPreview [--demo [--battery <scene>]] [--only <shot,...>] [--draw-windows] [--out <dir>]
//                                                      (default dir: dist/preview)
// A `-Key value` pair such as `-AppleLanguages '(vi)'` is passed through to UserDefaults.
//
// Without --demo it samples this Mac for a few seconds and renders the core surfaces from that.
// With --demo nothing is sampled: every surface is drawn from the fixed AtoDemo data.
// --battery shows battery control in one of its demo scenes. --only renders just the named shots.
// --draw-windows draws the Settings and setup windows offscreen, in full height, where the terminal has no
// Screen Recording permission.
// Output: <dir>/light/<name>.png, <dir>/dark/<name>.png (@2x) and <dir>/manifest.json.
import AppKit
import MenuUI

func printError(_ message: String) {
    FileHandle.standardError.write(Data("AtoBarPreview: \(message)\n".utf8))
}

let options: Options
switch Options.parse(Array(CommandLine.arguments.dropFirst())) {
case .run(let parsed):
    options = parsed
case .help:
    print(Options.usage)
    exit(0)
case .invalid(let reason):
    printError(reason)
    printError(Options.usage)
    exit(64)
}

let outputDir = URL(fileURLWithPath: options.outputPath, isDirectory: true)
let themes = [(name: "light", dark: false), (name: "dark", dark: true)]
let manifestURL = outputDir.appendingPathComponent("manifest.json")
// Only what this renderer writes, so a rerun never leaves a stale shot behind.
for theme in themes {
    try? FileManager.default.removeItem(at: outputDir.appendingPathComponent(theme.name))
}
try? FileManager.default.removeItem(at: manifestURL)
for theme in themes {
    try FileManager.default.createDirectory(
        at: outputDir.appendingPathComponent(theme.name), withIntermediateDirectories: true
    )
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

let failures: Int = MainActor.assumeIsolated {
    AtoBrand.registerFonts()
    let env = options.demo ? RenderEnvironment.demo(battery: options.battery) : RenderEnvironment.live(sampleSeconds: 8)
    defer { env.tearDown() }

    var entries: [ManifestEntry] = []
    var failures = 0
    let allShots = Surfaces(env: env, drawsWindows: options.drawsWindows).shots
    let shots = allShots.filter { options.only?.contains($0.name) ?? true }
    for name in (options.only ?? []).subtracting(allShots.map(\.name)).sorted() {
        printError("no shot named \(name)")
        failures += 1
    }
    for shot in shots {
        var sizes: [(width: Int, height: Int)] = []
        for theme in themes {
            let url = outputDir.appendingPathComponent(theme.name).appendingPathComponent("\(shot.name).png")
            do {
                try shot.render(theme.dark, url)
                guard let size = Manifest.pixelSize(of: url) else { throw CaptureError.encode(url.path) }
                sizes.append(size)
                print("wrote \(url.path) (\(size.width)×\(size.height))")
            } catch {
                printError("\(shot.name) (\(theme.name)): \(error)")
                failures += 1
            }
        }
        guard sizes.count == themes.count else { continue }
        if sizes.contains(where: { $0 != sizes[0] }) {
            printError("\(shot.name): light and dark differ in size \(sizes.map { "\($0.width)×\($0.height)" })")
            failures += 1
            continue
        }
        entries.append(ManifestEntry(name: shot.name, width: sizes[0].width, height: sizes[0].height, kind: shot.kind))
    }
    do {
        try Manifest.write(entries, to: manifestURL)
        print("wrote \(manifestURL.path) (\(entries.count) shots)")
    } catch {
        printError("manifest: \(error)")
        failures += 1
    }
    return failures
}
exit(failures == 0 ? 0 : 1)

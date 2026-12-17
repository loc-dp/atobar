import AtoDemo

/// The renderer's command line: `[--demo [--battery <scene>]] [--only <shot,...>] [--draw-windows] [--out <dir>]`,
/// or a bare directory as it used to take.
/// Cocoa argument-domain pairs such as `-AppleLanguages '(vi)'` are left to `UserDefaults`.
struct Options: Equatable {
    var demo = false
    var outputPath = "dist/preview"
    /// The battery control to show. nil leaves it out.
    var battery: DemoBatteryScene?
    /// The shots to render, by name. nil renders all.
    var only: Set<String>?
    /// Draws the Settings and setup windows offscreen, without Screen Recording permission. Less like the screen,
    /// so never for the website.
    var drawsWindows = false

    static let usage = """
        usage: AtoBarPreview [--demo [--battery <scene>]] [--only <shot,...>] [--draw-windows] [--out <dir>] [-AppleLanguages '(<lang>)']
        battery scenes: \(DemoBatteryScene.allCases.map(\.rawValue).joined(separator: ", "))
        """

    enum Parsed: Equatable {
        case run(Options)
        case help
        case invalid(String)
    }

    static func parse(_ arguments: [String]) -> Parsed {
        var options = Options()
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            switch argument {
            case "--demo":
                options.demo = true
            case "--out":
                guard let path = rest.popFirst() else { return .invalid("--out needs a directory") }
                options.outputPath = path
            case "--battery":
                guard let name = rest.popFirst() else { return .invalid("--battery needs a scene") }
                guard let scene = DemoBatteryScene(rawValue: name) else { return .invalid("unknown battery scene \(name)") }
                options.battery = scene
            case "--only":
                guard let names = rest.popFirst() else { return .invalid("--only needs a shot name") }
                options.only = Set(names.split(separator: ",").map(String.init))
            case "--draw-windows":
                options.drawsWindows = true
            case "-h", "--help":
                return .help
            default:
                if isDefaultsKey(argument) {
                    // `-Key value` sets a default for this run (NSArgumentDomain); skip the pair.
                    guard rest.popFirst() != nil else { return .invalid("\(argument) needs a value") }
                } else if argument.hasPrefix("-") {
                    return .invalid("unknown option \(argument)")
                } else {
                    options.outputPath = argument
                }
            }
        }
        // A live render shows this Mac's battery, which must not look as if AtoBar controlled it.
        if options.battery != nil, !options.demo { return .invalid("--battery needs --demo") }
        return .run(options)
    }

    /// `-AppleLanguages`, `-NSFoo`: one dash, then a letter.
    private static func isDefaultsKey(_ argument: String) -> Bool {
        guard argument.hasPrefix("-"), !argument.hasPrefix("--"), argument.count > 2 else { return false }
        return argument.dropFirst().first?.isLetter == true
    }
}

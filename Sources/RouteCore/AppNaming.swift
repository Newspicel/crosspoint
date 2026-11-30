import Foundation

/// What is known about a process that plays audio.
public struct ProcessFacts: Equatable, Sendable {
    public var executablePath: String
    /// Full argument vector, empty when it could not be read.
    public var arguments: [String]

    public init(executablePath: String, arguments: [String] = []) {
        self.executablePath = executablePath
        self.arguments = arguments
    }
}

/// How a process should be presented.
public enum AppIdentification: Equatable, Sendable {
    /// Belongs to this `.app`; name and icon come from the bundle.
    case bundle(path: String)
    /// Recognised by its command line (a Java game, a Windows program under
    /// Wine). `key` is stable across launches.
    case named(key: String, name: String, iconPath: String?)
    /// A bare helper. The platform should ask who is responsible for it and
    /// fall back to `fallbackName`.
    case helper(fallbackName: String)
}

/// Turns raw processes into the names people know them by.
public enum AppNaming {
    /// `/Applications/Slack.app/Contents/Frameworks/Slack Helper.app/...`
    /// belongs to `/Applications/Slack.app`.
    public static func outermostAppBundle(in path: String) -> String? {
        var current = ""
        for component in path.split(separator: "/") {
            current += "/" + component
            if component.hasSuffix(".app") { return current }
        }
        return nil
    }

    public static func identify(_ facts: ProcessFacts) -> AppIdentification {
        let executable = (facts.executablePath as NSString).lastPathComponent
        let lowered = executable.lowercased()

        // Launchers ship their own Java inside their bundle, so the command
        // line has to win over the bundle for anything running on a JVM.
        if lowered == "java" || lowered == "javaw" {
            if let java = identifyJava(arguments: facts.arguments) { return java }
        }
        if lowered.hasPrefix("wine") || lowered.hasPrefix("crossover"),
           let wine = identifyWine(arguments: facts.arguments) {
            return wine
        }
        if let game = steamGame(in: facts.executablePath) {
            return game
        }
        if let bundle = outermostAppBundle(in: facts.executablePath),
           !bundle.hasPrefix("/System/Library/Frameworks/"),
           !bundle.hasPrefix("/System/Library/PrivateFrameworks/") {
            return .bundle(path: bundle)
        }
        return .helper(fallbackName: executable)
    }

    // MARK: Java

    private static let minecraftMarkers = [
        "net.minecraft", "minecraft.launcher", "org.prismlauncher", "org.multimc", "org.polymc",
        "net.fabricmc", "org.quiltmc", "cpw.mods", "net.minecraftforge", "net.neoforged",
        "net.labymod", "com.modrinth", "optifine", "--assetindex",
    ]

    static func identifyJava(arguments: [String]) -> AppIdentification? {
        guard !arguments.isEmpty else { return nil }
        let icon = value(of: "-Xdock:icon=", in: arguments)

        let haystack = arguments.joined(separator: "\u{1}").lowercased()
        if minecraftMarkers.contains(where: haystack.contains) {
            return .named(key: "minecraft", name: "Minecraft", iconPath: icon)
        }
        if let name = value(of: "-Xdock:name=", in: arguments)
            ?? value(of: "-Dapple.awt.application.name=", in: arguments), !name.isEmpty {
            return .named(key: "java:" + name.lowercased(), name: name, iconPath: icon)
        }

        // `java [options] -jar file.jar` or `java [options] main.Class`.
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "-jar", index + 1 < arguments.count {
                let jar = ((arguments[index + 1] as NSString).lastPathComponent as NSString).deletingPathExtension
                let name = prettify(jar)
                return name.isEmpty ? nil : .named(key: "java:" + name.lowercased(), name: name, iconPath: icon)
            }
            if ["-cp", "-classpath", "--class-path", "-p", "--module-path"].contains(argument) {
                index += 2
                continue
            }
            if !argument.hasPrefix("-") {
                let name = argument.split(separator: ".").last.map(String.init) ?? argument
                return .named(key: "java:" + argument.lowercased(), name: name, iconPath: icon)
            }
            index += 1
        }
        return nil
    }

    // MARK: Wine

    static func identifyWine(arguments: [String]) -> AppIdentification? {
        guard let exe = arguments.dropFirst().first(where: { $0.lowercased().hasSuffix(".exe") }) else {
            return nil
        }
        let file = exe.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? exe
        let name = prettify(String(file.dropLast(4)))
        guard !name.isEmpty else { return nil }
        // Wine's own plumbing is not what the user is listening to.
        let plumbing = ["wineserver", "services", "explorer", "winedevice", "plugplay", "rpcss", "start", "conhost"]
        if plumbing.contains(name.lowercased()) { return nil }
        return .named(key: "wine:" + name.lowercased(), name: name, iconPath: nil)
    }

    // MARK: Steam

    /// Games that ship as a bare binary inside the Steam library would
    /// otherwise all show up as "Steam".
    static func steamGame(in path: String) -> AppIdentification? {
        guard let range = path.range(of: "/steamapps/common/") else { return nil }
        let rest = path[range.upperBound...]
        guard let game = rest.split(separator: "/").first, rest.contains("/"),
              outermostAppBundle(in: String(rest)) == nil
        else { return nil }
        return .named(key: "steam:" + game.lowercased(), name: String(game), iconPath: nil)
    }

    // MARK: Helpers

    private static func value(of prefix: String, in arguments: [String]) -> String? {
        arguments.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    /// `my-cool_app-1.2.3` becomes `My Cool App`.
    static func prettify(_ raw: String) -> String {
        var words = raw.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == " " }).map(String.init)
        // Drop a trailing version and anything after it.
        if let versionIndex = words.firstIndex(where: { $0.first?.isNumber == true && $0.contains(".") }),
           versionIndex > 0 {
            words = Array(words[..<versionIndex])
        }
        return words
            .map { word in
                // Leave words that already carry their own capitals alone.
                word == word.lowercased() ? word.prefix(1).uppercased() + word.dropFirst() : word
            }
            .joined(separator: " ")
    }
}

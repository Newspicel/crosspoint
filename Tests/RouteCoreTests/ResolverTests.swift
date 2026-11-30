import Foundation
import Testing
@testable import RouteCore

private func environment() -> Environment {
    var environment = Environment()
    environment.outputs = [
        DeviceInfo(uid: "speakers", name: "MacBook Pro Speakers", kind: .builtIn, outputChannels: 2),
        DeviceInfo(uid: "airpods", name: "AirPods", kind: .bluetooth, outputChannels: 2),
        DeviceInfo(uid: "focusrite", name: "Focusrite 2i2", kind: .usb, inputChannels: 2, outputChannels: 2),
    ]
    environment.inputs = [
        DeviceInfo(uid: "builtin-mic", name: "MacBook Pro Microphone", kind: .builtIn, inputChannels: 1),
        DeviceInfo(uid: "airpods", name: "AirPods", kind: .bluetooth, inputChannels: 1),
        DeviceInfo(uid: "CrosspointMic:0", name: "Crosspoint Mic", kind: .virtual, inputChannels: 2, isCrosspointBus: true),
    ]
    environment.buses = [VirtualBus(feedUID: "CrosspointFeed:0", microphoneUID: "CrosspointMic:0", name: "Crosspoint Mic")]
    environment.defaultOutputUID = "speakers"
    environment.defaultInputUID = "builtin-mic"
    environment.apps = [
        AppDescriptor(id: .app("com.spotify.client"), name: "Spotify", isPlaying: true),
        AppDescriptor(id: .app("minecraft"), name: "Minecraft", isPlaying: true),
    ]
    return environment
}

private func plan(_ state: RoutingState, _ environment: Environment, _ id: EndpointID) -> SourcePlan? {
    Resolver.resolve(state: state, environment: environment).sources.first { $0.id == id }
}

@Suite struct ResolverTests {
    let spotify = EndpointID.app("com.spotify.client")

    @Test func untouchedAppIsLeftAlone() {
        let source = plan(RoutingState(), environment(), spotify)
        #expect(source?.managed == false)
        #expect(source?.routes.isEmpty == true)
    }

    @Test func volumeChangeMakesAppManaged() {
        var state = RoutingState()
        state.updateSource(spotify) { $0.volume = 0.5 }
        let source = plan(state, environment(), spotify)
        #expect(source?.managed == true)
        #expect(source?.routes == [RoutePlan(deviceUID: "speakers", gain: 0.5)])
    }

    @Test func mutedAppIsCapturedButPlayedNowhere() {
        var state = RoutingState()
        state.updateSource(spotify) { $0.muted = true }
        let source = plan(state, environment(), spotify)
        #expect(source?.managed == true)
        #expect(source?.routes.isEmpty == true)
    }

    @Test func oneSourceFansOutToSeveralDestinations() {
        var state = RoutingState()
        state.toggleRoute(from: spotify, kind: .app, to: .device("airpods"))
        state.toggleRoute(from: spotify, kind: .app, to: .device("CrosspointFeed:0"))
        let source = plan(state, environment(), spotify)
        #expect(source?.routes.map(\.deviceUID) == ["CrosspointFeed:0", "airpods", "speakers"])
    }

    @Test func primaryFollowsPriorityAndFallsThroughWhenDeviceDies() {
        var state = RoutingState()
        state.outputPriority = ["airpods", "focusrite", "speakers"]
        state.updateSource(spotify) { $0.volume = 0.8 }
        var world = environment()
        #expect(plan(state, world, spotify)?.routes.first?.deviceUID == "airpods")

        world.outputs.removeAll { $0.uid == "airpods" }
        #expect(plan(state, world, spotify)?.routes.first?.deviceUID == "focusrite")

        world.outputs.removeAll { $0.uid == "focusrite" }
        #expect(plan(state, world, spotify)?.routes.first?.deviceUID == "speakers")
    }

    @Test func routeToMissingDeviceGoesDormantAndComesBack() {
        var state = RoutingState()
        state.toggleRoute(from: spotify, kind: .app, to: .primaryOutput)   // off
        state.toggleRoute(from: spotify, kind: .app, to: .device("airpods"))
        var world = environment()
        world.outputs.removeAll { $0.uid == "airpods" }
        #expect(plan(state, world, spotify)?.routes.isEmpty == true)
        #expect(plan(state, environment(), spotify)?.routes.map(\.deviceUID) == ["airpods"])
    }

    @Test func primaryPlusExplicitSameDeviceIsNotDoubled() {
        var state = RoutingState()
        state.outputPriority = ["speakers"]
        state.toggleRoute(from: spotify, kind: .app, to: .device("speakers"))
        var world = environment()
        world.defaultOutputUID = "airpods"   // so the app has to be replayed by us
        let source = plan(state, world, spotify)
        #expect(source?.routes == [RoutePlan(deviceUID: "speakers", gain: 1)])
    }

    @Test func appOnNonDefaultPrimaryIsManaged() {
        var state = RoutingState()
        state.outputPriority = ["airpods"]
        let source = plan(state, environment(), spotify)
        #expect(source?.managed == true)
        #expect(source?.routes.map(\.deviceUID) == ["airpods"])
    }

    @Test func inputsAreOnlyOpenedWhenRouted() {
        var state = RoutingState()
        #expect(plan(state, environment(), .primaryInput)?.managed == false)
        state.toggleRoute(from: .primaryInput, kind: .input, to: .device("CrosspointFeed:0"))
        let source = plan(state, environment(), .primaryInput)
        #expect(source?.managed == true)
        #expect(source?.captureDeviceUID == "builtin-mic")
    }

    @Test func primaryMicNeverResolvesToVirtualMic() {
        var state = RoutingState()
        state.inputPriority = ["CrosspointMic:0", "airpods", "builtin-mic"]
        let resolved = Resolver.resolve(state: state, environment: environment())
        #expect(resolved.primaryInputUID == "airpods")
    }

    @Test func virtualMicCannotFeedItself() {
        var state = RoutingState()
        let mic = EndpointID.device("CrosspointMic:0")
        state.toggleRoute(from: mic, kind: .input, to: .device("CrosspointFeed:0"))
        state.toggleRoute(from: mic, kind: .input, to: .device("speakers"))
        #expect(plan(state, environment(), mic)?.routes.map(\.deviceUID) == ["speakers"])
    }

    @Test func enforcementAsksForDefaultOnlyWhenItDiffers() {
        var state = RoutingState()
        state.outputPriority = ["focusrite", "speakers"]
        state.inputPriority = ["CrosspointMic:0", "builtin-mic"]
        #expect(Resolver.resolve(state: state, environment: environment()).desiredDefaultOutputUID == nil)

        state.enforceDefaultOutput = true
        state.enforceDefaultInput = true
        var resolved = Resolver.resolve(state: state, environment: environment())
        #expect(resolved.desiredDefaultOutputUID == "focusrite")
        #expect(resolved.desiredDefaultInputUID == "CrosspointMic:0")

        var world = environment()
        world.defaultOutputUID = "focusrite"
        world.defaultInputUID = "CrosspointMic:0"
        resolved = Resolver.resolve(state: state, environment: world)
        #expect(resolved.desiredDefaultOutputUID == nil)
        #expect(resolved.desiredDefaultInputUID == nil)
    }

    @Test func destinationVolumeAndMuteScaleRoutes() {
        var state = RoutingState()
        state.toggleRoute(from: spotify, kind: .app, to: .device("airpods"))
        state.updateDestination(.device("airpods")) { $0.volume = 0.5 }
        state.updateDestination(.primaryOutput) { $0.muted = true }
        let routes = plan(state, environment(), spotify)?.routes
        #expect(routes == [RoutePlan(deviceUID: "airpods", gain: 0.5), RoutePlan(deviceUID: "speakers", gain: 0)])
    }
}

@Suite struct RoutingStateTests {
    @Test func togglingBackToDefaultDropsTheEntry() {
        var state = RoutingState()
        let app = EndpointID.app("x")
        state.toggleRoute(from: app, kind: .app, to: .device("a"))
        #expect(state.sources[app] != nil)
        state.toggleRoute(from: app, kind: .app, to: .device("a"))
        #expect(state.sources[app] == nil)
    }

    @Test func volumeIsClamped() {
        var state = RoutingState()
        state.updateSource(.app("x")) { $0.volume = 9 }
        #expect(state.settings(for: .app("x")).volume == RoutingState.maxVolume)
    }

    @Test func noteDevicesAppendsOnlyNewOnes() {
        var state = RoutingState()
        state.outputPriority = ["b"]
        let first = state.noteDevices(outputs: ["a", "b"], inputs: ["m"])
        #expect(first)
        #expect(state.outputPriority == ["b", "a"])
        let second = state.noteDevices(outputs: ["a"], inputs: ["m"])
        #expect(!second)
    }

    @Test func survivesARoundTripThroughDisk() throws {
        var state = RoutingState()
        state.toggleRoute(from: .app("x"), kind: .app, to: .device("a"))
        state.updateSource(.primaryInput) { $0.channelMode = .left }
        state.enforceDefaultInput = true
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("crosspoint-test-\(UUID().uuidString)/state.json")
        let store = StateStore(url: url)
        store.save(state, after: 5)
        store.flush()
        #expect(store.load() == state)
        let json = try #require(String(data: Data(contentsOf: url), encoding: .utf8))
        #expect(json.contains("\"app:x\""))
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

@Suite struct AppNamingTests {
    @Test func helperBelongsToOutermostBundle() {
        let path = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/1/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
        #expect(AppNaming.identify(ProcessFacts(executablePath: path)) == .bundle(path: "/Applications/Google Chrome.app"))
    }

    @Test func vanillaMinecraftIsMinecraft() {
        let facts = ProcessFacts(
            executablePath: "/Users/x/Library/Application Support/minecraft/runtime/java-runtime-delta/mac-os-arm64/java-runtime-delta/jre.bundle/Contents/Home/bin/java",
            arguments: ["java", "-Xdock:icon=/tmp/minecraft.icns", "-Xdock:name=Minecraft", "-Xmx2G", "-cp", "a.jar:b.jar",
                        "net.minecraft.client.main.Main", "--version", "1.21.4"])
        #expect(AppNaming.identify(facts) == .named(key: "minecraft", name: "Minecraft", iconPath: "/tmp/minecraft.icns"))
    }

    @Test func minecraftFromALauncherWithBundledJavaIsStillMinecraft() {
        let facts = ProcessFacts(
            executablePath: "/Applications/Prism Launcher.app/Contents/Resources/jre/bin/java",
            arguments: ["java", "-Xms512m", "-Duser.language=en", "-cp", "NewLaunch.jar", "org.prismlauncher.EntryPoint"])
        #expect(AppNaming.identify(facts) == .named(key: "minecraft", name: "Minecraft", iconPath: nil))
    }

    @Test func otherJavaProgramsUseDockNameOrJar() {
        #expect(AppNaming.identify(ProcessFacts(executablePath: "/usr/bin/java",
                                                arguments: ["java", "-Xdock:name=Ghidra", "ghidra.Main"]))
            == .named(key: "java:ghidra", name: "Ghidra", iconPath: nil))
        #expect(AppNaming.identify(ProcessFacts(executablePath: "/usr/bin/java",
                                                arguments: ["java", "-Xmx1G", "-jar", "/opt/my-cool_app-1.2.3.jar"]))
            == .named(key: "java:my cool app", name: "My Cool App", iconPath: nil))
        #expect(AppNaming.identify(ProcessFacts(executablePath: "/usr/bin/java",
                                                arguments: ["java", "-cp", "x.jar", "com.example.Player"]))
            == .named(key: "java:com.example.player", name: "Player", iconPath: nil))
    }

    @Test func javaInsideAnAppWithoutUsefulArgumentsFallsBackToTheApp() {
        let facts = ProcessFacts(executablePath: "/Applications/Tool.app/Contents/jre/bin/java", arguments: [])
        #expect(AppNaming.identify(facts) == .bundle(path: "/Applications/Tool.app"))
    }

    @Test func wineGamesAreNamedAfterTheirExe() {
        let facts = ProcessFacts(
            executablePath: "/Users/x/Applications/CrossOver/wine64-preloader",
            arguments: ["wine64-preloader", "C:\\Program Files\\Deep Rock Galactic\\FSD-Win64-Shipping.exe"])
        #expect(AppNaming.identify(facts) == .named(key: "wine:fsd win64 shipping", name: "FSD Win64 Shipping", iconPath: nil))
    }

    @Test func systemXPCServicesAreHelpers() {
        let path = "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU"
        #expect(AppNaming.identify(ProcessFacts(executablePath: path)) == .helper(fallbackName: "com.apple.WebKit.GPU"))
        #expect(AppNaming.identify(ProcessFacts(executablePath: "/opt/homebrew/bin/mpv", arguments: ["mpv", "a.mp3"]))
            == .helper(fallbackName: "mpv"))
    }

    @Test func bareSteamGamesAreNamedAfterTheirFolder() {
        let base = "/Users/x/Library/Application Support/Steam/steamapps/common/"
        #expect(AppNaming.identify(ProcessFacts(executablePath: base + "Terraria/Terraria.bin.osx"))
            == .named(key: "steam:terraria", name: "Terraria", iconPath: nil))
        #expect(AppNaming.identify(ProcessFacts(executablePath: base + "Hades/Hades.app/Contents/MacOS/Hades"))
            == .bundle(path: base + "Hades/Hades.app"))
    }
}

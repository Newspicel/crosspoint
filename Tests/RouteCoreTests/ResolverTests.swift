import Foundation
import Testing
@testable import RouteCore

/// Discord as a destination: what it records from the virtual mic.
private let discordIn = EndpointID.listener("com.hnc.Discord")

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
    environment.virtualMic = VirtualMic(feedUID: "CrosspointFeed:0", microphoneUID: "CrosspointMic:0",
                                        name: "Crosspoint Mic", slots: 8)
    environment.listeners = [ListeningApp(id: discordIn, name: "Discord")]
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

    /// The platform can hear an app start before it is listed; its routes
    /// have to be in the plan already.
    @Test func configuredAppThatIsNotListedStillHasItsRoutes() {
        let discord = EndpointID.app("com.hnc.Discord")
        var state = RoutingState()
        state.toggleRoute(from: discord, kind: .app, to: .device("airpods"))
        state.toggleRoute(from: discord, kind: .app, to: .primaryOutput)
        state.updateSource(.app("com.apple.Music")) { $0.lastKnownName = "Music" }   // nothing set: left out
        let resolved = Resolver.resolve(state: state, environment: environment())
        let source = resolved.sources.first { $0.id == discord }
        #expect(source?.managed == true)
        #expect(source?.routes.map(\.deviceUID) == ["airpods"])
        #expect(!resolved.sources.contains { $0.id == .app("com.apple.Music") })
    }

    @Test func oneSourceFansOutToSeveralDestinations() {
        var state = RoutingState()
        state.toggleRoute(from: spotify, kind: .app, to: .device("airpods"))
        state.toggleRoute(from: spotify, kind: .app, to: discordIn)
        let source = plan(state, environment(), spotify)
        #expect(source?.routes.map(\.deviceUID) == ["CrosspointFeed:0", "airpods", "speakers"])
        #expect(source?.routes.map(\.listener) == [discordIn, nil, nil])
    }

    @Test func primaryFollowsPriorityAndFallsThroughWhenDeviceDies() {
        var state = RoutingState()
        state.outputPriority = ["airpods", "focusrite", "speakers"]
        state.enforceDefaultOutput = true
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
        state.enforceDefaultOutput = true
        state.toggleRoute(from: spotify, kind: .app, to: .device("speakers"))
        var world = environment()
        world.defaultOutputUID = "airpods"   // so the app has to be replayed by us
        let source = plan(state, world, spotify)
        #expect(source?.routes == [RoutePlan(deviceUID: "speakers", gain: 1)])
    }

    @Test func withoutEnforcementPrimaryIsTheSystemDefault() {
        // The volume keys act on the system default, so that is where
        // "Primary" has to play, whatever the list says.
        var state = RoutingState()
        state.outputPriority = ["airpods", "focusrite", "speakers"]
        state.inputPriority = ["airpods", "builtin-mic"]
        let resolved = Resolver.resolve(state: state, environment: environment())
        #expect(resolved.primaryOutputUID == "speakers")
        #expect(resolved.primaryInputUID == "builtin-mic")
        #expect(plan(state, environment(), spotify)?.managed == false)
    }

    @Test func systemDefaultOnAVirtualMicDoesNotBecomePrimaryMic() {
        var state = RoutingState()
        state.inputPriority = ["airpods", "builtin-mic"]
        var world = environment()
        world.defaultInputUID = "CrosspointMic:0"
        #expect(Resolver.resolve(state: state, environment: world).primaryInputUID == "airpods")
    }

    @Test func appOnNonDefaultPrimaryIsManaged() {
        var state = RoutingState()
        state.enforceDefaultOutput = true
        state.outputPriority = ["airpods"]
        let source = plan(state, environment(), spotify)
        #expect(source?.managed == true)
        #expect(source?.routes.map(\.deviceUID) == ["airpods"])
    }

    @Test func inputsAreOnlyOpenedWhenRouted() {
        var state = RoutingState()
        #expect(plan(state, environment(), .primaryInput)?.managed == false)
        state.toggleRoute(from: .primaryInput, kind: .input, to: discordIn)
        let source = plan(state, environment(), .primaryInput)
        #expect(source?.managed == true)
        #expect(source?.captureDeviceUID == "builtin-mic")
    }

    @Test func primaryMicNeverResolvesToVirtualMic() {
        var state = RoutingState()
        state.inputPriority = ["CrosspointMic:0", "airpods", "builtin-mic"]
        state.enforceDefaultInput = true
        let resolved = Resolver.resolve(state: state, environment: environment())
        #expect(resolved.primaryInputUID == "airpods")
    }

    @Test func anAppOnlyHearsUsWhileItIsListening() {
        var state = RoutingState()
        state.toggleRoute(from: spotify, kind: .app, to: discordIn)
        var world = environment()
        #expect(plan(state, world, spotify)?.routes.contains { $0.listener == discordIn } == true)

        // Discord leaves the call: the pin stays, the route sleeps.
        world.listeners = []
        #expect(plan(state, world, spotify)?.routes.contains { $0.listener != nil } == false)
        #expect(state.isRouted(spotify, kind: .app, to: discordIn))

        // Without the driver nothing can be sent to an app at all.
        world = environment()
        world.virtualMic = nil
        #expect(plan(state, world, spotify)?.routes.contains { $0.listener != nil } == false)
    }

    @Test func twoListeningAppsGetSeparateMixes() {
        var state = RoutingState()
        let teamSpeakIn = EndpointID.listener("com.teamspeak.TeamSpeak3")
        var world = environment()
        world.listeners.append(ListeningApp(id: teamSpeakIn, name: "TeamSpeak 3"))
        state.toggleRoute(from: spotify, kind: .app, to: discordIn)
        state.toggleRoute(from: .primaryInput, kind: .input, to: teamSpeakIn)
        #expect(plan(state, world, spotify)?.routes.compactMap(\.listener) == [discordIn])
        #expect(plan(state, world, .primaryInput)?.routes.compactMap(\.listener) == [teamSpeakIn])
    }

    @Test func theVirtualMicIsNeverASource() {
        let resolved = Resolver.resolve(state: RoutingState(), environment: environment())
        #expect(!resolved.sources.contains { $0.id == .device("CrosspointMic:0") })
    }

    @Test func enforcementAsksForDefaultOnlyWhenItDiffers() {
        var state = RoutingState()
        state.outputPriority = ["focusrite", "speakers"]
        state.inputPriority = ["airpods", "builtin-mic"]
        #expect(Resolver.resolve(state: state, environment: environment()).desiredDefaultOutputUID == nil)

        state.enforceDefaultOutput = true
        state.enforceDefaultInput = true
        var resolved = Resolver.resolve(state: state, environment: environment())
        #expect(resolved.desiredDefaultOutputUID == "focusrite")
        #expect(resolved.desiredDefaultInputUID == "airpods")

        var world = environment()
        world.defaultOutputUID = "focusrite"
        world.defaultInputUID = "airpods"
        resolved = Resolver.resolve(state: state, environment: world)
        #expect(resolved.desiredDefaultOutputUID == nil)
        #expect(resolved.desiredDefaultInputUID == nil)
    }

    @Test func aVirtualMicOnlyBecomesTheSystemInputThroughItsOwnSwitch() {
        var state = RoutingState()
        // Even if an old document still lists it, the list never picks it.
        state.inputPriority = ["CrosspointMic:0", "builtin-mic", "airpods"]
        state.enforceDefaultInput = true
        var world = environment()
        world.defaultInputUID = "airpods"
        #expect(Resolver.resolve(state: state, environment: world).desiredDefaultInputUID == "builtin-mic")

        state.virtualMicIsSystemInput = true
        let resolved = Resolver.resolve(state: state, environment: world)
        #expect(resolved.desiredDefaultInputUID == "CrosspointMic:0")
        // The row that follows the system input is still a real microphone.
        #expect(resolved.primaryInputUID == "builtin-mic")

        world.defaultInputUID = "CrosspointMic:0"
        #expect(Resolver.resolve(state: state, environment: world).desiredDefaultInputUID == nil)
    }

    @Test func destinationVolumeAndMuteScaleRoutes() {
        var state = RoutingState()
        state.toggleRoute(from: spotify, kind: .app, to: .device("airpods"))
        state.updateDestination(.device("airpods")) { $0.volume = 0.5 }
        state.updateDestination(.device("speakers")) { $0.muted = true }
        let routes = plan(state, environment(), spotify)?.routes
        #expect(routes == [RoutePlan(deviceUID: "airpods", gain: 0.5), RoutePlan(deviceUID: "speakers", gain: 0)])
    }

    // The system output's column is the device itself: its software volume
    // has to reach apps that are simply left on "wherever the system plays".

    @Test func softwareVolumeOfTheSystemOutputScalesAppsLeftOnTheDefault() {
        var state = RoutingState()
        state.updateDestination(.device("speakers")) { $0.volume = 0.5 }
        let source = plan(state, environment(), spotify)
        #expect(source?.managed == true)
        #expect(source?.routes == [RoutePlan(deviceUID: "speakers", gain: 0.5)])
    }

    @Test func softwareMuteOfTheSystemOutputSilencesAppsLeftOnTheDefault() {
        var state = RoutingState()
        state.updateDestination(.device("speakers")) { $0.muted = true }
        let source = plan(state, environment(), spotify)
        #expect(source?.managed == true)
        #expect(source?.routes == [RoutePlan(deviceUID: "speakers", gain: 0)])
    }

    // The system microphone is one row that stands for "the system input"
    // and for the device behind it. It is recorded once.

    @Test func theSystemMicrophoneIsRecordedOnceEvenWhenPinnedBothWays() {
        var state = RoutingState()
        state.toggleRoute(from: .primaryInput, kind: .input, to: discordIn)
        state.toggleRoute(from: .device("builtin-mic"), kind: .input, to: discordIn)
        let resolved = Resolver.resolve(state: state, environment: environment())
        let recording = resolved.sources.filter { $0.captureDeviceUID == "builtin-mic" }
        #expect(recording.map(\.id) == [.primaryInput])
        #expect(recording.first?.routes == [RoutePlan(deviceUID: "CrosspointFeed:0", listener: discordIn, gain: 1)])
    }

    @Test func aPinMadeOnTheDeviceIsCarriedByTheSystemMicrophoneRow() {
        var state = RoutingState()
        state.toggleRoute(from: .device("builtin-mic"), kind: .input, to: discordIn)
        let source = plan(state, environment(), .primaryInput)
        #expect(source?.managed == true)
        #expect(source?.routes.compactMap(\.listener) == [discordIn])
        #expect(plan(state, environment(), .device("builtin-mic")) == nil)
    }

    @Test func mutingTheSystemMicrophoneRowSilencesPinsMadeOnTheDevice() {
        var state = RoutingState()
        state.toggleRoute(from: .device("builtin-mic"), kind: .input, to: discordIn)
        state.updateSource(.primaryInput) { $0.muted = true }
        let resolved = Resolver.resolve(state: state, environment: environment())
        #expect(resolved.sources.filter { $0.captureDeviceUID == "builtin-mic" }.allSatisfy { $0.routes.isEmpty })
    }

    @Test func aMicrophoneThatIsNotTheSystemInputKeepsItsOwnRow() {
        var state = RoutingState()
        state.toggleRoute(from: .device("airpods"), kind: .input, to: discordIn)
        #expect(plan(state, environment(), .device("airpods"))?.managed == true)
        #expect(plan(state, environment(), .primaryInput)?.managed == false)
    }
}

@Suite struct DisabledDeviceTests {
    let spotify = EndpointID.app("com.spotify.client")

    @Test func disabledOutputIsNeverPrimaryEvenAtTheTopOfTheList() {
        var state = RoutingState()
        state.outputPriority = ["airpods", "focusrite", "speakers"]
        state.enforceDefaultOutput = true
        state.setEnabled(false, uid: "airpods", input: false)
        #expect(Resolver.resolve(state: state, environment: environment()).primaryOutputUID == "focusrite")
    }

    @Test func routeToADisabledOutputGoesDormantAndReturnsWhenEnabled() {
        var state = RoutingState()
        state.toggleRoute(from: spotify, kind: .app, to: .device("airpods"))
        state.setEnabled(false, uid: "airpods", input: false)
        // Only the system default is left, so the app is not even captured.
        #expect(plan(state, environment(), spotify)?.managed == false)
        state.setEnabled(true, uid: "airpods", input: false)
        #expect(plan(state, environment(), spotify)?.routes.map(\.deviceUID) == ["airpods", "speakers"])
    }

    @Test func systemDefaultIsMovedOffADisabledOutputWithoutEnforcement() {
        var state = RoutingState()
        state.outputPriority = ["focusrite", "speakers", "airpods"]
        state.setEnabled(false, uid: "speakers", input: false)   // the current system default
        let resolved = Resolver.resolve(state: state, environment: environment())
        #expect(state.enforceDefaultOutput == false)
        #expect(resolved.desiredDefaultOutputUID == "focusrite")
    }

    @Test func enabledDefaultIsLeftAloneWithoutEnforcement() {
        var state = RoutingState()
        state.outputPriority = ["focusrite", "speakers"]
        state.setEnabled(false, uid: "airpods", input: false)
        #expect(Resolver.resolve(state: state, environment: environment()).desiredDefaultOutputUID == nil)
    }

    @Test func disabledInputIsNotRecordedAndNotPrimary() {
        var state = RoutingState()
        state.inputPriority = ["airpods", "builtin-mic"]
        state.toggleRoute(from: .device("airpods"), kind: .input, to: .device("speakers"))
        state.setEnabled(false, uid: "airpods", input: true)
        let resolved = Resolver.resolve(state: state, environment: environment())
        #expect(resolved.primaryInputUID == "builtin-mic")
        #expect(!resolved.sources.contains { $0.id == .device("airpods") })
        // The same device stays usable as an output.
        #expect(Resolver.primaryOutput(state: state, environment: environment()) != nil)
        #expect(state.isEnabled("airpods", input: false))
    }

    @Test func systemDefaultIsMovedOffADisabledInput() {
        var state = RoutingState()
        state.inputPriority = ["builtin-mic", "airpods"]
        state.setEnabled(false, uid: "builtin-mic", input: true)   // the current system default
        #expect(Resolver.resolve(state: state, environment: environment()).desiredDefaultInputUID == "airpods")
    }

    @Test func nothingIsRequestedWhenEveryDeviceIsDisabled() {
        var state = RoutingState()
        for uid in ["speakers", "airpods", "focusrite"] { state.setEnabled(false, uid: uid, input: false) }
        let resolved = Resolver.resolve(state: state, environment: environment())
        #expect(resolved.primaryOutputUID == nil)
        #expect(resolved.desiredDefaultOutputUID == nil)
    }

    @Test func aSwitchedOffMicrophoneIsLockedForOtherApps() {
        // AirPods are two devices in Core Audio, one per direction.
        var world = environment()
        world.outputs.removeAll { $0.uid == "airpods" }
        world.inputs.removeAll { $0.uid == "airpods" }
        world.outputs.append(DeviceInfo(uid: "airpods:output", name: "AirPods", kind: .bluetooth, outputChannels: 2))
        world.inputs.append(DeviceInfo(uid: "airpods:input", name: "AirPods", kind: .bluetooth, inputChannels: 1))

        var state = RoutingState()
        state.setEnabled(false, uid: "airpods:input", input: true)
        let resolved = Resolver.resolve(state: state, environment: world)
        #expect(resolved.lockedDeviceUIDs == ["airpods:input"])
    }

    @Test func aDeviceWithBothSidesIsOnlyLockedWhenBothAreOff() {
        // The Focusrite plays and records as one device: locking it for its
        // microphone would take its speakers away from every app as well.
        var state = RoutingState()
        var world = environment()
        world.inputs.append(DeviceInfo(uid: "focusrite", name: "Focusrite 2i2", kind: .usb, inputChannels: 2, outputChannels: 2))
        state.setEnabled(false, uid: "focusrite", input: true)
        #expect(Resolver.resolve(state: state, environment: world).lockedDeviceUIDs.isEmpty)
        state.setEnabled(false, uid: "focusrite", input: false)
        #expect(Resolver.resolve(state: state, environment: world).lockedDeviceUIDs == ["focusrite"])
    }

    @Test func lockingCanBeTurnedOffAndNeverTouchesVirtualMics() {
        var state = RoutingState()
        state.setEnabled(false, uid: "builtin-mic", input: true)
        state.setEnabled(false, uid: "CrosspointMic:0", input: true)
        #expect(Resolver.resolve(state: state, environment: environment()).lockedDeviceUIDs == ["builtin-mic"])
        state.blockDisabledDevices = false
        #expect(Resolver.resolve(state: state, environment: environment()).lockedDeviceUIDs.isEmpty)
    }

    @Test func documentsFromBeforeThisSettingStillLoad() throws {
        let old = """
        {"enforceDefaultInput":true,"enforceDefaultOutput":false,"destinations":{},
         "inputPriority":["m"],"outputPriority":["a","b"],
         "sources":{"app:x":{"volume":0.5,"muted":false,"channelMode":"stereo","hidden":false}}}
        """
        let state = try JSONDecoder().decode(RoutingState.self, from: Data(old.utf8))
        #expect(state.outputPriority == ["a", "b"])
        #expect(state.enforceDefaultInput)
        #expect(state.settings(for: .app("x")).volume == 0.5)
        #expect(state.disabledOutputs.isEmpty && state.disabledInputs.isEmpty)
        #expect(state.blockDisabledDevices)
        #expect(state.knownListeners.isEmpty)
        #expect(!state.levelMeters)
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

    @Test func namesOfDevicesAreKeptForWhenTheyAreUnplugged() throws {
        var state = RoutingState()
        let noted = state.rememberDeviceNames(environment().outputs + environment().inputs)
        #expect(noted)
        #expect(state.deviceNames["focusrite"] == "Focusrite 2i2")
        #expect(state.deviceNames["builtin-mic"] == "MacBook Pro Microphone")
        // Our own virtual devices are never on a list that would show them.
        #expect(state.deviceNames["CrosspointMic:0"] == nil)
        // Nothing new: nothing to save.
        let notedAgain = state.rememberDeviceNames(environment().outputs)
        #expect(!notedAgain)

        let reloaded = try JSONDecoder().decode(RoutingState.self, from: JSONEncoder().encode(state))
        #expect(reloaded.deviceNames == state.deviceNames)
        let old = try JSONDecoder().decode(RoutingState.self, from: Data("{}".utf8))
        #expect(old.deviceNames.isEmpty)
    }

    @Test func aFileThatCannotBeReadIsKeptNotOverwritten() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("crosspoint-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("state.json")
        let damaged = Data("{\"sources\": 12".utf8)
        try damaged.write(to: url)

        let store = StateStore(url: url)
        #expect(store.load() == RoutingState())
        store.save(RoutingState(), after: 0)
        store.flush()
        #expect(try Data(contentsOf: folder.appendingPathComponent("state.unreadable.json")) == damaged)
    }

    @Test func flushDoesNotRepeatASaveThatWasAlreadyWritten() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("crosspoint-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("state.json")
        let store = StateStore(url: url)
        store.save(RoutingState(), after: 0)
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: url.path), Date() < deadline { usleep(5_000) }
        try #require(FileManager.default.fileExists(atPath: url.path))
        try FileManager.default.removeItem(at: url)

        store.flush()
        #expect(!FileManager.default.fileExists(atPath: url.path))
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

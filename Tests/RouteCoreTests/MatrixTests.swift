import Foundation
import Testing
@testable import RouteCore

private let spotify = EndpointID.app("com.spotify.client")

private func world(input: String = "builtin-mic", output: String = "speakers") -> Environment {
    var environment = Environment()
    environment.outputs = [
        DeviceInfo(uid: "speakers", name: "MacBook Pro Speakers", kind: .builtIn, outputChannels: 2),
        DeviceInfo(uid: "airpods", name: "AirPods", kind: .bluetooth, outputChannels: 2),
        DeviceInfo(uid: "display", name: "Studio Display", kind: .display, outputChannels: 2),
    ]
    environment.inputs = [
        DeviceInfo(uid: "builtin-mic", name: "MacBook Pro Microphone", kind: .builtIn, inputChannels: 1),
        DeviceInfo(uid: "airpods", name: "AirPods", kind: .bluetooth, inputChannels: 1),
        DeviceInfo(uid: "CrosspointMic:0", name: "Crosspoint Mic", kind: .virtual, inputChannels: 2, isCrosspointBus: true),
    ]
    environment.defaultOutputUID = output
    environment.defaultInputUID = input
    environment.apps = [AppDescriptor(id: spotify, name: "Spotify", isPlaying: true)]
    return environment
}

/// The matrix as the panel would lay it out for this state and world.
private struct Layout {
    var plan: RoutingPlan
    var rows: [MatrixRow]
    var columns: [MatrixColumn]

    init(_ state: RoutingState, _ environment: Environment) {
        plan = Resolver.resolve(state: state, environment: environment)
        rows = Matrix.inputRows(state: state, environment: environment, plan: plan)
        columns = Matrix.deviceColumns(state: state, environment: environment, plan: plan)
    }

    func row(_ uid: String) -> MatrixRow { rows.first { $0.deviceUID == uid }! }
    func column(_ uid: String) -> MatrixColumn { columns.first { $0.deviceUID == uid }! }

    /// Whether the microphone behind `row` is really played on the device behind `column`.
    func plays(_ row: MatrixRow, on column: MatrixColumn) -> Bool {
        plan.sources.contains { source in
            source.captureDeviceUID == row.deviceUID
                && source.routes.contains { $0.deviceUID == column.deviceUID && $0.listener == nil && $0.gain > 0 }
        }
    }
}

// A microphone row against a device column, as the tests read best. The app
// passes the endpoints of its own rows and columns to the same functions.
private extension RoutingState {
    func pinGain(from row: MatrixRow, to column: MatrixColumn) -> Double? {
        pinGain(sources: row.endpoints, kind: .input, destinations: column.endpoints)
    }

    mutating func togglePin(from row: MatrixRow, to column: MatrixColumn) {
        togglePin(sources: row.endpoints, kind: .input, destinations: column.endpoints)
    }

    mutating func setPinGain(_ gain: Double, from row: MatrixRow, to column: MatrixColumn) {
        setPinGain(gain, sources: row.endpoints, kind: .input, destinations: column.endpoints)
    }
}

@Suite struct MatrixTests {
    @Test func theSystemMicrophoneIsOneRowThatAlsoStandsForItsDevice() {
        let layout = Layout(RoutingState(), world())
        #expect(layout.rows.map(\.id) == [.primaryInput, .device("airpods")])
        #expect(layout.rows[0].isSystemDefault && layout.rows[0].deviceUID == "builtin-mic")
        #expect(layout.rows[0].endpoints == [.primaryInput, .device("builtin-mic")])
        #expect(layout.rows[1].endpoints == [.device("airpods")])
    }

    @Test func theSystemOutputComesFirstAndAlsoStandsForItsDevice() {
        let layout = Layout(RoutingState(), world(output: "airpods"))
        #expect(layout.columns.map(\.id) == [.device("airpods"), .device("speakers"), .device("display")])
        #expect(layout.columns[0].isSystemDefault)
        #expect(layout.columns[0].endpoints == [.primaryOutput, .device("airpods")])
        #expect(layout.columns[1].endpoints == [.device("speakers")])
    }

    @Test func aNewPinOnTheSystemsRowAndColumnFollowsTheSystem() {
        var state = RoutingState()
        let layout = Layout(state, world())
        state.togglePin(from: layout.row("builtin-mic"), to: layout.column("speakers"))
        #expect(state.isRouted(.primaryInput, kind: .input, to: .primaryOutput))
        // The same pin, looked at after the system moved to other devices.
        let moved = Layout(state, world(input: "airpods", output: "display"))
        #expect(moved.plays(moved.row("airpods"), on: moved.column("display")))
        #expect(state.pinGain(from: moved.row("airpods"), to: moved.column("display")) == 1)
    }

    @Test func aPinOnAnyOtherDeviceStaysOnThatDevice() {
        var state = RoutingState()
        let layout = Layout(state, world())
        state.togglePin(from: layout.row("airpods"), to: layout.column("display"))
        #expect(state.isRouted(.device("airpods"), kind: .input, to: .device("display")))
    }

    @Test func aPinMadeBeforeTheDeviceBecameTheSystemsComesOffWithOneClick() {
        var state = RoutingState()
        let before = Layout(state, world())
        state.togglePin(from: before.row("airpods"), to: before.column("display"))

        let after = Layout(state, world(input: "airpods", output: "display"))
        #expect(after.row("airpods").id == .primaryInput)
        #expect(state.pinGain(from: after.row("airpods"), to: after.column("display")) == 1)
        state.togglePin(from: after.row("airpods"), to: after.column("display"))
        #expect(state.pinGain(from: after.row("airpods"), to: after.column("display")) == nil)
        #expect(state.routes(for: .device("airpods"), kind: .input).isEmpty)
        let cleared = Layout(state, world(input: "airpods", output: "display"))
        #expect(!cleared.plays(cleared.row("airpods"), on: cleared.column("display")))
    }

    /// The property the panel rests on: a crossing shows a pin exactly when
    /// that microphone is played on that device, whichever of its two names
    /// the pin was stored under and wherever the system has moved since.
    @Test func aCrossingShowsAPinExactlyWhenItIsPlayed() {
        let worlds = [world(), world(input: "airpods"), world(output: "display"), world(input: "airpods", output: "airpods")]
        let sources: [EndpointID] = [.primaryInput, .device("builtin-mic"), .device("airpods")]
        let destinations: [EndpointID] = [.primaryOutput, .device("speakers"), .device("airpods"), .device("display")]
        for environment in worlds {
            for source in sources {
                for destination in destinations {
                    var state = RoutingState()
                    state.toggleRoute(from: source, kind: .input, to: destination)
                    // A second pin under another name must not change the answer.
                    for extra in [nil, EndpointID.device("builtin-mic")] {
                        if let extra { state.setRouteGain(1, from: extra, kind: .input, to: .device("airpods")) }
                        let layout = Layout(state, environment)
                        for row in layout.rows {
                            for column in layout.columns {
                                let shown = state.pinGain(from: row, to: column) != nil
                                #expect(shown == layout.plays(row, on: column),
                                        "\(source) to \(destination), row \(row.id), column \(column.id)")
                            }
                        }
                    }
                }
            }
        }
    }

    @Test func theVolumeAColumnShowsIsTheVolumeApplied() {
        for output in ["speakers", "display"] {
            for uid in ["speakers", "display"] {
                var state = RoutingState()
                let layout = Layout(state, world(output: output))
                let column = layout.column(uid)
                state.updateDestination(column.id) { $0.volume = 0.5 }
                if state.pinGain(sources: [spotify], kind: .app, destinations: column.endpoints) == nil {
                    state.togglePin(sources: [spotify], kind: .app, destinations: column.endpoints)
                }
                let played = Resolver.resolve(state: state, environment: world(output: output))
                    .sources.first { $0.id == spotify }?.routes.first { $0.deviceUID == uid }
                #expect(played?.gain == 0.5, "column \(uid) while the system plays on \(output)")
            }
        }
    }

    @Test func changingAPinsLevelReachesEveryNameItIsStoredUnder() {
        var state = RoutingState()
        state.toggleRoute(from: .primaryInput, kind: .input, to: .device("display"))
        state.toggleRoute(from: .device("builtin-mic"), kind: .input, to: .device("display"))
        let layout = Layout(state, world())
        state.setPinGain(0.25, from: layout.row("builtin-mic"), to: layout.column("display"))
        #expect(state.pinGain(from: layout.row("builtin-mic"), to: layout.column("display")) == 0.25)
        let played = Layout(state, world()).plan.sources.first { $0.id == .primaryInput }?.routes
        #expect(played == [RoutePlan(deviceUID: "display", gain: 0.25)])
    }

    @Test func resettingARowClearsEverythingItShows() {
        var state = RoutingState()
        state.toggleRoute(from: .device("builtin-mic"), kind: .input, to: .device("display"))
        state.updateSource(.primaryInput) { $0.volume = 0.5 }
        let layout = Layout(state, world())
        state.resetSources(layout.row("builtin-mic").endpoints)
        #expect(state.sources.isEmpty)
    }

    @Test func documentsFromBeforeDeviceNamesHadTheirOwnPlaceStillShowThem() {
        var state = RoutingState()
        state.toggleRoute(from: .device("yeti"), kind: .input, to: .device("monitors"))
        state.updateSource(.device("yeti")) { $0.lastKnownName = "Yeti" }
        state.updateDestination(.device("monitors")) { $0.lastKnownName = "Monitors" }
        #expect(state.deviceName("yeti") == "Yeti")
        #expect(Layout(state, world()).rows.last?.name == "Yeti")
        #expect(Matrix.unpluggedColumns(state: state, shown: []).first?.name == "Monitors")
        // What was seen since wins over what an older version wrote down.
        state.rememberDeviceNames([DeviceInfo(uid: "yeti", name: "Yeti X")])
        #expect(state.deviceName("yeti") == "Yeti X")
        #expect(state.deviceName("never-seen") == nil)
    }

    @Test func unpluggedDevicesThatHoldPinsKeepTheirRowAndColumn() {
        var state = RoutingState()
        state.toggleRoute(from: .device("yeti"), kind: .input, to: .device("monitors"))
        state.rememberDeviceNames([DeviceInfo(uid: "yeti", name: "Yeti"), DeviceInfo(uid: "monitors", name: "Monitors")])
        let layout = Layout(state, world())
        let row = layout.rows.last
        #expect(row?.id == .device("yeti") && row?.isOnline == false && row?.name == "Yeti")
        let unplugged = Matrix.unpluggedColumns(state: state, shown: layout.columns.map(\.id))
        #expect(unplugged.map(\.id) == [.device("monitors")])
        #expect(unplugged.first?.name == "Monitors" && unplugged.first?.isOnline == false)
        // Names of devices are kept in one place, apart from their settings.
        #expect(state.sources[.device("yeti")]?.lastKnownName == nil)
        #expect(state.destinations[.device("monitors")] == nil)
        // A device that was switched off is hidden, not shown as unplugged.
        state.setEnabled(false, uid: "monitors", input: false)
        #expect(Matrix.unpluggedColumns(state: state, shown: layout.columns.map(\.id)).isEmpty)
    }
}

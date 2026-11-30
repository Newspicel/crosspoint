import Foundation
import Testing
@testable import RouteCore

private let airpods = "CC-22-FE-7F-DB-44:output"

private func world(connected: [String] = ["speakers", airpods], system: String = "speakers") -> Environment {
    let all = [
        DeviceInfo(uid: airpods, name: "AirPods Pro", kind: .bluetooth, outputChannels: 2),
        DeviceInfo(uid: "speakers", name: "MacBook Pro Speakers", kind: .builtIn, outputChannels: 2),
        DeviceInfo(uid: "display", name: "Studio Display", kind: .display, outputChannels: 2),
    ]
    var environment = Environment()
    environment.outputs = all.filter { connected.contains($0.uid) }
    environment.defaultOutputUID = system
    return environment
}

private func listed() -> RoutingState {
    var state = RoutingState()
    state.outputPriority = [airpods, "speakers", "display"]
    state.enforceDefaultOutput = true
    state.rememberDeviceNames(world(connected: [airpods, "speakers", "display"]).outputs)
    return state
}

@Suite struct ChosenOutputTests {
    @Test func anOutputPickedByHandGoesAheadOfTheList() {
        var state = listed()
        #expect(Resolver.resolve(state: state, environment: world(system: airpods)).primaryOutputUID == airpods)
        state.chosenOutputUID = "speakers"
        let plan = Resolver.resolve(state: state, environment: world(system: airpods))
        #expect(plan.primaryOutputUID == "speakers")
        // macOS is moved there too.
        #expect(plan.desiredDefaultOutputUID == "speakers")
    }

    @Test func aPickThatIsNotConnectedLeavesTheListInCharge() {
        var state = listed()
        state.chosenOutputUID = "display"
        #expect(Resolver.resolve(state: state, environment: world()).primaryOutputUID == airpods)
    }

    @Test func withoutKeepingToTheListThePickIsNotUsed() {
        var state = listed()
        state.enforceDefaultOutput = false
        state.chosenOutputUID = "speakers"
        // macOS decides; Crosspoint follows.
        let plan = Resolver.resolve(state: state, environment: world(system: airpods))
        #expect(plan.primaryOutputUID == airpods)
        #expect(plan.desiredDefaultOutputUID == nil)
    }

    @Test func thePickHoldsWhileNothingChanges() {
        var state = listed()
        state.chosenOutputUID = "speakers"
        let dropped = state.reviewChosenOutput(connected: ["speakers", airpods], appeared: [])
        #expect(!dropped)
        #expect(state.chosenOutputUID == "speakers")
    }

    @Test func thePickIsDroppedWhenItsDeviceGoesAway() {
        var state = listed()
        state.chosenOutputUID = "display"
        let result1 = state.reviewChosenOutput(connected: ["speakers"], appeared: [])
        #expect(result1)
        #expect(state.chosenOutputUID == nil)
    }

    @Test func puttingInHeadphonesTheListRanksHigherTakesOverAgain() {
        var state = listed()
        state.chosenOutputUID = "speakers"
        let result2 = state.reviewChosenOutput(connected: ["speakers", airpods], appeared: [airpods])
        #expect(result2)
        #expect(state.chosenOutputUID == nil)
    }

    @Test func somethingLowerOnTheListConnectingChangesNothing() {
        var state = listed()
        state.chosenOutputUID = "speakers"
        let result3 = state.reviewChosenOutput(connected: ["speakers", "display"], appeared: ["display"])
        #expect(!result3)
        // Nor does a higher one that is switched off.
        state.setEnabled(false, uid: airpods, input: false)
        let result4 = state.reviewChosenOutput(connected: ["speakers", airpods], appeared: [airpods])
        #expect(!result4)
        #expect(state.chosenOutputUID == "speakers")
    }

    @Test func thePickIsDroppedWhenTheListNoLongerDecides() {
        var state = listed()
        state.chosenOutputUID = "speakers"
        state.enforceDefaultOutput = false
        let result5 = state.reviewChosenOutput(connected: ["speakers"], appeared: [])
        #expect(result5)
    }

    @Test func knownBluetoothOutputsThatAreNotConnectedCanBeAskedToConnect() {
        var state = listed()
        #expect(state.connectableOutputs(connected: ["speakers"]).map(\.uid) == [airpods])
        #expect(state.connectableOutputs(connected: ["speakers"]).first?.name == "AirPods Pro")
        // Connected already, or switched off: nothing to offer. A display
        // cannot be told to connect at all.
        #expect(state.connectableOutputs(connected: ["speakers", airpods]).isEmpty)
        state.setEnabled(false, uid: airpods, input: false)
        #expect(state.connectableOutputs(connected: ["speakers"]).isEmpty)
    }

    @Test func onlyBluetoothAddressesCountAsConnectable() {
        #expect(RoutingState.isBluetoothOutput("CC-22-FE-7F-DB-44:output"))
        #expect(!RoutingState.isBluetoothOutput("CC-22-FE-7F-DB-44:input"))
        #expect(!RoutingState.isBluetoothOutput("BuiltInSpeakerDevice"))
        #expect(!RoutingState.isBluetoothOutput("1E6D819E-0000-0000-0621-0104B55D2778"))
        #expect(!RoutingState.isBluetoothOutput("CC-22-FE-7F-DB:output"))
    }

    @Test func theNewSettingsSurviveSavingAndOldDocumentsStillLoad() throws {
        var state = listed()
        state.chosenOutputUID = "speakers"
        state.accentColor = "#FF8800"
        state.checkForUpdates = false
        let reloaded = try JSONDecoder().decode(RoutingState.self, from: JSONEncoder().encode(state))
        #expect(reloaded == state)
        let old = try JSONDecoder().decode(RoutingState.self, from: Data("{}".utf8))
        #expect(old.chosenOutputUID == nil && old.accentColor == nil && old.checkForUpdates)
    }
}

@Suite struct ReleaseVersionTests {
    @Test func versionsCompareNumberByNumber() throws {
        let old = try #require(ReleaseVersion("0.9"))
        let new = try #require(ReleaseVersion("v0.10.1"))
        #expect(old < new)
        #expect(try #require(ReleaseVersion("1.2")) == #require(ReleaseVersion("1.2.0")))
        #expect(try #require(ReleaseVersion("1.2.1")) > #require(ReleaseVersion("1.2")))
        #expect(new.description == "0.10.1")
    }

    @Test func anythingElseIsNotAVersion() {
        for text in ["", "v", "1.", "1..2", "1.0-beta", "latest", "1.2.3.4.5", "١.٢", "9999999.1"] {
            #expect(ReleaseVersion(text) == nil, "\(text)")
        }
    }
}

@Suite struct ReleaseNoticeTests {
    private let repository = "Newspicel/crosspoint"

    private func answer(tag: String = "v0.3.0", page: String? = nil, asset: String? = nil,
                        draft: Bool = false, prerelease: Bool = false) -> Data {
        let page = page ?? "https://github.com/Newspicel/crosspoint/releases/tag/\(tag)"
        let asset = asset ?? "https://github.com/Newspicel/crosspoint/releases/download/\(tag)/Crosspoint-0.3.0.zip"
        return Data("""
        {"tag_name": "\(tag)", "html_url": "\(page)", "draft": \(draft), "prerelease": \(prerelease),
         "assets": [{"name": "notes.txt", "browser_download_url": "https://github.com/Newspicel/crosspoint/releases/download/\(tag)/notes.txt"},
                    {"name": "Crosspoint-0.3.0.zip", "browser_download_url": "\(asset)"}]}
        """.utf8)
    }

    private func notice(_ data: Data, current: String = "0.2") -> ReleaseNotice? {
        ReleaseNotice.newer(than: ReleaseVersion(current)!, inGitHubAnswer: data, repository: repository)
    }

    @Test func aNewerReleaseIsOfferedWithItsArchive() {
        let found = notice(answer())
        #expect(found?.version.description == "0.3")
        #expect(found?.page.absoluteString == "https://github.com/Newspicel/crosspoint/releases/tag/v0.3.0")
        #expect(found?.archive?.lastPathComponent == "Crosspoint-0.3.0.zip")
    }

    @Test func theSameOrAnOlderReleaseIsNot() {
        #expect(notice(answer(), current: "0.3.0") == nil)
        #expect(notice(answer(), current: "1.0") == nil)
    }

    @Test func draftsPreReleasesAndOddTagsAreNot() {
        #expect(notice(answer(draft: true)) == nil)
        #expect(notice(answer(prerelease: true)) == nil)
        #expect(notice(answer(tag: "v0.3.0-beta")) == nil)
        #expect(notice(Data("not json".utf8)) == nil)
        #expect(notice(Data("{}".utf8)) == nil)
    }

    @Test func linksThatLeaveTheRepositoryAreNotFollowed() {
        #expect(notice(answer(page: "https://example.com/Newspicel/crosspoint/releases/tag/v0.3.0")) == nil)
        #expect(notice(answer(page: "http://github.com/Newspicel/crosspoint/releases/tag/v0.3.0")) == nil)
        // The page is fine but the archive points elsewhere: offered without an archive.
        for elsewhere in ["https://example.com/Crosspoint-0.3.0.zip",
                          "https://github.com/someone/else/releases/download/v0.3.0/Crosspoint-0.3.0.zip",
                          "https://github.com/Newspicel/crosspoint/releases/download/../../../someone/else/Crosspoint.zip"] {
            let found = notice(answer(asset: elsewhere))
            #expect(found != nil && found?.archive == nil, "\(elsewhere)")
        }
    }
}

import Foundation
import Testing
@testable import RobotAdapters
import RobotKit

/// The simulator adapter's parsing and selection, against recorded `simctl` output.
///
/// The commands themselves are exercised for real by `Scripts/simulator-check.sh`; what is worth
/// testing here is the part that would otherwise only be checked by whatever devices happen to
/// exist on the machine running the tests.
@Suite struct SimulatorAdapterTests {

    private let listing = """
    {
      "devices": {
        "com.apple.CoreSimulator.SimRuntime.iOS-17-5": [
          {
            "udid": "AAAA-1111",
            "name": "iPad (10th generation)",
            "state": "Shutdown",
            "isAvailable": true
          },
          {
            "udid": "BBBB-2222",
            "name": "iPhone 15 Pro",
            "state": "Booted",
            "isAvailable": true
          }
        ],
        "com.apple.CoreSimulator.SimRuntime.watchOS-10-5": [
          {
            "udid": "CCCC-3333",
            "name": "Apple Watch Series 9 (45mm)",
            "state": "Shutdown",
            "isAvailable": true
          }
        ]
      }
    }
    """

    @Test func parsesDevicesAndRuntimes() throws {
        let devices = try #require(SimulatorAdapter.parseDevices(listing))
        #expect(devices.count == 3)

        let phone = try #require(devices.first { $0.udid == "BBBB-2222" })
        #expect(phone.name == "iPhone 15 Pro")
        #expect(phone.runtime == "iOS 17.5")
        #expect(phone.isBooted)

        let watch = try #require(devices.first { $0.udid == "CCCC-3333" })
        #expect(watch.runtime == "watchOS 10.5")
        #expect(!watch.isBooted)
    }

    /// Booted first — a request that names no device almost always means the running one.
    @Test func bootedDeviceSortsFirst() throws {
        let devices = try #require(SimulatorAdapter.parseDevices(listing))
        #expect(devices.first?.udid == "BBBB-2222")
    }

    @Test func rejectsOutputThatIsNotADeviceListing() {
        #expect(SimulatorAdapter.parseDevices("") == nil)
        #expect(SimulatorAdapter.parseDevices("not json") == nil)
        #expect(SimulatorAdapter.parseDevices(#"{"runtimes":[]}"#) == nil)
    }

    /// A runtime key that does not have the expected three parts is passed through rather than
    /// mangled — an unknown shape should look unknown, not look like a version number.
    @Test func leavesUnfamiliarRuntimesAlone() {
        #expect(SimulatorAdapter.prettyRuntime("iOS 17 5") == "iOS 17.5")
        #expect(SimulatorAdapter.prettyRuntime("iOS 26 0 1") == "iOS 26.0")
        #expect(SimulatorAdapter.prettyRuntime("xrOS") == "xrOS")
    }

    // MARK: - Selection

    @Test func selectsByUDIDThenByName() throws {
        let devices = try #require(SimulatorAdapter.parseDevices(listing))
        #expect(try SimulatorAdapter.select("AAAA-1111", from: devices).name == "iPad (10th generation)")
        #expect(try SimulatorAdapter.select("iphone 15", from: devices).udid == "BBBB-2222")
        #expect(try SimulatorAdapter.select("Watch", from: devices).udid == "CCCC-3333")
    }

    @Test func selectsTheBootedDeviceWhenNoneIsNamed() throws {
        let devices = try #require(SimulatorAdapter.parseDevices(listing))
        #expect(try SimulatorAdapter.select(nil, from: devices).udid == "BBBB-2222")
    }

    @Test func fallsBackToAnIPhoneWhenNothingIsBooted() throws {
        let devices = try #require(SimulatorAdapter.parseDevices(listing))
            .map { device -> SimulatorDevice in
                var copy = device
                copy.state = "Shutdown"
                return copy
            }
        #expect(try SimulatorAdapter.select(nil, from: devices).name == "iPhone 15 Pro")
    }

    /// A name nobody has is an error, not a silent substitution: installing a build on the wrong
    /// device is the kind of mistake that is hard to notice afterwards.
    @Test func refusesToGuessWhenTheNameMatchesNothing() throws {
        let devices = try #require(SimulatorAdapter.parseDevices(listing))
        #expect(throws: RobotError.self) {
            try SimulatorAdapter.select("Pixel 8", from: devices)
        }
    }

    @Test func reportsNoDevicesRatherThanReturningNothing() {
        #expect(throws: RobotError.self) {
            try SimulatorAdapter.select(nil, from: [])
        }
    }

    // MARK: - Installed applications

    @Test func keepsUserApplicationsAndDropsAppleBundles() {
        let apps = SimulatorAdapter.parseApplications("""
        {
          "com.example.Onboarding": {
            "ApplicationType": "User",
            "CFBundleDisplayName": "Onboarding",
            "Path": "/data/Containers/Bundle/Application/1/Onboarding.app"
          },
          "com.example.NoDisplayName": {
            "ApplicationType": "User",
            "CFBundleName": "Beta"
          },
          "com.apple.Preferences": {
            "ApplicationType": "System",
            "CFBundleDisplayName": "Settings"
          }
        }
        """)

        #expect(apps.map(\.bundleIdentifier) == ["com.example.NoDisplayName", "com.example.Onboarding"])
        #expect(apps.first?.name == "Beta")
        #expect(apps.last?.path?.hasSuffix("Onboarding.app") == true)
    }

    @Test func survivesUnparseableApplicationOutput() {
        #expect(SimulatorAdapter.parseApplications("").isEmpty)
        #expect(SimulatorAdapter.parseApplications("<plist>").isEmpty)
    }
}

/// The wire form of `SimulatorAction`, which crosses the socket inside `RobotIntent`.
@Suite struct SimulatorActionWireTests {

    private func roundTrip(_ action: SimulatorAction) throws -> SimulatorAction {
        let data = try JSONEncoder().encode(RobotIntent.simulator(action))
        guard case .simulator(let decoded) = try JSONDecoder().decode(RobotIntent.self, from: data) else {
            throw RobotError.invalidArgument("not a simulator intent")
        }
        return decoded
    }

    @Test(arguments: [
        SimulatorAction.list,
        .boot(device: "iPhone 15 Pro"),
        .boot(device: nil),
        .shutdown(device: nil),
        .install(appPath: "/tmp/Onboarding.app", device: "iPhone 15 Pro"),
        .uninstall(bundleIdentifier: "com.example.app", device: nil),
        .launch(bundleIdentifier: "com.example.app", device: "AAAA-1111"),
        .terminate(bundleIdentifier: "com.example.app", device: nil),
    ])
    func survivesTheWire(action: SimulatorAction) throws {
        #expect(try roundTrip(action) == action)
    }

    @Test func namesTheActionInTheEncodedForm() throws {
        let data = try JSONEncoder().encode(SimulatorAction.launch(
            bundleIdentifier: "com.example.app", device: nil
        ))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["action"] as? String == "launch")
        #expect(json["bundleIdentifier"] as? String == "com.example.app")
        // Absent, not null: an omitted device means "the one that is booted".
        #expect(json["device"] == nil)
    }

    @Test func rejectsAnUnknownAction() {
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(SimulatorAction.self, from: Data(#"{"action":"erase"}"#.utf8))
        }
    }

    @Test func requiresTheArgumentTheActionNeeds() {
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(SimulatorAction.self, from: Data(#"{"action":"launch"}"#.utf8))
        }
    }

    /// Uninstalling deletes a user's app data. It is not the same risk as listing devices, and the
    /// approval gate reads this to decide what to ask about.
    @Test func gradesRiskByConsequence() {
        #expect(SimulatorAction.list.riskLevel == .low)
        #expect(SimulatorAction.launch(bundleIdentifier: "x", device: nil).riskLevel == .low)
        #expect(SimulatorAction.terminate(bundleIdentifier: "x", device: nil).riskLevel == .medium)
        #expect(SimulatorAction.uninstall(bundleIdentifier: "x", device: nil).riskLevel == .high)
        #expect(RobotIntent.simulator(.uninstall(bundleIdentifier: "x", device: nil)).riskLevel == .high)
    }

    @Test func describesItselfInWordsAPersonWouldApprove() {
        #expect(RobotIntent.simulator(.install(appPath: "/tmp/My.app", device: "iPhone 15 Pro"))
            .describedText.contains("My.app"))
        #expect(SimulatorAction.shutdown(device: nil).describedTarget == "the booted simulator")
    }
}

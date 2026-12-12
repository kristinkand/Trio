import Foundation
import LoopKit
import UserNotifications
import WatchKit

/// Reads the phone's CGM directly while the phone shares its configuration (the CGM's Read on Apple Watch setting):
/// the watch builds its own manager from that export, keeps it across launches and shows its readings beside the
/// phone's (as LoopKit/Loop#2545's WatchCGMHost).
@MainActor @Observable final class WatchCGMHost {
    static let shared = WatchCGMHost()

    private static let storageKey = "WatchCGMManager"

    @ObservationIgnored private(set) var cgmManager: (any WatchReadableCGM)?
    /// The export's `state` the manager was built from; a different one builds a new manager.
    @ObservationIgnored private var builtFrom: [String: Any]?
    /// Replacing or dropping the manager, until the old one has let go of the sensor.
    @ObservationIgnored private var swap: Task<Void, Never>?
    /// A pairing's Bluetooth bond never finished (the app was in the background); the kit retracts it on a reading.
    @ObservationIgnored private var pairingUnfinished = false
    /// The sensor refuses the watch's encrypted link (CBError 15, "Failed to encrypt") over and over: watchOS keeps a
    /// Bluetooth pairing the sensor no longer has (a pairing request missed), retries it on every connect, and never
    /// asks again. Only forgetting the DXCM device in the watch's Bluetooth settings clears it; apps can't
    /// (12 December: refused from 09:16 to 09:39, paired at the first try after the device was forgotten).
    @ObservationIgnored private var encryptionRefusals: [Date] = []
    @ObservationIgnored private var bluetoothPairingBroken = false
    private static let brokenPairingNoticeID = "WatchCGMHost.forgetSensorInBluetooth"
    /// A new sensor's pairing waits until Trio is in front: watchOS shows the system's pairing request only to the app
    /// in front, and one missed leaves the sensor refusing the watch ("Failed to encrypt") until it pairs again.
    @ObservationIgnored private var pairingWaitsForFront: SharedDeviceConfiguration?
    /// Trio's screen is up. The scene's phase, not only the app's state: on 12 December the app's state still read
    /// active 5 s after the scene went to the background (wrist lowered), and the pairing started unseen.
    private static var trioIsInFront: Bool {
        WatchState.shared.isAppActive && WKApplication.shared().applicationState == .active
    }

    private static let pairingNoticeID = "WatchCGMHost.openToPair"

    /// For the glucose bubble.
    private(set) var isReadingDirectly = false
    /// The watch's link to the sensor is up: the radio waves of the left indicator.
    private(set) var isTalkingToSensor = false
    private(set) var sensorStateText: String?
    /// After the reading's age while the loop is on time: a state that needs nothing done.
    private(set) var sensorNote: String?
    /// While the sensor warms up, its end: counted down under the bubble.
    private(set) var warmupEndsAt: Date?
    /// The sensor needs a look; set by its lifecycle and by a reading the sensor marks unreliable.
    private(set) var hasSensorProblem = false
    /// The sensor gives no more readings (failed, expired).
    private(set) var sensorHasEnded = false

    /// A background refresh this long after each reading re-checks acquisition, in case watchOS froze the app before
    /// it lodged the next connect. Past the G7's 35 s tail clearance, so a connect never lands in its advertising tail.
    static let acquisitionBackstopDelay: TimeInterval = 60

    private init() {
        if let raw = UserDefaults.standard.dictionary(forKey: Self.storageKey), let manager = watchCGMManager(rawValue: raw) {
            builtFrom = raw["builtFrom"] as? [String: Any]
            install(manager)
        }
    }

    /// The phone's settings arrived. Builds a manager when its export names a different sensor or code, lets go of
    /// the sensor when the phone stopped sharing, and otherwise treats it as a wake.
    func update(from state: WatchState) {
        // a state arriving mid-swap is dropped; the phone sends the next within minutes
        guard swap == nil else { return }
        guard state.watchReadsSensor, let data = state.sensorConfiguration,
              let raw = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let configuration = SharedDeviceConfiguration(rawValue: raw)
        else {
            dropPairingWait()
            if cgmManager != nil {
                WatchLogger.shared.info(.data, "The phone stopped sharing its CGM; letting go of the sensor")
                swap = Task {
                    await remove()
                    swap = nil
                }
            }
            return
        }
        if let cgmManager, let builtFrom, cgmManager.pluginIdentifier == configuration.managerIdentifier,
           type(of: cgmManager).sameSensor(builtFrom, configuration.state)
        {
            recheckAcquisition()
            return
        }
        // already waiting for Trio in front to pair this sensor
        if let waiting = pairingWaitsForFront, waiting.managerIdentifier == configuration.managerIdentifier,
           NSDictionary(dictionary: waiting.state).isEqual(to: configuration.state)
        {
            return
        }
        if cgmManager != nil {
            WatchLogger.shared.info(.data, "The phone's CGM changed (a new sensor or code): building the watch's manager again")
        }
        // The old manager goes first: both centrals share one restore identifier, and a new one built beside the
        // old never powered on, so the watch stopped acquiring until relaunched.
        swap = Task {
            await remove()
            if Self.trioIsInFront {
                dropPairingWait()
                build(from: configuration)
            } else {
                waitForFrontToPair(configuration)
            }
            swap = nil
        }
    }

    private func waitForFrontToPair(_ configuration: SharedDeviceConfiguration) {
        pairingWaitsForFront = configuration
        WatchLogger.shared.info(.data, "The sensor needs pairing with the watch: waiting until Trio is opened on the watch")
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Open Trio to Pair the Sensor")
        content.body = String(
            localized: "Open Trio on the watch near the sensor and keep it open: the sensor's pairing request comes within 5 minutes. Confirm it so the watch can read the sensor."
        )
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: Self.pairingNoticeID, content: content, trigger: nil)
        )
    }

    private func dropPairingWait() {
        guard pairingWaitsForFront != nil else { return }
        pairingWaitsForFront = nil
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.pairingNoticeID])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.pairingNoticeID])
    }

    private func build(from configuration: SharedDeviceConfiguration) {
        guard let manager = watchCGMManager(adopting: configuration, localState: nil) else {
            WatchLogger.shared.warning(.data, "The phone's CGM (\(configuration.managerIdentifier)) can't be read from the watch")
            return
        }
        WatchLogger.shared.info(.data, "CGM manager built from the phone's configuration (\(configuration.managerIdentifier))")
        builtFrom = configuration.state
        install(manager)
        save(manager)
    }

    /// Any wake that is not the sensor's own. The G7 resumes scanning from here, which is the
    /// same check its own launch and power-on run.
    func recheckAcquisition() {
        if let waiting = pairingWaitsForFront, swap == nil, Self.trioIsInFront {
            WatchLogger.shared.info(.data, "Trio is in front: the sensor's pairing starts now; keep this screen open for its request")
            dropPairingWait()
            build(from: waiting)
            return
        }
        cgmManager?.fetchNewDataIfNeeded { _ in }
    }

    private func install(_ manager: any WatchReadableCGM) {
        manager.delegateQueue = .main
        manager.cgmManagerDelegate = self
        cgmManager = manager
        manager.addStatusObserver(self, queue: .main)
        updateStatus()
    }

    /// Returns once the manager has let go of the sensor.
    private func remove() async {
        guard let previous = cgmManager else { return }
        previous.cgmManagerDelegate = nil
        previous.removeStatusObserver(self)
        cgmManager = nil
        builtFrom = nil
        pairingUnfinished = false
        isTalkingToSensor = false
        UserDefaults.standard.removeObject(forKey: Self.storageKey)
        updateStatus()
        await previous.delete()
    }

    private func save(_ manager: any WatchReadableCGM) {
        var raw = manager.watchRawValue
        raw["builtFrom"] = builtFrom
        UserDefaults.standard.set(raw, forKey: Self.storageKey)
    }

    private func updateStatus() {
        isReadingDirectly = cgmManager != nil
        sensorStateText = bluetoothPairingBroken
            ? String(localized: "Pairing broken: forget the DXCM device in the watch's Bluetooth settings")
            : pairingUnfinished
            ? String(localized: "Pairing: keep Trio open at the next reading")
            : cgmManager?.watchSensorStateText
        sensorNote = cgmManager?.watchSensorNote
        sensorHasEnded = cgmManager?.watchSensorHasEnded ?? false
        warmupEndsAt = pairingUnfinished ? nil : cgmManager?.watchWarmupEndsAt
        noteSensorProblem(cgmManager?.watchHasSensorProblem ?? false)
    }

    private func noteSensorProblem(_ problem: Bool) {
        hasSensorProblem = problem
    }

    private func scheduleAcquisitionBackstop() {
        WKApplication.shared().scheduleBackgroundRefresh(
            withPreferredDate: Date(timeIntervalSinceNow: Self.acquisitionBackstopDelay),
            userInfo: nil
        ) { error in
            if let error {
                WatchLogger.shared.warning(.lifecycle, "Could not schedule the acquisition backstop", error: error)
            }
        }
    }

    private static func direction(_ trend: GlucoseTrend?) -> BloodGlucose.Direction {
        switch trend {
        case .upUpUp: return .doubleUp
        case .upUp: return .singleUp
        case .up: return .fortyFiveUp
        case .flat: return .flat
        case .down: return .fortyFiveDown
        case .downDown: return .singleDown
        case .downDownDown: return .doubleDown
        default: return .none
        }
    }

    /// The watch's own readings in the form the phone sends them.
    static func readings(from samples: [NewGlucoseSample]) -> [BloodGlucose] {
        samples.filter { !$0.wasUserEntered }.map { sample in
            let value = Int(sample.quantity.doubleValue(for: .milligramsPerDeciliter))
            return BloodGlucose(
                id: UUID().uuidString,
                sgv: value,
                direction: direction(sample.trend),
                date: Decimal(Int64(sample.date.timeIntervalSince1970 * 1000)),
                dateString: sample.date,
                unfiltered: Decimal(value),
                glucose: value,
                type: "sgv"
            )
        }
    }
}

extension WatchCGMHost: CGMManagerDelegate {
    nonisolated func startDateToFilterNewData(for _: CGMManager) -> Date? { nil }

    nonisolated func cgmManager(_: CGMManager, hasNew readingResult: CGMReadingResult) {
        MainActor.assumeIsolated {
            switch readingResult {
            case let .newData(samples):
                noteEncryptionWorks()
                let readings = Self.readings(from: samples)
                guard !readings.isEmpty else { return }
                WatchLogger.shared.info(.data, "Direct reading: \(readings.count) sample(s)")
                updateStatus()
                WatchState.shared.applyOwnReadings(readings)
                WatchAlarms.shared.check(own: readings)
                scheduleAcquisitionBackstop()
            case .unreliableData:
                noteSensorProblem(true)
            case let .error(error):
                WatchLogger.shared.warning(.data, "CGM reading failed", error: error)
                // a reading the sensor withholds arrives as an error
                updateStatus()
            case .noData:
                break
            }
        }
    }

    nonisolated func cgmManager(_: CGMManager, hasNew _: [PersistedCgmEvent]) {}

    /// The phone owns the sensor; a manager passed its configuration lets go when the phone stops sharing.
    nonisolated func cgmManagerWantsDeletion(_: CGMManager) async {}

    nonisolated func cgmManagerDidUpdateState(_ manager: CGMManager) {
        MainActor.assumeIsolated {
            guard let cgmManager, manager === cgmManager else { return }
            save(cgmManager)
            updateStatus()
        }
    }

    nonisolated func credentialStoragePrefix(for _: CGMManager) -> String {
        "org.nightscout.Trio.WatchCGMHost"
    }

    nonisolated func cgmManager(_ manager: CGMManager, didUpdate _: CGMManagerStatus) {
        MainActor.assumeIsolated {
            guard let cgmManager, manager === cgmManager else { return }
            updateStatus()
        }
    }

    nonisolated func deviceManager(
        _: DeviceManager,
        logEventForDeviceIdentifier _: String?,
        type: DeviceLogEntryType,
        message: String,
        completion: ((Error?) -> Void)?
    ) {
        WatchLogger.shared.debug(.data, "CGM \(type): \(message)")
        completion?(nil)
        if type == .error, message.contains("CBErrorDomain Code=15") {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.noteEncryptionRefused() } }
        } else if type == .connection, message.hasPrefix("Bonded") || message.hasPrefix("Already authenticated") {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.noteEncryptionWorks() } }
        }
        guard type == .connection else { return }
        // in order with the manager's other news, which comes on main
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.noteLink(afterLog: message) }
        }
    }

    private func noteEncryptionRefused() {
        let now = Date()
        encryptionRefusals = encryptionRefusals.filter { now.timeIntervalSince($0) < 30 * 60 } + [now]
        guard encryptionRefusals.count >= 4, !bluetoothPairingBroken else { return }
        bluetoothPairingBroken = true
        WatchLogger.shared.warning(
            .data,
            "The sensor refused the watch's encrypted link \(encryptionRefusals.count) times in 30 min: the watch's Bluetooth pairing with it is broken; asking to forget the DXCM device"
        )
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Sensor Pairing Broken")
        content.body = String(
            localized: "The sensor refuses the watch. On the watch, open Settings › Bluetooth, tap ⓘ next to the DXCM device and choose Forget Device. Then open Trio on the watch and confirm the new pairing request."
        )
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: Self.brokenPairingNoticeID, content: content, trigger: nil)
        )
        updateStatus()
    }

    private func noteEncryptionWorks() {
        encryptionRefusals = []
        guard bluetoothPairingBroken else { return }
        bluetoothPairingBroken = false
        WatchLogger.shared.info(.data, "The sensor accepts the watch's encrypted link again")
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.brokenPairingNoticeID])
        updateStatus()
    }

    private func noteLink(afterLog message: String) {
        guard let cgmManager else { return }
        // a kit without status callbacks (G6) shows a phase change only through its log lines
        defer { updateStatus() }
        guard let linkIsUp = type(of: cgmManager).watchLinkIsUp(afterLog: message) else { return }
        isTalkingToSensor = linkIsUp
    }

    nonisolated func deviceManager(_: DeviceManager, recordAnalyticsEvent _: String, properties _: [AnyHashable: Any]?) {}

    // The phone issues the sensor's alerts; the watch only logs them.
    nonisolated func issueAlert(_ alert: Alert) async {
        WatchLogger.shared.info(.data, "Alert from the watch's CGM, not shown: \(alert.identifier.value)")
        await setPairingUnfinished(alert.identifier, true)
    }

    nonisolated func retractAlert(identifier: Alert.Identifier) async {
        await setPairingUnfinished(identifier, false)
    }

    /// The one alert the watch keeps as a note: a pairing it must finish with the app open.
    private func setPairingUnfinished(_ identifier: Alert.Identifier, _ unfinished: Bool) {
        guard identifier.alertIdentifier == "pairingUnfinished", cgmManager != nil else { return }
        pairingUnfinished = unfinished
        updateStatus()
    }

    nonisolated func doesIssuedAlertExist(identifier _: Alert.Identifier) async throws -> Bool { false }

    nonisolated func lookupAllUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] { [] }

    nonisolated func lookupAllUnacknowledgedUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] { [] }

    nonisolated func recordRetractedAlert(_: Alert, at _: Date) async throws {}
}

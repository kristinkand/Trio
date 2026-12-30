import Combine
import CoreData
import Foundation
import LoopKit
import LoopKitUI
import SwiftDate
import Swinject
import UserNotifications

protocol APSManager {
    func heartbeat(date: Date)
    /// Mark the next loop attempt as user-initiated (e.g. force-loop button).
    /// Surfaces transient errors immediately instead of waiting for the
    /// usual dwell threshold — when the user explicitly asks for a loop,
    /// they want feedback even if the underlying error is "transient".
    func markNextLoopUserInitiated()
    /// Reports whether the bolus was enacted, failed, or may have been delivered.
    func enactBolus(amount: Double, isSMB: Bool, completion: ((BolusEnactmentResult) -> Void)?) async
    var pumpManager: PumpManagerUI? { get set }
    var bluetoothManager: BluetoothStateManager? { get }
    var pumpDisplayState: CurrentValueSubject<PumpDisplayState?, Never> { get }
    var pumpName: CurrentValueSubject<String, Never> { get }
    var isLooping: CurrentValueSubject<Bool, Never> { get }
    var lastLoopDate: Date { get }
    /// The untethered hand-back carries the watch's last loop over: the loop's age and the minimum interval to the
    /// next loop both count from it, so the phone doesn't loop again straight away.
    func adoptLoop(at date: Date)
    var lastLoopDateSubject: PassthroughSubject<Date, Never> { get }
    var bolusProgress: CurrentValueSubject<Decimal?, Never> { get }
    var pumpExpiresAtDate: CurrentValueSubject<Date?, Never> { get }
    var pumpActivatedAtDate: CurrentValueSubject<Date?, Never> { get }
    var isManualTempBasal: Bool { get }
    var isSuspended: Bool { get }
    /// Runs a determination outside the loop, after a treatment or adjustment changed what the
    /// algorithm reads. Waits for a loop in flight to finish first, since that loop determined
    /// before the change landed. Concurrent calls collapse into the one already running. Algorithm
    /// errors propagate to the caller.
    func determineBasalSync() async throws
    func simulateDetermineBasal(
        simulatedCarbsAmount: Decimal,
        simulatedBolusAmount: Decimal,
        simulatedCarbsDate: Date?
    ) async -> Determination?
    func roundBolus(amount: Decimal) -> Decimal
    var lastError: CurrentValueSubject<Error?, Never> { get }
    func cancelBolus(_ callback: ((Bool, String) -> Void)?) async
    /// Runs the Boost re-derivation now, from the settings screen, and returns one line per result.
    func runBoostAutoConfigNow(overrideHypoProtections: Bool) async -> [String]
    var iobFileDidUpdate: PassthroughSubject<Void, Never> { get }
}

extension APSManager {
    /// `enactBolus(amount:isSMB:completion:)`, reporting success and the message.
    func enactBolus(amount: Double, isSMB: Bool, callback: ((Bool, String) -> Void)?) async {
        await enactBolus(amount: amount, isSMB: isSMB) { (result: BolusEnactmentResult) in
            callback?(result.isSuccess, result.message)
        }
    }
}

enum BolusEnactmentResult {
    case enacted(message: String)
    /// Nothing was delivered. `error` is the pump's error when the pump refused the bolus.
    case failed(message: String, error: Error?)
    /// The command was sent to the pump without a confirmation; the bolus may have been delivered.
    case uncertainDelivery(message: String, error: Error)

    var isSuccess: Bool {
        if case .enacted = self { return true }
        return false
    }

    var message: String {
        switch self {
        case let .enacted(message),
             let .failed(message, _),
             let .uncertainDelivery(message, _):
            return message
        }
    }

    /// The result of a bolus that threw `error`.
    static func failure(message: String, error: Error) -> BolusEnactmentResult {
        if case PumpManagerError.uncertainDelivery = error {
            return .uncertainDelivery(message: message, error: error)
        }
        if case let APSError.pumpError(pumpError) = error, case PumpManagerError.uncertainDelivery = pumpError {
            return .uncertainDelivery(message: message, error: error)
        }
        return .failed(message: message, error: error)
    }
}

/// Notified after a bolus-related failure so observing UI (e.g. the
/// treatment screen's bolus state) can clean up state. Broadcast by
/// `APSManager` from `enactBolus` / `cancelBolus` error paths.
protocol BolusFailureObserver {
    func bolusDidFail()
}

enum APSError: LocalizedError {
    case pumpError(Error)
    case invalidPumpState(message: String)
    case glucoseError(message: String)
    case apsError(message: String)
    case manualBasalTemp(message: String)

    var errorDescription: String? {
        switch self {
        case let .pumpError(error):
            return String(localized: "Pump Error (\(error.localizedDescription)).")
        case let .invalidPumpState(message):
            return String(localized: "Invalid Pump State (\(message)).")
        case let .glucoseError(message):
            return String(localized: "Invalid Glucose (\(message)).")
        case let .apsError(message):
            return String(localized: "Invalid Algorithm Response (\(message)).")
        case let .manualBasalTemp(message):
            return String(localized: "Manual Temporary Basal Rate (\(message)). Looping suspended.")
        }
    }
}

// MARK: - Thread-safe loop serialization

/// Ensures only one loop runs at a time via actor isolation
private actor LoopGuard {
    private var isRunning = false
    private var isDeterminingStandalone = false
    private var loopWaiters: [CheckedContinuation<Void, Never>] = []

    /// Atomically checks whether a new loop can start and marks it as running if so.
    func tryStart(minInterval: TimeInterval, lastLoopDate: Date, lastLoopStartDate: Date) -> Bool {
        // If the last loop completed after it started, enforce minimum interval
        if lastLoopDate > lastLoopStartDate {
            guard lastLoopStartDate.addingTimeInterval(minInterval) < Date() else { return false }
        }
        guard !isRunning else { return false }
        isRunning = true
        return true
    }

    func finish() {
        isRunning = false
        let waiters = loopWaiters
        loopWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Claims the guard as a loop would, for a dose outside the loop that must not overlap one; `finish()` frees it.
    func tryClaim() -> Bool {
        guard !isRunning else { return false }
        isRunning = true
        return true
    }

    /// Returns once no loop is running.
    func waitForLoop() async {
        guard isRunning else { return }
        await withCheckedContinuation { loopWaiters.append($0) }
    }

    /// Claims the guard for a determination that runs outside the loop. Refuses while another one
    /// runs, since it computes the same state. `tryStart` ignores this claim: a skipped loop has a
    /// therapy cost, an overlapping determination only wastes work.
    func tryStartStandaloneDetermination() -> Bool {
        guard !isDeterminingStandalone else { return false }
        isDeterminingStandalone = true
        return true
    }

    func finishStandaloneDetermination() {
        isDeterminingStandalone = false
    }
}

final class BaseAPSManager: APSManager, Injectable {
    private let processQueue = DispatchQueue(label: "BaseAPSManager.processQueue")
    private let therapyProfileManagerLock = NSLock()
    private var resolvedTherapyProfileManager: TherapyProfileManager?
    @Injected() private var storage: FileStorage!
    @Injected() private var pumpHistoryStorage: PumpHistoryStorage!
    @Injected() private var carbsStorage: CarbsStorage!
    @Injected() private var glucoseStorage: GlucoseStorage!
    @Injected() private var determinationStorage: DeterminationStorage!
    @Injected() private var deviceDataManager: DeviceDataManager!
    @Injected() private var settingsManager: SettingsManager!
    @Injected() private var tddStorage: TDDStorage!
    @Injected() private var broadcaster: Broadcaster!
    @Injected() private var trioAlertManager: TrioAlertManager!
    @Injected() private var boostActivityMonitor: BoostActivityMonitor!
    @Persisted(key: "lastLoopStartDate") private var lastLoopStartDate: Date = .distantPast

    func adoptLoop(at date: Date) {
        guard date > lastLoopDate else { return }
        lastLoopStartDate = date
        lastLoopDate = date
    }

    private var lastDosingMode: DosingMode?
    @Persisted(key: "lastLoopDate") var lastLoopDate: Date = .distantPast {
        didSet {
            lastLoopDateSubject.send(lastLoopDate)
        }
    }

    private var openAPS: OpenAPS!

    private var lifetime = Lifetime()

    private let loopGuard = LoopGuard()
    /// All reads/writes are dispatched onto `processQueue` so the bolus
    /// trigger sink, `cancelBolus`, and the `DoseProgressReporter`
    /// callback (which the pump manager already invokes on
    /// `processQueue`) all serialize through one queue
    private var bolusReporter: DoseProgressReporter?

    /// Set when the user adds a pump; the app's launch sets the pump on the device data manager.
    var pumpManager: PumpManagerUI? {
        get { deviceDataManager.pumpManager }
        set {
            deviceDataManager.pumpManager = newValue
            if newValue != nil {
                therapyProfileManager?.alertProfilesNotActivatableWithPump()
            }
        }
    }

    var bluetoothManager: BluetoothStateManager? { deviceDataManager.bluetoothManager }

    @Persisted(key: "isManualTempBasal") var isManualTempBasal: Bool = false

    @Persisted(key: "isSuspended") var isSuspended: Bool = false

    let isLooping = CurrentValueSubject<Bool, Never>(false)
    let lastLoopDateSubject = PassthroughSubject<Date, Never>()
    let lastError = CurrentValueSubject<Error?, Never>(nil)
    let iobFileDidUpdate = PassthroughSubject<Void, Never>()

    let bolusProgress = CurrentValueSubject<Decimal?, Never>(nil)

    var pumpDisplayState: CurrentValueSubject<PumpDisplayState?, Never> {
        deviceDataManager.pumpDisplayState
    }

    var pumpName: CurrentValueSubject<String, Never> {
        deviceDataManager.pumpName
    }

    var pumpExpiresAtDate: CurrentValueSubject<Date?, Never> {
        deviceDataManager.pumpExpiresAtDate
    }

    var pumpActivatedAtDate: CurrentValueSubject<Date?, Never> {
        deviceDataManager.pumpActivatedAtDate
    }

    var settings: TrioSettings {
        get { settingsManager.settings }
        set { settingsManager.settings = newValue }
    }

    /// The profile manager depends on this manager, so it is resolved on first use instead of injected.
    private var therapyProfileManager: TherapyProfileManager? {
        therapyProfileManagerLock.lock()
        defer { therapyProfileManagerLock.unlock() }
        if resolvedTherapyProfileManager == nil {
            resolvedTherapyProfileManager = TrioApp.resolver.resolve(TherapyProfileManager.self)
        }
        return resolvedTherapyProfileManager
    }

    init(resolver: Resolver) {
        injectServices(resolver)
        openAPS = OpenAPS(storage: storage, tddStorage: tddStorage, glucoseStorage: glucoseStorage, carbsStorage: carbsStorage)
        lastDosingMode = settingsManager.settings.dosingMode
        broadcaster.register(SettingsObserver.self, observer: self)
        subscribe()
        lastLoopDateSubject.send(lastLoopDate)

        isLooping
            .weakAssign(to: \.deviceDataManager.loopInProgress, on: self)
            .store(in: &lifetime)
    }

    private func subscribe() {
        if settingsManager.settings.units == .mmolL {
            let wasParsed = storage.parseOnFileSettingsToMgdL()
            if wasParsed {
                Task {
                    do {
                        try await openAPS.createProfiles(for: self.settingsManager.settings.dosingMode)
                    } catch {
                        warning(.algorithm, "Creating profiles after unit conversion failed", error: error)
                    }
                }
            }
        }

        deviceDataManager.recommendsLoop
            .receive(on: processQueue)
            .sink { [weak self] in
                self?.loop()
            }
            .store(in: &lifetime)

        deviceDataManager.errorSubject
            .receive(on: processQueue)
            .map { APSError.pumpError($0) }
            .sink { [weak self] in
                self?.processError($0)
            }
            .store(in: &lifetime)

        deviceDataManager.bolusTrigger
            .receive(on: processQueue)
            .sink { [weak self] bolusState in
                switch bolusState {
                case .initiating,
                     .inProgress:
                    self?.createBolusReporter()
                case .noBolus:
                    self?.clearBolusReporter()
                }
            }
            .store(in: &lifetime)

        deviceDataManager.suspended
            .receive(on: DispatchQueue.main)
            .sink { [weak self] suspended in
                self?.isSuspended = suspended
            }
            .store(in: &lifetime)

        // manage a manual Temp Basal from PumpManager - force loop() after manual temp basal is cancelled or finishes
        deviceDataManager.manualTempBasal
            .receive(on: DispatchQueue.main)
            .sink { [weak self] manualBasal in
                if manualBasal {
                    self?.isManualTempBasal = true
                } else {
                    if self?.isManualTempBasal == true {
                        self?.isManualTempBasal = false
                        self?.loop()
                    }
                }
            }
            .store(in: &lifetime)
    }

    func heartbeat(date: Date) {
        deviceDataManager.heartbeat(date: date)
    }

    // Loop entry point
    private func loop() {
        Task { [weak self] in
            guard let self else { return }

            // Consume the user-initiated flag unconditionally — it was set
            // for the loop the user just triggered. If the guards below block
            // (suspended, too-soon, no pump), the next scheduled tick must
            // not inherit it and bypass dwell suppression for an error the
            // user didn't request.
            let userInitiated = self.nextLoopUserInitiated
            self.nextLoopUserInitiated = false

            // Don't try to run a loop while pump setup / pod pairing is in
            // progress — `verifyStatus` would throw `invalidPumpState("Pump
            // not set")` and surface a modal banner on top of the pod
            // activation sheet, closing the sheet (reported by tester during
            // O5 pairing).
            guard self.pumpManager != nil else {
                debug(.loop, "Loop skipped: no pump configured")
                return
            }

            guard UntetheredGate.phoneMayDose else {
                debug(.loop, "The watch is in charge of the pump (untethered) — skipping loop attempt")
                return
            }
            guard !UntetheredGate.watchRecordsPending else {
                debug(.loop, "Waiting for the watch's records after the take-back (untethered) — skipping loop attempt")
                return
            }
            // Before the loop starts, so the loop doses with the new profile.
            await self.therapyProfileManager?.runDueScheduledSwitch()

            // Atomic check-and-set via actor — eliminates the race between
            // checking isLooping.value and sending isLooping(true).
            guard await loopGuard.tryStart(
                minInterval: Config.loopInterval,
                lastLoopDate: lastLoopDate,
                lastLoopStartDate: lastLoopStartDate
            ) else {
                debug(.loop, "Loop skipped: already running or too soon")
                return
            }

            // Affects whether transient errors surface immediately instead of
            // dwell-suppressed (see `surfaceErrorIfNeeded`).
            self.currentLoopUserInitiated = userInitiated
            defer { self.currentLoopUserInitiated = false }

            // Start background task
            // we probably need to refactor this when implementing Swift 6 due to mutation of a captured var in an async context
            var taskID: UIBackgroundTaskIdentifier = .invalid
            taskID = await UIApplication.shared.beginBackgroundTask(withName: "Loop starting") {
                // closure runs on the Main Thread
                // removed the Task that provided no guarantee to end the background task
                if taskID != .invalid {
                    UIApplication.shared.endBackgroundTask(taskID)
                    taskID = .invalid
                }
            }

            isLooping.send(true)
            info(.loop, "Loop started, mode \(settings.dosingMode.rawValue)\(userInitiated ? ", requested by user" : "")")

            let loopStartDate = Date()
            lastLoopStartDate = loopStartDate
            let interval = await calculateLoopInterval(loopStartDate: loopStartDate)

            var loopStatRecord = LoopStats(
                start: loopStartDate,
                loopStatus: "Starting",
                interval: interval
            )

            do {
                let enacted = try await executeLoop(loopStatRecord: &loopStatRecord)
                requestNightscoutUpload(
                    [.carbs, .pumpHistory, .overrides, .tempTargets, .profiles],
                    source: "APSManager"
                )
                await finalizeLoop(enacted: enacted, loopStatRecord: loopStatRecord)
            } catch {
                let endDate = Date()
                loopStatRecord.end = endDate
                loopStatRecord.duration = roundDouble((endDate - loopStatRecord.start).timeInterval / 60, 2)
                loopStatRecord.loopStatus = error.localizedDescription
                await finalizeLoop(error: error, loopStatRecord: loopStatRecord)
            }

            // End the background task
            if taskID != .invalid {
                await UIApplication.shared.endBackgroundTask(taskID)
                taskID = .invalid
            }
        }
    }

    /// Returns whether the determination was enacted.
    private func executeLoop(loopStatRecord: inout LoopStats) async throws -> Bool {
        let determination = try await determineBasal()

        // Closed loop: also enact the determination.
        var enacted = false
        if settings.dosingMode.automation != .off {
            enacted = try await enactDetermination(id: determination?.id)
        }

        let endDate = Date()
        loopStatRecord.end = endDate
        loopStatRecord.duration = roundDouble((endDate - loopStatRecord.start).timeInterval / 60, 2)
        loopStatRecord.loopStatus = "Success"
        return enacted
    }

    private func calculateLoopInterval(loopStartDate: Date) async -> Double? {
        let context = CoreDataStack.shared.newTaskContext()
        context.name = "calculateLoopInterval"
        do {
            return try await context.perform { [weak self] in
                guard let self else { return nil }
                let requestStats = LoopStatRecord.fetchRequest() as NSFetchRequest<LoopStatRecord>
                let sortStats = NSSortDescriptor(key: "end", ascending: false)
                requestStats.sortDescriptors = [sortStats]
                requestStats.fetchLimit = 1
                let previousLoop = try context.fetch(requestStats)

                if (previousLoop.first?.end ?? .distantFuture) < loopStartDate {
                    return self.roundDouble(
                        (loopStartDate - (previousLoop.first?.end ?? Date())).timeInterval / 60,
                        1
                    )
                }
                return nil
            }
        } catch {
            warning(.storage, "Fetching the last loop for its interval failed", error: error)
            return nil
        }
    }

    /// Single exit point for loop — replaces the old `loopCompleted()`.
    private func finalizeLoop(error: Error? = nil, enacted: Bool = false, loopStatRecord: LoopStats) async {
        await loopGuard.finish()
        isLooping.send(false)

        if let error = error {
            warning(.loop, "Loop failed", error: error)
            processError(error)
        } else {
            info(.loop, "Loop finished in \(String(format: "%.1f", Date().timeIntervalSince(loopStatRecord.start))) s")
            lastLoopDate = Date()
            lastError.send(nil)
            transientCategoryFirstSeen.removeAll()
            transientCategoryCount.removeAll()
        }

        loopStats(loopStatRecord: loopStatRecord)

        if settings.dosingMode.automation != .off {
            await reportEnacted(wasEnacted: error == nil && enacted)
        }
    }

    private func verifyStatus() -> Error? {
        guard let pump = pumpManager else {
            return APSError.invalidPumpState(message: String(localized: "Pump not set"))
        }
        guard UntetheredGate.phoneMayDose else {
            return APSError.invalidPumpState(message: String(localized: "The watch is in charge of the pump"))
        }
        guard !UntetheredGate.watchRecordsPending else {
            return APSError.invalidPumpState(
                message: String(
                    localized: "The watch's records aren't in yet, so insulin on board is incomplete. Try again in a minute."
                )
            )
        }
        let status = pump.status.pumpStatus

        guard !status.bolusing else {
            return APSError.invalidPumpState(message: String(localized: "Pump is bolusing"))
        }

        guard !status.suspended else {
            return APSError.invalidPumpState(message: String(localized: "Pump suspended"))
        }

        return nil
    }

    private func autosense() async throws -> Bool {
        let autosense = await storage.retrieveAsync(OpenAPS.Settings.autosense, as: Autosens.self)
        guard OrefPipeline.autosensIsCurrent(autosense, now: Date()) else {
            let result = try await openAPS.autosense(
                shouldSmoothGlucose: settingsManager.settings.smoothGlucose
            )
            return result != nil
        }

        return false
    }

    /// Calculates and stores the Total Daily Dose (TDD)
    private func calculateAndStoreTDD() async throws {
        guard let pumpManager else { return }

        let basalProfile = storage.retrieve(OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self) ?? []

        // Calculate TDD; uncovered gaps are inferred from the basal profile in memory
        let tddResult = try await tddStorage.calculateTDD(
            pumpManager: pumpManager,
            pumpHistory: pumpHistoryStorage.getPumpHistory(),
            basalProfile: basalProfile
        )

        // Store TDD in Core Data
        await tddStorage.storeTDD(tddResult, at: Date())
    }

    @discardableResult private func determineBasal() async throws -> Determination? {
        // Keep BG impact on ISF consistent with TDD-based ISF before anything reads it (AAPS
        // 3d9d471dbb, f393d02e55). The engine already enforces it at read time; this writes it back
        // so the settings screen shows what the engine uses.
        reconcileBoostSensitivitySettings()
        // Before the determination, so Boost's first cycle is sized by its starting SMB minutes.
        seedBoostSmbBasalMinutes()

        // One-shot: on first switch to Boost V5 active, seed the V5 knobs from the user's own prior
        // (oref) dosing history. Guarded + self-contained; never throws into the dose path.
        await maybeAutoConfigureBoostV5()

        // Periodic re-derivation, every 7 days over a 28-day window (AAPS 2026-08-03). Detached
        // deliberately: the derivation reads a month of glucose and pump history, and nothing that
        // large belongs on the dose path. AAPS moved it off for the same reason. A failure is
        // swallowed, so it can never affect this cycle.
        // Not while onboarding still owns a knob (AAPS maybeRedrive ONBOARDING_INCOMPLETE): a switch
        // re-derivation wrote would otherwise read to onboarding as set by the person, and freeze.
        let onboardingDone = BoostAutoConfigKnob.allCases
            .allSatisfy { settingsManager.preferences.boostV5AutoConfigResolved.contains($0.rawValue) }
        if settingsManager.preferences.boostMode == .active, onboardingDone, BoostRedriveStore.isDue(now: Date()) {
            Task.detached(priority: .utility) { [weak self] in
                guard BoostRedriveStore.tryBeginRun() else { return }
                defer { BoostRedriveStore.endRun() }
                // Checked again under the run lock: a run by hand may have finished meanwhile.
                guard BoostRedriveStore.isDue(now: Date()) else { return }
                await self?.redriveBoostAutoConfig()
            }
        }

        try await calculateAndStoreTDD()

        var invalidGlucoseError: String?

        // Fetch glucose and run validation on the same context to avoid cross-context property access.
        let validationContext = CoreDataStack.shared.newTaskContext()
        validationContext.name = "determineBasal.validation"

        let isValidGlucoseData = await validationContext.perform { [weak self] in
            guard let self else { return false }

            let glucose: [GlucoseStored]
            do {
                glucose = try self.fetchGlucose(
                    on: validationContext,
                    predicate: NSPredicate.predicateForOneHourAgo,
                    fetchLimit: 6
                )
            } catch {
                warning(.loop, "Fetching glucose for validation failed", error: error)
                return false
            }

            guard glucose.count > 2 else {
                debug(.loop, "Glucose check failed: \(glucose.count) readings in the last hour, need 3")
                invalidGlucoseError =
                    String(
                        localized: "Not enough glucose data. You need at least three glucose readings in the last six hours to run the algorithm."
                    )
                return false
            }

            let dateOfLastGlucose = glucose.first?.date
            guard dateOfLastGlucose ?? Date() >= Date().addingTimeInterval(-12.minutes.timeInterval) else {
                debug(.loop, "Glucose check failed: latest reading older than 12 min")
                invalidGlucoseError =
                    String(localized: "Glucose data is stale. The most recent glucose reading is from more than 12 minutes ago.")
                return false
            }

            info(.loop, "Glucose ready: BG \(glucose.first?.glucose ?? 0) mg/dL, \(glucose.count) recent readings")
            return true
        }

        do {
            let now = Date()

            // put profile creation up front since autosens needs it
            try await openAPS.createProfiles(for: settingsManager.settings.dosingMode)
            let currentTemp = try await fetchCurrentTempBasal(date: now)
            _ = try await autosense()

            // Boost: advance the activity/sleep state machine on the loop cadence (AAPS runs its
            // sleep detector every invoke). Without this the detector only updates on HealthKit
            // observer callbacks, which go quiet overnight exactly when drought-based sleep should
            // engage — leaving the snapshot stale and silently disengaging night-mode suppression.
            // Awaited so this cycle's determination reads the freshly-written snapshot, for at most
            // 20 s: a HealthKit query that never called back once held the loop for 19 min. The
            // snapshot's 30-min staleness guard is the backstop. Only when Boost is enabled — when
            // off, nothing reads the snapshot, so the HealthKit work would be pure waste.
            let boostPrefs = storage.retrieve(OpenAPS.Settings.preferences, as: Preferences.self)
            let boostEnabled = (boostPrefs?.boostMode ?? .off) != .off
            if boostEnabled {
                await boostActivityMonitor.refresh()
            }

            // Composed brake-floor hypo-gate (2026-07-08, AAPS 9110ef2520 + 8b492a08e7). The floor is
            // insulin-ADDING, so it may engage only while the user's trailing-14d TBR<63 < 2.0% AND
            // TBR<70 < 3.5% (fail-closed). A 14d metric barely moves within an hour, so recompute at
            // most hourly and only while a reader of it is live; otherwise the 14d BG scan is skipped.
            // BoostV5Adapter ANDs the cached result into composedFloorActive, the velocity-budget floor
            // and, since Boost 6.3.0 (AAPS 2221fcb96c), aggressive early confirm. `isNeeded` lists every
            // reader: the floors in active mode, aggressive early confirm in shadow too, as in AAPS.
            if BoostComposedFloorGate.isNeeded(boostPrefs),
               BoostComposedFloorGate.shouldRecompute(now: now)
            {
                let since = now.addingTimeInterval(-14 * 86400)
                // dev's `fetchGlucose` is synchronous and context-bound: fetch and read the managed
                // objects inside the context's own `perform`, returning plain Ints.
                let floorContext = CoreDataStack.shared.newTaskContext()
                floorContext.name = "boostComposedFloorGate"
                let values = try await floorContext.perform {
                    let bgs = try self.fetchGlucose(
                        on: floorContext,
                        predicate: NSPredicate(format: "date >= %@", since as NSDate),
                        // No count limit: on a one-minute CGM a cap kept only the newest few days.
                        batchSize: 1000
                    )
                    return bgs.compactMap { Int($0.glucose) }.filter { (20 ... 600).contains($0) }
                }
                BoostComposedFloorGate.update(now: now, glucoseValuesMgdl: values)
            }

            let determination = try await openAPS.determineBasal(
                for: settingsManager.settings.dosingMode,
                currentTemp: currentTemp,
                supportedBasalRates: supportedBasalRates,
                shouldSmoothGlucose: settingsManager.settings.smoothGlucose,
                clock: now
            )
            iobFileDidUpdate.send(())

            guard isValidGlucoseData else {
                throw APSError.glucoseError(message: "Glucose validation failed")
            }

            if let determination = determination {
                let whyNoForecast = determination.eventualBG == nil ? ", reason: \(determination.reason)" : ""
                info(
                    .loop,
                    "Determination: eventual BG \(determination.eventualBG.map { "\($0) mg/dL" } ?? "none"), temp basal \(determination.rate.map { "\($0) U/h for \(determination.duration ?? 0) min" } ?? "none"), SMB \(determination.units ?? 0) U" +
                        whyNoForecast
                )
                // Capture weak self in closure
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.broadcaster.notify(DeterminationObserver.self, on: .main) {
                        $0.determinationDidUpdate(determination)
                    }
                }
            }
            return determination
        } catch {
            iobFileDidUpdate.send(())

            // if we have a glucose validation error we might still run
            // determineBasal to try to get IoB and CoB updates but we
            // know that it will fail, so the invalidGlucoseError always
            // takes priority
            if let invalidGlucoseError = invalidGlucoseError {
                throw APSError.apsError(message: invalidGlucoseError)
            } else {
                throw APSError.apsError(message: "Error determining basal: \(error.localizedDescription)")
            }
        }
    }

    func determineBasalSync() async throws {
        // the watch's determinations arrive with its history
        guard UntetheredGate.phoneMayDose else { return }
        await loopGuard.waitForLoop()
        guard await loopGuard.tryStartStandaloneDetermination() else {
            debug(.loop, "Standalone determination skipped: one is already running")
            return
        }
        do {
            try await determineBasal()
        } catch {
            await loopGuard.finishStandaloneDetermination()
            throw error
        }
        await loopGuard.finishStandaloneDetermination()
    }

    func simulateDetermineBasal(
        simulatedCarbsAmount: Decimal,
        simulatedBolusAmount: Decimal,
        simulatedCarbsDate: Date? = nil
    ) async -> Determination? {
        do {
            let temp = try await fetchCurrentTempBasal(date: Date.now)
            return try await openAPS.determineBasal(
                for: settingsManager.settings.dosingMode,
                currentTemp: temp,
                supportedBasalRates: supportedBasalRates,
                shouldSmoothGlucose: settingsManager.settings.smoothGlucose,
                clock: Date(),
                simulatedCarbsAmount: simulatedCarbsAmount,
                simulatedBolusAmount: simulatedBolusAmount,
                simulatedCarbsDate: simulatedCarbsDate,
                simulation: true
            )
        } catch {
            warning(.algorithm, "Simulated determination failed", error: error)
            return nil
        }
    }

    /// The paired pump's deliverable basal rates, for the algorithm to round against.
    /// Rounded to 3 dp because the kits build their tables as `Double(n) / 20` and similar, and the
    /// resulting binary error would push an entry just above the clean rate it is meant to match.
    private var supportedBasalRates: [Decimal] {
        (pumpManager?.supportedBasalRates ?? []).map { Decimal($0).rounded(scale: 3) }
    }

    func roundBolus(amount: Decimal) -> Decimal {
        guard let pump = pumpManager else { return amount }
        let rounded = Decimal(pump.roundToSupportedBolusVolume(units: Double(amount)))
        let maxBolus = Decimal(pump.roundToSupportedBolusVolume(units: Double(settingsManager.pumpSettings.maxBolus)))
        return min(rounded, maxBolus)
    }

    func enactBolus(amount: Double, isSMB: Bool, completion: ((BolusEnactmentResult) -> Void)?) async {
        let requestedAt = Date()
        // kk-boost: no other bolus between the parts of a split bolus (a remote one, a second from the screen); a
        // part of a plan stopped meanwhile doesn't go either
        let splitPart = SplitBolusGate.currentPart
        if splitPart == nil, SplitBolusGate.isRunning {
            warning(.bolus, "Bolus of \(amount) U not enacted: a split bolus is under way")
            completion?(.failed(message: SplitBolusGate.busyMessage, error: nil))
            return
        }
        if let splitPart, SplitBolusGate.isStopped(splitPart) {
            completion?(.failed(message: SplitBolusGate.stoppedMessage, error: nil))
            return
        }
        // Answer every caller: a silent return here left the watch waiting on "Processing…" forever
        guard amount > 0 else {
            warning(.bolus, "Bolus of \(amount) U not enacted, amount must be above 0")
            completion?(.failed(message: Self.invalidBolusAmountMessage, error: nil))
            return
        }

        if let error = verifyStatus() {
            warning(.bolus, "Bolus of \(amount) U not enacted", error: error)
            processError(error)
            // Capture broadcaster and queue before async context
            let broadcaster = self.broadcaster
            Task { @MainActor in
                broadcaster?.notify(BolusFailureObserver.self, on: .main) {
                    $0.bolusDidFail()
                }
            }
            completion?(.failed(
                message: String(localized: "Error! Failed to enact bolus.", comment: "Error message for enacting a bolus"),
                error: nil
            ))
            return
        }

        guard let pump = pumpManager else {
            completion?(.failed(
                message: String(localized: "Error! Failed to enact bolus.", comment: "Error message for enacting a bolus"),
                error: nil
            ))
            return
        }

        let roundedAmount = pump.roundToSupportedBolusVolume(units: amount)

        guard roundedAmount > 0 else {
            warning(.bolus, "Bolus of \(amount) U not enacted, rounds to 0 U on this pump")
            completion?(.failed(message: Self.invalidBolusAmountMessage, error: nil))
            return
        }

        debug(.bolus, "Enacting bolus \(roundedAmount) U, \(isSMB ? "automatic" : "manual")")

        do {
            if let splitPart, SplitBolusGate.isStopped(splitPart) {
                completion?(.failed(message: SplitBolusGate.stoppedMessage, error: nil))
                return
            }
            try await pump.enactBolus(doseId: UUID(), units: roundedAmount, automatic: isSMB)
            // kk-boost: the last part of a split bolus is with the pump: the loop that follows counts all of it
            if let splitPart { SplitBolusGate.partStarted(splitPart) }
            PhoneLastDose.note()
            info(.bolus, "Bolus enacted: \(roundedAmount) U, \(isSMB ? "automatic" : "manual")")
            bolusProgress.send(0)
            completion?(.enacted(
                message: String(localized: "Bolus enacted successfully.", comment: "Success message for enacting a bolus")
            ))
            if !isSMB {
                do {
                    try await determineBasalSync()
                } catch {
                    warning(.loop, "Determination after manual bolus failed", error: error)
                }
            }
        } catch let bolusError {
            error(.bolus, "Bolus of \(roundedAmount) U failed", error: bolusError)
            lastError.send(APSError.pumpError(bolusError))
            // Refused before anything reached the pod: the watch had just looked at it, which counts as another
            // controller's session. The phone now asks the watch, and once it answers "not holding" the loop runs
            // again by itself (10 November, third tester: each refused loop dosed again within 5–8 s). Nothing was
            // given, so a bolus asked for by hand says that plainly instead of "check pump history"; an SMB says
            // nothing, as the loop that follows decides afresh.
            var retryError: Error?
            if String(describing: bolusError).contains("Another controller has used this pod") {
                if !isSMB, splitPart.map({ !SplitBolusGate.isStopped($0) }) ?? true {
                    switch await retryRefusedBolus(
                        units: roundedAmount,
                        requestedAt: requestedAt,
                        refusedAt: Date(),
                        pump: pump
                    ) {
                    case .given:
                        if let splitPart { SplitBolusGate.partStarted(splitPart) }
                        PhoneLastDose.note()
                        info(.bolus, "Bolus enacted on the second try: \(roundedAmount) U, manual")
                        bolusProgress.send(0)
                        completion?(.enacted(
                            message: String(localized: "Bolus enacted successfully.", comment: "Success message for enacting a bolus")
                        ))
                        do {
                            try await determineBasalSync()
                        } catch {
                            warning(.loop, "Determination after manual bolus failed", error: error)
                        }
                        return
                    case let .failed(error):
                        // the second try reached the pod and failed there: what it gave isn't known
                        retryError = error
                    case .notTried,
                         .refusedAgain:
                        break
                    }
                }
            }
            if retryError == nil, String(describing: bolusError).contains("Another controller has used this pod") {
                // the refusal may also come from a session of the watch's the phone hadn't heard of: then the watch
                // has the pump (Ponytail's review, 15 November)
                let watchHasPump = await MainActor.run { () -> Bool in
                    let session = UntetheredGate.state.session
                    return !session.isIdle && !session.isCheckingForeignSession
                }
                let message = watchHasPump
                    ? String(
                        localized: "Nothing was given: the watch has the pump. Bolus on the watch.",
                        comment: "A bolus refused before it reached the pod, because the watch holds the pump"
                    )
                    : String(
                        localized: "Nothing was given: the watch was checking the pod. Please try again in a moment.",
                        comment: "A bolus refused before it reached the pod, because the watch had just looked at the pod"
                    )
                if isSMB {
                    debug(.bolus, "SMB of \(roundedAmount) U refused after the watch's look at the pod; the next loop decides")
                } else {
                    issueAlertForCategory(.bolusFailed, title: String(localized: "Bolus not given"), body: message)
                    let broadcaster = self.broadcaster
                    Task { @MainActor in
                        broadcaster?.notify(BolusFailureObserver.self, on: .main) {
                            $0.bolusDidFail()
                        }
                    }
                }
                // refused before it reached the pod: nothing was given
                completion?(.failed(message: message, error: bolusError))
                return
            }
            // with the iPhone's Bluetooth off the pump reads as "not connected": say why (28 October, flight mode)
            let bluetoothOff = await MainActor.run { self.bluetoothManager?.bluetoothState == .poweredOff }
            let reason = bluetoothOff
                ? String(localized: "The iPhone's Bluetooth is off, so it couldn't reach the pump.")
                : (retryError ?? bolusError).localizedDescription
            issueAlertForCategory(
                .bolusFailed,
                title: String(localized: "Bolus failed"),
                body: String(localized: "Check pump history before repeating.")
                    + "\n\n\(reason)"
            )
            if !isSMB {
                let broadcaster = self.broadcaster
                Task { @MainActor in
                    broadcaster?.notify(BolusFailureObserver.self, on: .main) {
                        $0.bolusDidFail()
                    }
                }
            }
            completion?(.failure(
                message: String(localized: "Error! Bolus failed with error: \(reason)"),
                error: retryError ?? bolusError
            ))
        }
    }

    enum RefusedBolusRetry {
        case given
        case notTried
        case refusedAgain
        case failed(Error)
    }

    /// How long after the request the second try may start: a bolus asked for on the watch is then answered before the
    /// watch's 15 s acknowledgement wait ends, the bolus command taking a few seconds more. From the request, not the
    /// refusal: a slow first connect can take most of it (Claude Fable's review, 14 November).
    static let refusedBolusRetryWindow: TimeInterval = 11

    /// A bolus asked for by hand, refused before anything reached the pod because the watch had just looked at it.
    /// The phone asks the watch at once and, when the watch doesn't hold the pump, has it back within a second or two
    /// (third tester, 12 November: a 1.4 U bolus refused, the pump back on the phone 2 s later). The bolus is then given once
    /// more by itself instead of asking for it again; only after a return that ended a look and whose audit found no
    /// insulin from elsewhere, if no other dose went out since the refusal and none is running, and only within
    /// `refusedBolusRetryWindow`. The pump's return starts a loop: the second try waits for it and holds the loop off
    /// while it runs, so the loop's SMB and the bolus never pass each other unseen.
    private func retryRefusedBolus(
        units: Double,
        requestedAt: Date,
        refusedAt: Date,
        pump: PumpManager
    ) async -> RefusedBolusRetry {
        let deadline = requestedAt.addingTimeInterval(Self.refusedBolusRetryWindow)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard (PhonePumpReturn.date ?? .distantPast) > refusedAt else { continue }
            guard (PhonePumpReturn.cleanLookDate ?? .distantPast) > refusedAt else {
                debug(.bolus, "Refused bolus of \(units) U not tried again: the pump came back from more than a look")
                return .notTried
            }
            // the loop the return started goes first, then none starts until this try is done
            await loopGuard.waitForLoop()
            guard await loopGuard.tryClaim() else { continue }
            let outcome = await tryRefusedBolusOnce(units: units, refusedAt: refusedAt, deadline: deadline, pump: pump)
            await loopGuard.finish()
            // a loop the claim held off runs now, with this bolus (if given) in its records; as at the return, only for a
            // reading no loop has had yet
            if (glucoseStorage.lastGlucoseDate() ?? .distantPast) > lastLoopDate { heartbeat(date: Date()) }
            return outcome
        }
        debug(.bolus, "Refused bolus of \(units) U not tried again: the pump didn't come back in time")
        return .notTried
    }

    private func tryRefusedBolusOnce(
        units: Double,
        refusedAt: Date,
        deadline: Date,
        pump: PumpManager
    ) async -> RefusedBolusRetry {
        guard Date() < deadline, UntetheredGate.phoneMayDose,
              (PhoneLastDose.date ?? .distantPast) < refusedAt,
              !pump.status.pumpStatus.bolusing
        else {
            debug(.bolus, "Refused bolus of \(units) U not tried again: a dose went out meanwhile, it is too late, or the phone may not dose")
            return .notTried
        }
        debug(.bolus, "Bolus of \(units) U was refused after the watch's look at the pod; the pump is back, trying once more")
        do {
            try await pump.enactBolus(doseId: UUID(), units: units, automatic: false)
            return .given
        } catch {
            if String(describing: error).contains("Another controller has used this pod") {
                warning(.bolus, "Second try of the bolus of \(units) U refused as well; nothing was given")
                return .refusedAgain
            }
            return .failed(error)
        }
    }

    static let invalidBolusAmountMessage = String(
        localized: "Error! Bolus amount must be greater than 0 U.",
        comment: "Error message when a bolus of zero or less is requested"
    )

    func cancelBolus(_ callback: ((Bool, String) -> Void)?) async {
        // kk-boost: cancelling a part of a split bolus stops the parts still to come
        let stoppedPlan = await SplitBolus.shared.stop(reason: String(localized: "The bolus was cancelled."))
        guard let pump = pumpManager, pump.status.pumpStatus.bolusing else {
            if stoppedPlan { callback?(true, String(localized: "Split bolus stopped.")) }
            return
        }
        debug(.bolus, "Cancelling bolus")
        do {
            _ = try await pump.cancelBolus()
            info(.bolus, "Bolus cancelled")
            callback?(true, String(localized: "Bolus cancelled successfully.", comment: "Success message for canceling a bolus"))
        } catch let cancelError {
            error(.bolus, "Bolus cancellation failed", error: cancelError)
            lastError.send(APSError.pumpError(cancelError))
            issueAlertForCategory(
                .bolusFailed,
                title: String(localized: "Bolus cancellation failed"),
                body: String(localized: "Try again.") + "\n\n\(cancelError.localizedDescription)"
            )
            callback?(
                false,
                String(
                    localized: "Error! Bolus cancellation failed with error: \(cancelError.localizedDescription)",
                    comment: "Error message for canceling a bolus"
                )
            )
        }
        clearBolusReporter()
    }

    private func fetchCurrentTempBasal(date: Date) async throws -> TempBasal {
        let context = CoreDataStack.shared.newTaskContext()
        context.name = "fetchCurrentTempBasal"
        let results = try await CoreDataStack.shared.fetchEntitiesAsync(
            ofType: PumpEventStored.self,
            onContext: context,
            predicate: NSPredicate.recentPumpHistory,
            key: "timestamp",
            ascending: false,
            fetchLimit: 1,
            relationshipKeyPathsForPrefetching: ["tempBasal"]
        )

        let fetchedTempBasal = await context.perform {
            guard let fetchedResults = results as? [PumpEventStored],
                  let tempBasalEvent = fetchedResults.first,
                  let tempBasal = tempBasalEvent.tempBasal,
                  let eventTimestamp = tempBasalEvent.timestamp
            else {
                return TempBasal(duration: 0, rate: 0, temp: .absolute, timestamp: date)
            }

            let delta = Int((date.timeIntervalSince1970 - eventTimestamp.timeIntervalSince1970) / 60)
            let duration = max(0, Int(tempBasal.duration) - delta)
            let rate = tempBasal.rate as? Decimal ?? 0
            return TempBasal(duration: duration, rate: rate, temp: .absolute, timestamp: date)
        }

        guard let state = pumpManager?.status.basalDeliveryState else { return fetchedTempBasal }

        switch state {
        case .active,
             .pumpInoperable:
            return TempBasal(duration: 0, rate: 0, temp: .absolute, timestamp: date)
        case let .tempBasal(dose):
            let rate = Decimal(dose.unitsPerHour)
            let durationMin = max(0, Int((dose.endDate.timeIntervalSince1970 - date.timeIntervalSince1970) / 60))
            return TempBasal(duration: durationMin, rate: rate, temp: .absolute, timestamp: date)
        default:
            return fetchedTempBasal
        }
    }

    /// Returns false when the determination is skipped because the pump is suspended.
    private func enactDetermination(id: UUID?) async throws -> Bool {
        // only the determination this cycle saved; never fall back to an older one
        let context = CoreDataStack.shared.newTaskContext()
        context.name = "enactDetermination"
        guard let id, let values = try await Self.dosingValues(ofDeterminationWithID: id, on: context) else {
            throw APSError.apsError(message: "Determination not found")
        }

        guard let pump = pumpManager else {
            throw APSError.apsError(message: "Pump not set")
        }

        if pump.status.pumpStatus.suspended {
            info(.loop, "Determination not enacted: pump suspended")
            return false
        }

        // Unable to do temp basal during manual temp basal 😁
        if isManualTempBasal {
            throw APSError.manualBasalTemp(message: "Loop not possible during the manual basal temp")
        }

        // kk-boost: while a split bolus runs, the loop sees only its parts given so far and would add insulin for the
        // rest: no SMB and no temp basal above zero until its last part is with the pump. A zero temp still goes.
        if SplitBolusGate.isRunning {
            let (rate, duration, _, tempBasalDoseId, _) = values
            if let rate, let duration, rate.decimalValue == 0 {
                try await performBasal(pump: pump, doseId: tempBasalDoseId, rate: rate, duration: duration)
                info(.loop, "Zero temp enacted during a split bolus; no SMB")
                return true
            }
            info(.loop, "Determination not enacted: a split bolus is under way")
            return false
        }

        let (rateDecimal, durationInSeconds, smbToDeliver, tempBasalDoseId, smbDoseId) = values

        if let rate = rateDecimal, let duration = durationInSeconds {
            try await performBasal(pump: pump, doseId: tempBasalDoseId, rate: rate, duration: duration)
            PhoneLastDose.note()
            info(.loop, "Temp basal enacted: \(rate) U/h for \(Int(duration / 60)) min")
        }

        // only perform a bolus if smbToDeliver is > 0
        if let smb = smbToDeliver, smb.compare(NSDecimalNumber(value: 0)) == .orderedDescending,
           UntetheredGate.watchRecordsMissing
        {
            info(.loop, "SMB \(smb) U not given: the watch's records aren't in yet (untethered)")
        } else if let smb = smbToDeliver, smb.compare(NSDecimalNumber(value: 0)) == .orderedDescending {
            try await performBolus(pump: pump, doseId: smbDoseId, smbToDeliver: smb)
            PhoneLastDose.note()
            info(.loop, "SMB enacted: \(smb) U")
        }
        return true
    }

    /// Temp basal, SMB and their dose ids of the determination with this id; nil if it wasn't saved or was already
    /// enacted. A determination from before the dose ids gets new ones.
    static func dosingValues(ofDeterminationWithID id: UUID, on context: NSManagedObjectContext) async throws
        -> (NSDecimalNumber?, TimeInterval?, NSDecimalNumber?, UUID, UUID)?
    {
        try await context.perform {
            let request = OrefDetermination.fetchRequest() as NSFetchRequest<OrefDetermination>
            request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
            request.fetchLimit = 1
            guard let determination = try context.fetch(request).first, !determination.enacted else { return nil }

            let rate = determination.rate
            let duration = determination.duration.flatMap { TimeInterval(truncating: $0) * 60 }
            let smbToDeliver = determination.smbToDeliver ?? 0

            return (rate, duration, smbToDeliver, determination.tempBasalDoseId ?? UUID(), determination.smbDoseId ?? UUID())
        }
    }

    private func performBasal(pump: PumpManager, doseId: UUID, rate: NSDecimalNumber, duration: TimeInterval) async throws {
        // the algorithm already floored this against the pump's own table, so don't floor it
        // again here: the Decimal -> Double hop can land a hair low and cost a whole increment
        let unitsPerHour = rate.decimalValue.nearestDouble
        if pump.roundToSupportedBasalRate(unitsPerHour: unitsPerHour) != unitsPerHour {
            debug(.pump, "Temp basal \(unitsPerHour) U/h is not on the pump's rate table")
        }
        try await pump.enactTempBasal(doseId: doseId, unitsPerHour: unitsPerHour, for: duration)
    }

    private func performBolus(pump: PumpManager, doseId: UUID, smbToDeliver: NSDecimalNumber) async throws {
        // Safety clamp: an automatic SMB must never exceed the user's configured Max Bolus, mirroring
        // the manual path (roundBolus). Guards against an over-large determination (e.g. a Boost
        // override) reaching the pump unclamped.
        //
        // The requested volume is not re-rounded, following the same reasoning as performBasal
        // above: the algorithm already floored it against the pump's table, and the Decimal -> Double
        // hop can land a hair low and cost a whole increment. Only the cap goes through
        // roundToSupportedBolusVolume, so a clamped dose is still a volume the pump can deliver.
        let requested = smbToDeliver.decimalValue.nearestDouble
        let maxBolus = pump.roundToSupportedBolusVolume(units: settingsManager.pumpSettings.maxBolus.nearestDouble)
        try await pump.enactBolus(doseId: doseId, units: min(requested, maxBolus), automatic: true)
        bolusProgress.send(0)
    }

    private func reportEnacted(wasEnacted: Bool) async {
        do {
            guard let determinationID = try await determinationStorage
                .fetchLastDeterminationObjectID(predicate: NSPredicate.predicateFor30MinAgoForDetermination).first
            else {
                debug(.loop, "No recent determination to mark as enacted")
                return
            }

            let context = CoreDataStack.shared.newTaskContext()
            context.name = "reportEnacted"
            try await context.perform {
                guard let determinationUpdated = try context
                    .existingObject(with: determinationID) as? OrefDetermination
                else {
                    debug(.loop, "Determination to mark as enacted no longer exists")
                    return
                }

                determinationUpdated.timestamp = Date()
                determinationUpdated.enacted = wasEnacted
                determinationUpdated.isUploadedToNS = false

                guard context.hasChanges else { return }
                try context.save()
                debug(.loop, "Determination marked as \(wasEnacted ? "enacted" : "not enacted")")
            }
        } catch {
            warning(.storage, "Saving the enacted status failed", error: error)
        }
    }

    private func roundDouble(_ double: Double, _ digits: Double) -> Double {
        let rounded = round(Double(double) * pow(10, digits)) / pow(10, digits)
        return rounded
    }

    // Boost auto-config knobs: the shared BoostAutoConfigKnob enum lives in BoostV5Core (with the
    // per-knob resolution helpers). maxIOB / maxBolus are deliberately NOT managed in Trio: the
    // suggestion merely carries the user's existing values over, so writing them back would be an
    // identity write.

    /// Current value of a double knob in `p` (the Preferences struct always has a value, so
    /// "stored" == current). `fastCarbConfirm` is boolean and never reaches this.
    private static func boostKnobValue(_ knob: BoostAutoConfigKnob, _ p: Preferences) -> Double {
        func dbl(_ d: Decimal) -> Double { Double(truncating: d as NSNumber) }
        switch knob {
        case .aggression: return dbl(p.boostV5Aggression)
        case .hypoCaution: return dbl(p.boostV5HypoCaution)
        case .confirmedCapU: return dbl(p.boostV5ConfirmedCapU)
        case .committedCapU: return dbl(p.boostV5CommittedCapU)
        case .cumulativeSmbCap60Min: return dbl(p.boostCumulativeSmbCap60Min)
        case .boostBolus: return dbl(p.boostBolus)
        case .primerCapU: return dbl(p.boostV5PrimerCapU)
        case .aggressiveEarlyConfirm,
             .fastCarbConfirm,
             .primerTbrFallback,
             .velocityBudgetFloor: return 0 // boolean knobs — handled separately by the caller
        }
    }

    /// "User (or an imported preset) has tuned this knob": the caps use their explicit per-knob
    /// `…UserSet` flags (set only when the user moves the slider) OR the any-era
    /// value-vs-factory test; the remaining knobs use the value test alone. The value test
    /// recognises EVERY factory default the knob has ever shipped with (AAPS fe9d8a1a13 amendment
    /// #1 — Trio's cap defaults changed in 5cf1abb84, so a Preferences JSON persisted before
    /// 2026-06-26 carries 1.0/0.25 that must read as at-factory, not user-tuned).
    private static func boostKnobUserTuned(
        _ knob: BoostAutoConfigKnob,
        _ p: Preferences,
        stock: Preferences
    ) -> Bool {
        switch knob {
        case .fastCarbConfirm:
            return p.boostV5FastCarbConfirm != stock.boostV5FastCarbConfirm
        case .aggressiveEarlyConfirm:
            return p.boostV5AggressiveEarlyConfirm != stock.boostV5AggressiveEarlyConfirm
        case .velocityBudgetFloor:
            return p.boostV5VelocityBudgetActive != stock.boostV5VelocityBudgetActive
        case .primerTbrFallback:
            return p.boostV5PrimerTbrFallback != stock.boostV5PrimerTbrFallback
        case .confirmedCapU where p.boostV5ConfirmedCapUUserSet,
             .committedCapU where p.boostV5CommittedCapUUserSet,
             .cumulativeSmbCap60Min where p.boostCumulativeSmbCap60MinUserSet:
            return true
        default:
            return BoostV5AutoConfigApply.isUserTuned(
                storedValue: boostKnobValue(knob, p),
                factoryDefaults: BoostV5AutoConfigApply.factoryDefaults(
                    knob, currentDefault: boostKnobValue(knob, stock)
                )
            )
        }
    }

    /// The run-now action in Advanced Boost. The same re-derivation as the scheduled one, at least a
    /// day after the last run of either kind: each run moves a setting at most a quarter of the way
    /// and some changes wait for two runs to agree, so repeated presses would otherwise step a cap
    /// up within minutes.
    func runBoostAutoConfigNow(overrideHypoProtections: Bool) async -> [String] {
        guard settingsManager.preferences.boostMode == .active else {
            return ["Auto-config runs only with Boost Active."]
        }
        let onboardingDone = BoostAutoConfigKnob.allCases
            .allSatisfy { settingsManager.preferences.boostV5AutoConfigResolved.contains($0.rawValue) }
        // Before first set-up has resolved every knob, a re-derivation write would read to onboarding
        // as set by the person and freeze it (the same reason the scheduled run waits).
        guard onboardingDone else {
            return ["First set-up has not finished yet. It runs on the loop once Boost is Active and there is enough history."]
        }
        guard BoostRedriveStore.tryBeginRun() else {
            return ["An auto-config run is already in progress."]
        }
        defer { BoostRedriveStore.endRun() }
        if let hours = BoostRedriveStore.hoursSinceLastRun(now: Date()), hours < 24 {
            return [String(
                format: "Auto-config last ran %.0f hours ago. Runs are at least 24 hours apart; the next is possible in %.0f hours.",
                hours, (24 - hours).rounded(.up)
            )]
        }
        return await redriveBoostAutoConfig(overrideHypoProtections: overrideHypoProtections)
    }

    /// Auto-config: when the user runs Boost V5 active, seed the V5 knobs from their own
    /// last-14-day prior (oref) dosing + glycaemia. Suggestion-only: writes a knob ONLY while the
    /// user hasn't tuned it (caps: `…UserSet` flag; others: value differs from EVERY factory
    /// default the knob ever shipped with — old-build users aren't frozen at an old era's value,
    /// AAPS fe9d8a1a13). Dose-cap RAISES are additionally held back (surfaced as suggestions via
    /// the router) when the 14-day TBR<70 exceeds `BoostV5AutoConfigApply.tbrRaiseGuardPct`.
    /// Each knob resolves individually (AAPS b2c0705e5e, see `BoostV5AutoConfigApply`): applied
    /// once, or skipped-because-user-tuned, or held-as-TBR-suggestion, and then never revisited —
    /// the legacy global `boostV5AutoConfigDone` one-shot suppressed knobs ADDED to auto-config
    /// later (and could be carried in via a settings import); a set legacy flag migrates to
    /// per-knob marks (tuned knobs resolved, at-stock knobs re-derivable) and is cleared. A
    /// versioned schema re-migration (AAPS 131923247e) re-audits persisted marks when the
    /// resolution semantics change. If there isn't enough history yet, nothing resolves and every
    /// open knob retries on a later cycle. Fully self-contained — any error is logged and
    /// swallowed, never affecting dosing.
    ///
    /// NOTE: written against verified Trio APIs but NOT yet compiled in Xcode — confirm the field
    /// names `PumpHistoryEvent.timestamp`, `GlucoseStored.glucose`/`.date`, and `pumpSettings.maxBolus`
    /// on first build.
    /// Periodic re-derivation of the derived Boost knobs (AAPS 2026-08-03, second revision).
    ///
    /// Runs off the dose path on a 7-day cadence over a 28-day window. The decision is entirely in
    /// the unit-tested `BoostV5AutoConfigApply.redrive`; this gathers the history, supplies the
    /// baseline and pending ledgers, and writes what it is told to. Every failure is logged and
    /// swallowed.
    ///
    /// Note the window differs from onboarding's 14 days. Two independent 14-day derivations of the
    /// same fortnight differ by 0.69 U [0.30, 1.17] on the confirmed cap, which is noise-dominated
    /// for tracking a drift.
    @discardableResult private func redriveBoostAutoConfig(overrideHypoProtections: Bool = false) async -> [String] {
        BoostRedriveStore.markRun(now: Date())
        do {
            let since = Date().addingTimeInterval(-Double(BoostRedriveStore.windowDays) * 86400)
            let glucoseContext = CoreDataStack.shared.newTaskContext()
            glucoseContext.name = "boostRedriveGlucose"
            let summary: (values: [Int], firstDate: Date)? = try await glucoseContext.perform {
                let glucose = try self.fetchGlucose(
                    on: glucoseContext,
                    predicate: NSPredicate(format: "date >= %@", since as NSDate),
                    // No count limit: a one-minute CGM stores 1,440 readings a day, and a cap kept
                    // only the newest few days, so the history never reached the 7-day minimum.
                    batchSize: 1000
                )
                let values = glucose.compactMap { Int($0.glucose) }.filter { (20 ... 600).contains($0) }
                guard !values.isEmpty else { return nil }
                return (values, glucose.compactMap(\.date).min() ?? since)
            }
            guard let summary else {
                debug(.loop, "BoostV5 re-derivation: no glucose in the window — skipped")
                return ["No glucose in the last \(BoostRedriveStore.windowDays) days, so nothing was changed."]
            }
            let values = summary.values
            let n = values.count
            let tbr70 = 100.0 * Double(values.filter { $0 < 70 }.count) / Double(n)
            let sev54 = 100.0 * Double(values.filter { $0 < 54 }.count) / Double(n)
            let meanBg = Double(values.reduce(0, +)) / Double(n)
            let daysWithData = max(1, Int(Date().timeIntervalSince(summary.firstDate) / 86400))

            let history = (try? await pumpHistoryStorage.getPumpHistory()) ?? []
            let recent = history.filter { $0.timestamp >= since && ($0.type == .bolus || $0.type == .smb) }
            func amt(_ e: PumpHistoryEvent) -> Double? {
                e.amount.map { Double(truncating: $0 as NSNumber) }.flatMap { $0 > 0 ? $0 : nil }
            }
            let smb = recent.filter { $0.isSMB == true || $0.type == .smb }.compactMap(amt)
            let manual = recent.filter { !($0.isSMB == true || $0.type == .smb) }.compactMap(amt)

            var tddMedian = (smb + manual).reduce(0, +) / Double(daysWithData)
            if let pm = pumpManager {
                let windowHistory = history.filter { $0.timestamp >= since }
                let basalProfile = (try? await storage.retrieveAsync(
                    OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self
                )) ?? []
                if let tdd = try? await tddStorage.calculateTDD(
                    pumpManager: pm, pumpHistory: windowHistory, basalProfile: basalProfile
                ) {
                    let daily = Double(truncating: tdd.total as NSNumber) / Double(daysWithData)
                    if (5.0 ... 200.0).contains(daily) { tddMedian = daily }
                }
            }

            let maxBolus = Double(truncating: settingsManager.pumpSettings.maxBolus as NSNumber)
            guard let s = BoostV5AutoConfig.compute(BoostV5AutoConfig.PriorDosing(
                daysWithData: daysWithData, bgReadingCount: n, tddMedianU: tddMedian,
                manualBolusesU: manual, smbAmountsU: smb,
                tbrBelow70Pct: tbr70, timeBelow54Pct: sev54, meanGlucoseMgdl: meanBg,
                currentMaxBolusU: maxBolus
            )) else {
                debug(.loop, "BoostV5 re-derivation: insufficient history (days=\(daysWithData), bg=\(n))")
                return ["Not enough history yet (\(daysWithData) days, \(n) readings), so nothing was changed."]
            }

            // When the override lifts a guard that would otherwise hold, this run's votes go to a
            // separate ledger: a scheduled run must not complete a two-run confirmation with them.
            let separateVotes = BoostRedriveStore.voteLedger(
                overrideLiftsGuard: overrideHypoProtections &&
                    BoostV5AutoConfigApply.raiseGuardTripped(tbrBelow70Pct: tbr70, timeBelow54Pct: sev54)
            )
            var prefs = settingsManager.preferences
            let stock = Preferences()
            let resolutions = BoostV5AutoConfigApply.redrive(
                suggestion: s,
                tbrBelow70Pct: tbr70,
                timeBelow54Pct: sev54,
                overrideHypoProtections: overrideHypoProtections,
                storedValue: { Self.boostKnobValue($0, prefs) },
                currentDefault: { Self.boostKnobValue($0, stock) },
                baselineValue: { BoostRedriveStore.baseline($0) },
                pendingValue: { BoostRedriveStore.pending($0, overridden: separateVotes) },
                put: { knob, value in
                    switch knob {
                    case .aggression: prefs.boostV5Aggression = Decimal(value)
                    case .hypoCaution: prefs.boostV5HypoCaution = Decimal(value)
                    case .confirmedCapU: prefs.boostV5ConfirmedCapU = Decimal(value)
                    case .committedCapU: prefs.boostV5CommittedCapU = Decimal(value)
                    case .cumulativeSmbCap60Min: prefs.boostCumulativeSmbCap60Min = Decimal(value)
                    case .boostBolus: prefs.boostBolus = Decimal(value)
                    case .primerCapU: prefs.boostV5PrimerCapU = Decimal(value)
                    case .aggressiveEarlyConfirm,
                         .fastCarbConfirm,
                         .primerTbrFallback,
                         .velocityBudgetFloor: break // the on/off settings are re-evaluated below
                    }
                },
                setBaseline: { BoostRedriveStore.setBaseline($0, $1) },
                setPending: { BoostRedriveStore.setPending($0, $1, overridden: separateVotes) },
                isUserTuned: { Self.boostKnobUserTuned($0, prefs, stock: stock) },
                lastWritten: { BoostRedriveStore.lastWritten($0) },
                recordWritten: { BoostRedriveStore.recordWritten($0, $1) }
            )
            // Primer delivery route and the two insulin-adding switches, re-evaluated each window
            // (AAPS Boost 6.3.0, audit 16). The derivation's primerTbrFallback is the negation of
            // its well-controlled verdict.
            let route = BoostV5AutoConfigApply.resolvePrimerRoute(
                wellControlled: !s.primerTbrFallback,
                bgReadings: n,
                previousWellControlled: BoostRedriveStore.pendingFlag(BoostV5AutoConfigApply.primerRoutePrevWcKey),
                stored: prefs.boostV5PrimerTbrFallback,
                lastWritten: BoostRedriveStore.lastWrittenBool(.primerTbrFallback),
                put: { prefs.boostV5PrimerTbrFallback = $0 },
                recordWritten: { BoostRedriveStore.recordWrittenBool(.primerTbrFallback, $0) },
                recordWellControlled: { BoostRedriveStore.setPendingFlag(BoostV5AutoConfigApply.primerRoutePrevWcKey, $0) }
            )
            debug(.loop, "BoostV5 re-derivation: primerTbrFallback → \(route.reason)")
            let raiseGuard = BoostV5AutoConfigApply.raiseGuardTripped(
                tbrBelow70Pct: tbr70, timeBelow54Pct: sev54, overridden: overrideHypoProtections
            )
            if overrideHypoProtections {
                debug(.loop, "BoostV5 re-derivation: hypo protections overridden by the person for this run")
            }
            var switchLines: [String] = []
            for (knob, allowsOn) in [
                (BoostAutoConfigKnob.aggressiveEarlyConfirm, s.aggressiveEarlyConfirm),
                (.fastCarbConfirm, s.fastCarbConfirm)
            ] {
                let verdictKey = BoostV5AutoConfigApply.switchPreviousVerdictKey(knob)
                let isAec = knob == .aggressiveEarlyConfirm
                let r = BoostV5AutoConfigApply.resolveInsulinAddingSwitch(
                    allowsOn: allowsOn,
                    raiseGuard: raiseGuard,
                    bgReadings: n,
                    previousAllowsOn: BoostRedriveStore.pendingFlag(verdictKey, overridden: separateVotes),
                    stored: isAec ? prefs.boostV5AggressiveEarlyConfirm : prefs.boostV5FastCarbConfirm,
                    defaultValue: isAec ? stock.boostV5AggressiveEarlyConfirm : stock.boostV5FastCarbConfirm,
                    lastWritten: BoostRedriveStore.lastWrittenBool(knob),
                    userMarked: BoostRedriveStore.lastWritten(knob) == BoostV5AutoConfigApply.switchUserSetMark,
                    put: { if isAec { prefs.boostV5AggressiveEarlyConfirm = $0 } else { prefs.boostV5FastCarbConfirm = $0 } },
                    recordWritten: { BoostRedriveStore.recordWrittenBool(knob, $0) },
                    recordVerdict: { BoostRedriveStore.setPendingFlag(verdictKey, $0, overridden: separateVotes) }
                )
                debug(.loop, "BoostV5 re-derivation: \(knob.rawValue) → \(r.reason)")
                switchLines.append("\(knob.rawValue): \(r.reason)")
            }
            settingsManager.preferences = prefs
            for r in resolutions {
                debug(.loop, "BoostV5 re-derivation: \(r.knob.rawValue) → \(r.reason)")
            }
            let header = String(
                format: "%d days, %d readings. Time below 70: %.1f%%, below 54: %.1f%%.%@",
                daysWithData, n, tbr70, sev54, overrideHypoProtections ? " Hypo protections overridden." : ""
            )
            return [header] + resolutions.map { "\($0.knob.rawValue): \($0.reason)" } +
                ["primerTbrFallback: \(route.reason)"] + switchLines
        } catch {
            debug(.loop, "BoostV5 re-derivation failed (non-fatal): \(error)")
            return ["Auto-config failed: \(error.localizedDescription)"]
        }
    }

    /// Sets the two SMB basal-minutes settings to Boost's starting values the first time Boost is
    /// active, where they are above them (AAPS Boost 6.3.2 `seedSmbMinutes`; see
    /// `BoostV5AutoConfigApply.seedSmbBasalMinutes` for why above rather than unset). Once only:
    /// afterwards they are the person's to change. Whether it has run is bookkeeping, so it
    /// lives in UserDefaults like the other Boost stores.
    private func seedBoostSmbBasalMinutes() {
        var prefs = settingsManager.preferences
        guard prefs.boostMode == .active else { return }
        let seededKey = "boost.smbBasalMinutesSeeded"
        let r = BoostV5AutoConfigApply.seedSmbBasalMinutes(
            smb: Double(truncating: prefs.maxSMBBasalMinutes as NSNumber),
            uam: Double(truncating: prefs.maxUAMSMBBasalMinutes as NSNumber),
            alreadySeeded: UserDefaults.standard.bool(forKey: seededKey)
        )
        UserDefaults.standard.set(true, forKey: seededKey)
        var written: [String] = []
        if let v = r.smb { prefs.maxSMBBasalMinutes = Decimal(v)
            written.append("standard \(Int(v))") }
        if let v = r.uam { prefs.maxUAMSMBBasalMinutes = Decimal(v)
            written.append("UAM \(Int(v))") }
        guard !written.isEmpty else { return }
        settingsManager.preferences = prefs // persists + notifies via SettingsManager.didSet

        let what = written.joined(separator: "; ") + " minutes of basal"
        debug(.loop, "Boost SMB basal minutes set to Boost's starting values: \(what)")
        let content = Alert.Content(
            title: String(localized: "Boost SMB limits"),
            body: "Boost set the largest microbolus to its starting values: \(what). You can change them in the SMB settings.",
            acknowledgeActionButtonLabel: String(localized: "OK")
        )
        trioAlertManager.issueAlert(Alert(
            identifier: Alert.Identifier(
                managerIdentifier: "trio.boost",
                alertIdentifier: "boost.smbBasalMinutesSeed"
            ),
            foregroundContent: content,
            backgroundContent: content,
            trigger: .immediate,
            interruptionLevel: .active,
            sound: nil
        ))
    }

    /// Writes the result of `DynIsf.reconcileSensitivitySettings` back to preferences (AAPS
    /// `applySensitivitySettingsReconcile`, 3d9d471dbb and f393d02e55). With TDD-based ISF off, BG
    /// impact on ISF is set to 0; when TDD-based ISF is switched on, it is set back to the factory
    /// value once, detected from the state recorded at the previous run. No record only records,
    /// so an upgrade leaves a TDD user's BG impact as it is. The TDD state is bookkeeping rather than
    /// a setting, so it lives in UserDefaults, as the other Boost stores do.
    private func reconcileBoostSensitivitySettings() {
        var prefs = settingsManager.preferences
        guard prefs.boostMode != .off else { return }

        let lastUseTddKey = "boost.lastUseTdd"
        let lastUseTdd = UserDefaults.standard.object(forKey: lastUseTddKey) as? Bool
        let useTdd = prefs.boostUseTdd
        let velocityOnPct = Double(truncating: Preferences().boostDynIsfVelocity as NSNumber)
        let r = DynIsf.reconcileSensitivitySettings(
            useTdd: useTdd,
            velocityPct: Double(truncating: prefs.boostDynIsfVelocity as NSNumber),
            tddJustEnabled: DynIsf.isTddJustEnabled(lastUseTdd: lastUseTdd, useTdd: useTdd),
            velocityOnPct: velocityOnPct
        )
        if lastUseTdd != useTdd { UserDefaults.standard.set(useTdd, forKey: lastUseTddKey) }
        guard r.changed else { return }

        prefs.boostDynIsfVelocity = Decimal(r.velocityPct)
        settingsManager.preferences = prefs // persists + notifies via SettingsManager.didSet

        let what = "BG impact on ISF set to \(Int(r.velocityPct))%"
        let why = r.zeroedVelocity ? "TDD-based ISF is off" : "TDD-based ISF was switched on"
        debug(.loop, "Boost sensitivity settings: \(what) (\(why))")
        let content = Alert.Content(
            title: String(localized: "Boost sensitivity settings"),
            body: "Boost: \(what), because \(why).",
            acknowledgeActionButtonLabel: String(localized: "OK")
        )
        trioAlertManager.issueAlert(Alert(
            identifier: Alert.Identifier(
                managerIdentifier: "trio.boost",
                alertIdentifier: "boost.sensitivitySettings"
            ),
            foregroundContent: content,
            backgroundContent: content,
            trigger: .immediate,
            interruptionLevel: .active,
            sound: nil
        ))
    }

    private func maybeAutoConfigureBoostV5() async {
        guard settingsManager.preferences.boostMode == .active else { return }

        let stock = Preferences() // factory defaults, for the value-vs-default tuned test

        // Migration from the legacy global one-shot flag: mark resolved ONLY knobs the user (or
        // the old run) moved off their factory default — never rewritten; knobs still AT stock
        // become eligible again (rescues installs where a consumed/imported flag wrongly skipped
        // them). Clearing the flag makes the migration one-shot. (AAPS b2c0705e5e.)
        if settingsManager.preferences.boostV5AutoConfigDone {
            var prefs = settingsManager.preferences
            let migrated = BoostV5AutoConfigApply.migrateLegacyDoneFlag(
                knobs: BoostAutoConfigKnob.allCases,
                isUserTuned: { Self.boostKnobUserTuned($0, prefs, stock: stock) },
                markResolved: { knob in
                    if !prefs.boostV5AutoConfigResolved.contains(knob.rawValue) {
                        prefs.boostV5AutoConfigResolved.append(knob.rawValue)
                    }
                }
            )
            prefs.boostV5AutoConfigDone = false
            settingsManager.preferences = prefs
            debug(
                .loop,
                "BoostV5 auto-config: migrated legacy done-flag → per-knob; resolved=\(migrated.map(\.rawValue))"
            )
        }

        // Versioned re-migration of the persisted resolved marks (idempotent; stamps the schema
        // version; MUST run before the steady-state early-return — a stranded install has every
        // knob resolved). v2 re-opens knobs an era-blind isUserTuned could have mis-resolved at
        // OLD factory values. Mirrors AAPS 131923247e; on Trio no RELEASED build ever persisted
        // era-blind marks (per-knob resolution + historical awareness land together), so this is
        // a scaffold + source-builder rescue — see BoostV5AutoConfigApply.autoConfigSchemaVersion.
        if settingsManager.preferences.boostV5AutoConfigSchemaVersion < BoostV5AutoConfigApply.autoConfigSchemaVersion {
            var prefs = settingsManager.preferences
            let reopened = BoostV5AutoConfigApply.runSchemaMigrations(
                storedVersion: prefs.boostV5AutoConfigSchemaVersion,
                knobs: BoostAutoConfigKnob.doubleKnobs,
                isResolved: { prefs.boostV5AutoConfigResolved.contains($0.rawValue) },
                isUserTuned: { Self.boostKnobUserTuned($0, prefs, stock: stock) },
                clearResolved: { knob in prefs.boostV5AutoConfigResolved.removeAll { $0 == knob.rawValue } },
                setVersion: { prefs.boostV5AutoConfigSchemaVersion = $0 }
            )
            settingsManager.preferences = prefs
            for knob in reopened {
                debug(
                    .loop,
                    "BoostV5 auto-config re-migration v2: \(knob.rawValue) value " +
                        "\(Self.boostKnobValue(knob, prefs)) matches historical factory — re-opened for derivation"
                )
            }
        }

        // Steady state: everything resolved → nothing to do (cheap check, no data pulls).
        let resolvedNow = settingsManager.preferences.boostV5AutoConfigResolved
        guard !BoostAutoConfigKnob.allCases.allSatisfy({ resolvedNow.contains($0.rawValue) }) else { return }
        do {
            let since = Date().addingTimeInterval(-14 * 86400)

            // Glycaemia (last 14 days). dev's `fetchGlucose` is synchronous and context-bound, so
            // both the fetch and every read of the returned managed objects happen inside the
            // context's `perform` block; only plain values cross back out.
            let glucoseContext = CoreDataStack.shared.newTaskContext()
            glucoseContext.name = "boostAutoConfigGlucose"
            let summary: (values: [Int], firstDate: Date)? = try await glucoseContext.perform {
                let glucose = try self.fetchGlucose(
                    on: glucoseContext,
                    predicate: NSPredicate(format: "date >= %@", since as NSDate),
                    // No count limit: a one-minute CGM stores 1,440 readings a day, and a cap kept
                    // only the newest few days, so the history never reached the 7-day minimum.
                    batchSize: 1000
                )
                let values = glucose.compactMap { Int($0.glucose) }.filter { (20 ... 600).contains($0) }
                guard !values.isEmpty else { return nil }
                return (values, glucose.compactMap(\.date).min() ?? since)
            }
            guard let summary else { return }
            let values = summary.values
            let n = values.count
            let tbr70 = 100.0 * Double(values.filter { $0 < 70 }.count) / Double(n)
            let sev54 = 100.0 * Double(values.filter { $0 < 54 }.count) / Double(n)
            let meanBg = Double(values.reduce(0, +)) / Double(n)
            let daysWithData = max(1, Int(Date().timeIntervalSince(summary.firstDate) / 86400))

            // Boluses (last 14 days), split into SMB vs manual.
            let history = (try? await pumpHistoryStorage.getPumpHistory()) ?? []
            let recent = history.filter { ($0.timestamp) >= since && ($0.type == .bolus || $0.type == .smb) }
            func amt(_ e: PumpHistoryEvent) -> Double? { e.amount.map { Double(truncating: $0 as NSNumber) }
                .flatMap { $0 > 0 ? $0 : nil } }
            let smb = recent.filter { $0.isSMB == true || $0.type == .smb }.compactMap(amt)
            let manual = recent.filter { !($0.isSMB == true || $0.type == .smb) }.compactMap(amt)

            // True daily TDD (basal + bolus) via TDDStorage over the 14-day history, with a sanity
            // guard; falls back to the conservative bolus-only estimate if unavailable/implausible.
            var tddMedian = (smb + manual).reduce(0, +) / Double(daysWithData) // fallback: bolus-only
            if let pm = pumpManager {
                let history14d = history.filter { $0.timestamp >= since }
                let basalProfile = (try? await storage.retrieveAsync(
                    OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self
                )) ?? []
                if let tdd = try? await tddStorage.calculateTDD(
                    pumpManager: pm, pumpHistory: history14d, basalProfile: basalProfile
                ) {
                    let daily = Double(truncating: tdd.total as NSNumber) / Double(daysWithData)
                    if (5.0 ... 200.0).contains(daily) { tddMedian = daily }
                }
            }

            let maxBolus = Double(truncating: settingsManager.pumpSettings.maxBolus as NSNumber)

            guard let s = BoostV5AutoConfig.compute(BoostV5AutoConfig.PriorDosing(
                daysWithData: daysWithData, bgReadingCount: n, tddMedianU: tddMedian,
                manualBolusesU: manual, smbAmountsU: smb,
                tbrBelow70Pct: tbr70, timeBelow54Pct: sev54, meanGlucoseMgdl: meanBg,
                currentMaxBolusU: maxBolus
            )) else {
                // Nothing resolves here: every open knob stays eligible and genuinely retries next cycle.
                debug(.loop, "BoostV5 auto-config: insufficient history (days=\(daysWithData), bg=\(n)) — will retry")
                return
            }

            // Per-knob suggestion-only seeding (AAPS b2c0705e5e + fe9d8a1a13, via
            // BoostV5AutoConfigApply): each open knob is applied unless the user tuned it (caps:
            // explicit `…UserSet` flag OR value off EVERY-era factory; others: value off factory
            // default); dose-cap RAISES are held back (suggestion-only) when TBR<70 exceeds the
            // guard threshold; the cumulative cap is recomputed inside from the final operative
            // per-shot caps. Either way each knob resolves exactly once and is never revisited.
            // Tuning one knob never blocks the others.
            var prefs = settingsManager.preferences
            func resolved(_ k: BoostAutoConfigKnob) -> Bool { prefs.boostV5AutoConfigResolved.contains(k.rawValue) }
            func markResolved(_ k: BoostAutoConfigKnob) {
                if !resolved(k) { prefs.boostV5AutoConfigResolved.append(k.rawValue) }
            }
            let resolutions = BoostV5AutoConfigApply.applyAutoConfig(
                suggestion: s,
                tbrBelow70Pct: tbr70,
                timeBelow54Pct: sev54,
                isResolved: resolved,
                storedValue: { Self.boostKnobValue($0, prefs) },
                currentDefault: { Self.boostKnobValue($0, stock) },
                isUserTuned: { Self.boostKnobUserTuned($0, prefs, stock: stock) },
                put: { knob, value in
                    switch knob {
                    case .aggression: prefs.boostV5Aggression = Decimal(value)
                    case .hypoCaution: prefs.boostV5HypoCaution = Decimal(value)
                    case .confirmedCapU: prefs.boostV5ConfirmedCapU = Decimal(value)
                    case .committedCapU: prefs.boostV5CommittedCapU = Decimal(value)
                    case .cumulativeSmbCap60Min: prefs.boostCumulativeSmbCap60Min = Decimal(value)
                    case .boostBolus: prefs.boostBolus = Decimal(value)
                    case .primerCapU: prefs.boostV5PrimerCapU = Decimal(value)
                    case .aggressiveEarlyConfirm,
                         .fastCarbConfirm,
                         .primerTbrFallback,
                         .velocityBudgetFloor: break // boolean knobs handled below
                    }
                },
                markResolved: markResolved,
                recordWritten: { BoostRedriveStore.recordWritten($0, $1) }
            )
            // Boolean knob (mirrors the Kotlin plugin): apply only while still at the factory
            // default, then resolve either way.
            var fastCarbApplied: String?
            if !resolved(.fastCarbConfirm) {
                if prefs.boostV5FastCarbConfirm != stock.boostV5FastCarbConfirm {
                    // Off its default before onboarding: the user's, so re-derivation never changes it.
                    BoostRedriveStore.recordWritten(.fastCarbConfirm, BoostV5AutoConfigApply.switchUserSetMark)
                }
                if prefs.boostV5FastCarbConfirm == stock.boostV5FastCarbConfirm {
                    prefs.boostV5FastCarbConfirm = s.fastCarbConfirm
                    BoostRedriveStore.recordWrittenBool(.fastCarbConfirm, s.fastCarbConfirm)
                    if s.fastCarbConfirm != stock.boostV5FastCarbConfirm {
                        fastCarbApplied = "fastCarbConfirm=\(s.fastCarbConfirm)"
                    }
                }
                markResolved(.fastCarbConfirm)
            }
            // 2026-07-17 (AAPS 3ea7479572): the two insulin-adding switches follow the same
            // once-only boolean resolution, applied while the preference still sits at its factory
            // default and marked resolved either way. They derive from the strict well-controlled
            // cut rather than the hypo-prone one, so a user the data does not clear gets neither.
            var booleanApplied: [String] = fastCarbApplied.map { [$0] } ?? []
            if !resolved(.aggressiveEarlyConfirm) {
                if prefs.boostV5AggressiveEarlyConfirm != stock.boostV5AggressiveEarlyConfirm {
                    BoostRedriveStore.recordWritten(.aggressiveEarlyConfirm, BoostV5AutoConfigApply.switchUserSetMark)
                }
                if prefs.boostV5AggressiveEarlyConfirm == stock.boostV5AggressiveEarlyConfirm {
                    prefs.boostV5AggressiveEarlyConfirm = s.aggressiveEarlyConfirm
                    BoostRedriveStore.recordWrittenBool(.aggressiveEarlyConfirm, s.aggressiveEarlyConfirm)
                    if s.aggressiveEarlyConfirm != stock.boostV5AggressiveEarlyConfirm {
                        booleanApplied.append("aggressiveEarlyConfirm=\(s.aggressiveEarlyConfirm)")
                    }
                }
                markResolved(.aggressiveEarlyConfirm)
            }
            if !resolved(.velocityBudgetFloor) {
                if prefs.boostV5VelocityBudgetActive == stock.boostV5VelocityBudgetActive {
                    prefs.boostV5VelocityBudgetActive = s.velocityBudgetFloor
                    BoostRedriveStore.recordWrittenBool(.velocityBudgetFloor, s.velocityBudgetFloor)
                    if s.velocityBudgetFloor != stock.boostV5VelocityBudgetActive {
                        booleanApplied.append("velocityBudgetFloor=\(s.velocityBudgetFloor)")
                    }
                }
                markResolved(.velocityBudgetFloor)
            }
            if !resolved(.primerTbrFallback) {
                if prefs.boostV5PrimerTbrFallback == stock.boostV5PrimerTbrFallback {
                    prefs.boostV5PrimerTbrFallback = s.primerTbrFallback
                    BoostRedriveStore.recordWrittenBool(.primerTbrFallback, s.primerTbrFallback)
                    if s.primerTbrFallback != stock.boostV5PrimerTbrFallback {
                        booleanApplied.append("primerTbrFallback=\(s.primerTbrFallback)")
                    }
                }
                markResolved(.primerTbrFallback)
            }
            settingsManager.preferences = prefs // persists + notifies via SettingsManager.didSet

            // Log every classification verbatim so field diagnosis never needs inference
            // (AAPS fe9d8a1a13).
            for r in resolutions {
                debug(.loop, "BoostV5 auto-config: \(r.knob.rawValue) → \(r.reason)")
            }
            let applied = resolutions.filter { $0.outcome == .applied }
                .map { "\($0.knob.rawValue)=\($0.suggestedValue)" } + booleanApplied
            debug(.loop, "BoostV5 auto-config applied \(applied) from \(daysWithData)d history: \(s.rationale)")

            // Surface a user notification only when something actually changed or a cap raise was
            // held back as a suggestion (AAPS fe9d8a1a13 — TBR raise-guard; Trio idiom:
            // router.alertMessage). Announcing "configured" while changing nothing would be the
            // confusing behaviour the AAPS banner logic avoids.
            let heldSuggestions = resolutions.filter { $0.outcome == .suggestedNotAppliedTbr }
                .map { r -> String in
                    // Name whichever guard(s) actually tripped (<70 raise-guard and/or the
                    // 2026-07-07 <54 severe co-guard) so the user sees why the raise was held.
                    var why: [String] = []
                    if tbr70 > BoostV5AutoConfigApply.tbrRaiseGuardPct {
                        why.append("time-below-70 is \((tbr70 * 10).rounded() / 10)%")
                    }
                    if sev54 >= BoostV5AutoConfigApply.tbr54RaiseGuardPct {
                        why.append("time-below-54 is \((sev54 * 10).rounded() / 10)%")
                    }
                    return "\(r.knob.rawValue): suggested \(r.suggestedValue) U from your history — not auto-applied " +
                        "because \(why.joined(separator: " and ")); set manually if desired"
                }
            if !applied.isEmpty || !heldSuggestions.isEmpty {
                let pretty = (applied + heldSuggestions).map { "• \($0)" }.joined(separator: "\n")
                // dev removed the lightweight `router.alertMessage`/`MessageContent`
                // banner system; surface this the same way dev migrated those info
                // banners — a one-shot info Alert through TrioAlertManager.
                let content = Alert.Content(
                    title: String(localized: "Boost V6 auto-config"),
                    body: "Boost V6 set \(applied.count) setting(s) from your last 14 days " +
                        "(your other settings were kept):\n\(pretty)",
                    acknowledgeActionButtonLabel: String(localized: "OK")
                )
                let alert = Alert(
                    identifier: Alert.Identifier(
                        managerIdentifier: "trio.boost",
                        alertIdentifier: "boost.autoconfig"
                    ),
                    foregroundContent: content,
                    backgroundContent: content,
                    trigger: .immediate,
                    interruptionLevel: .active,
                    sound: nil
                )
                trioAlertManager.issueAlert(alert)
            }
        } catch {
            debug(.loop, "BoostV5 auto-config failed (non-fatal): \(error)")
        }
    }

    /// Synchronously fetches glucose on the given context. Must be called from within a `perform`/`performAndWait` block of that context
    private func fetchGlucose(
        on context: NSManagedObjectContext,
        predicate: NSPredicate,
        fetchLimit: Int? = nil,
        batchSize: Int? = nil
    ) throws -> [GlucoseStored] {
        let results = try CoreDataStack.shared.fetchEntities(
            ofType: GlucoseStored.self,
            onContext: context,
            predicate: predicate,
            key: "date",
            ascending: false,
            fetchLimit: fetchLimit,
            batchSize: batchSize
        )
        guard let glucoseResults = results as? [GlucoseStored] else {
            throw CoreDataError.fetchError(function: #function, file: #file)
        }
        return glucoseResults
    }

    private func loopStats(loopStatRecord: LoopStats) {
        let context = CoreDataStack.shared.newTaskContext()
        context.name = "loopStats.save"
        context.perform {
            let nLS = LoopStatRecord(context: context)
            nLS.start = loopStatRecord.start
            nLS.end = loopStatRecord.end ?? Date()
            nLS.loopStatus = loopStatRecord.loopStatus
            nLS.duration = loopStatRecord.duration ?? 0.0
            nLS.interval = loopStatRecord.interval ?? 0.0

            do {
                guard context.hasChanges else { return }
                try context.save()
            } catch {
                warning(.storage, "Saving loop statistics failed", error: error)
            }
        }
    }

    private var transientCategoryFirstSeen: [String: Date] = [:]
    private var transientCategoryCount: [String: Int] = [:]
    private static let transientDwellThreshold: TimeInterval = 60
    private static let transientCountThreshold = 2

    /// Set by `markNextLoopUserInitiated()` (e.g. force-loop button), consumed
    /// on the next entry into `loop()` so that errors during a user-initiated
    /// loop surface immediately instead of being suppressed by dwell logic.
    @SyncAccess private var nextLoopUserInitiated: Bool = false
    private var currentLoopUserInitiated: Bool = false

    func markNextLoopUserInitiated() {
        nextLoopUserInitiated = true
    }

    private func processError(_ error: Error) {
        lastError.send(error)
        surfaceErrorIfNeeded(error)
    }

    private func surfaceErrorIfNeeded(_ error: Error) {
        let category = TrioAlertClassifier.categorize(error: error)
        let key = String(describing: category)

        if category.shouldFireImmediately || currentLoopUserInitiated {
            transientCategoryFirstSeen.removeValue(forKey: key)
            transientCategoryCount.removeValue(forKey: key)
            issueAlertForError(error, category: category)
            return
        }

        let now = Date()
        let firstSeen = transientCategoryFirstSeen[key] ?? now
        let count = (transientCategoryCount[key] ?? 0) + 1
        let dwellElapsed = now.timeIntervalSince(firstSeen)
        let dwellMet = dwellElapsed >= Self.transientDwellThreshold
        let countMet = count >= Self.transientCountThreshold

        if dwellMet || countMet {
            transientCategoryFirstSeen.removeValue(forKey: key)
            transientCategoryCount.removeValue(forKey: key)
            issueAlertForError(error, category: category)
        } else {
            transientCategoryFirstSeen[key] = firstSeen
            transientCategoryCount[key] = count
            debug(
                .alerts,
                "Alert for transient \(category) held back: \(count) of \(Self.transientCountThreshold) occurrences, \(Int(dwellElapsed)) of \(Int(Self.transientDwellThreshold)) s"
            )
        }
    }

    private func issueAlertForCategory(_ category: TrioAlertCategory, title: String, body: String) {
        let content = Alert.Content(
            title: title,
            body: body,
            acknowledgeActionButtonLabel: String(localized: "OK")
        )
        let alert = Alert(
            identifier: Alert.Identifier(managerIdentifier: "trio.aps", alertIdentifier: category.alertIdentifier),
            foregroundContent: content,
            backgroundContent: content,
            trigger: .immediate,
            interruptionLevel: category.interruptionLevel
        )
        trioAlertManager?.issueAlert(alert)
    }

    private func issueAlertForError(_ error: Error, category: TrioAlertCategory) {
        let (title, body) = describeForAlert(error)
        let content = Alert.Content(
            title: title,
            body: body,
            acknowledgeActionButtonLabel: "OK"
        )
        let alert = Alert(
            identifier: Alert.Identifier(managerIdentifier: "trio.aps", alertIdentifier: category.alertIdentifier),
            foregroundContent: content,
            backgroundContent: content,
            trigger: .immediate,
            interruptionLevel: category.interruptionLevel
        )
        trioAlertManager?.issueAlert(alert)
    }

    private func describeForAlert(_ error: Error) -> (title: String, body: String) {
        if let apsError = error as? APSError {
            switch apsError {
            case let .pumpError(inner):
                return (
                    String(localized: "Pump Error"),
                    String(localized: "Trio could not communicate with the pump. Check the pump and try again.")
                        + "\n\n\(inner.localizedDescription)"
                )
            case let .invalidPumpState(message): return (String(localized: "Pump State Error"), message)
            case let .glucoseError(message): return (String(localized: "Glucose Error"), message)
            case let .apsError(message): return (String(localized: "Algorithm Error"), message)
            case let .manualBasalTemp(message): return (String(localized: "Manual Temp Basal Active"), message)
            }
        }
        return ("Trio", error.localizedDescription)
    }

    /// Called from the `bolusTrigger` Combine sink (already on
    /// `processQueue`) and from `doseProgressReporterDidUpdate` (the
    /// pump manager schedules the callback on `processQueue` too).
    /// Mutations are dispatched onto the queue regardless, so a future
    /// caller from another context (e.g. `cancelBolus`) stays safe.
    private func createBolusReporter() {
        if bolusReporter != nil {
            return
        }

        processQueue.async {
            self.bolusReporter = self.pumpManager?.createBolusProgressReporter(reportingOn: self.processQueue)
            self.bolusReporter?.addObserver(self)
        }
    }

    private func clearBolusReporter() {
        processQueue.async {
            self.bolusReporter?.removeObserver(self)
            self.bolusReporter = nil
            self.bolusProgress.send(nil)
        }
    }
}

private extension PumpManager {
    func enactTempBasal(doseId: UUID, unitsPerHour: Double, for duration: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.enactTempBasal(doseId: doseId, unitsPerHour: unitsPerHour, for: duration) { error in
                if let error = error {
                    debug(.pump, "Temp basal command failed: \(unitsPerHour) U/h for \(Int(duration / 60)) min")
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    func enactBolus(doseId: UUID, units: Double, automatic: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let automaticValue = automatic ? BolusActivationType.automatic : BolusActivationType.manualRecommendationAccepted

            self.enactBolus(doseId: doseId, units: units, activationType: automaticValue) { error in
                if let error = error {
                    debug(.pump, "Bolus command failed: \(units) U")
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    func cancelBolus() async throws -> DoseEntry? {
        try await withCheckedThrowingContinuation { continuation in
            self.cancelBolus { result in
                switch result {
                case let .success(dose):
                    continuation.resume(returning: dose)
                case let .failure(error):
                    continuation.resume(throwing: APSError.pumpError(error))
                }
            }
        }
    }
}

extension BaseAPSManager: SettingsObserver {
    func settingsDidChange(_ settings: TrioSettings) {
        let previous = lastDosingMode
        lastDosingMode = settings.dosingMode

        // Only basal testing clears a running temp. Elsewhere it may be protecting against a low,
        // and dropping back to scheduled basal would remove that protection.
        // If the watch owns the pump, its loop performs this cleanup on the watch instead.
        guard UntetheredGate.phoneMayDose else { return }
        guard settings.dosingMode == .basalTesting, previous != .basalTesting else { return }

        Task { await cancelAutomaticTempBasal() }
    }

    /// Clears a Trio-set temp so a basal test starts from the scheduled rate.
    private func cancelAutomaticTempBasal() async {
        guard let pump = pumpManager else { return }

        // A temp the user set on the pump is theirs to cancel.
        guard !isManualTempBasal else { return }
        guard case let .tempBasal(dose) = pump.status.basalDeliveryState, dose.automatic ?? true else { return }

        do {
            try await pump.enactTempBasal(doseId: UUID(), unitsPerHour: 0, for: 0)
            info(.pump, "Temp basal cancelled for basal testing")
        } catch {
            warning(.pump, "Cancelling temp basal for basal testing failed", error: error)
            processError(APSError.pumpError(error))
        }
    }
}

extension BaseAPSManager: DoseProgressObserver {
    func doseProgressReporterDidUpdate(_ doseProgressReporter: DoseProgressReporter) {
        bolusProgress.send(Decimal(doseProgressReporter.progress.percentComplete))
        if doseProgressReporter.progress.isComplete {
            clearBolusReporter()
        }
    }
}

extension PumpManagerStatus {
    var pumpStatus: PumpStatus {
        let bolusing = bolusState != .noBolus
        // A halted patch or faulted pod reports .pumpInoperable; never loop against it.
        let suspended = basalDeliveryState.map { $0.isSuspended || $0 == .pumpInoperable } ?? true
        let type = suspended ? StatusType.suspended : (bolusing ? .bolusing : .normal)
        return PumpStatus(status: type, bolusing: bolusing, suspended: suspended, timestamp: Date())
    }
}

/// When the pump last came back to the phone from the watch, or from a look of the watch's at the pod.
enum PhonePumpReturn {
    private static let key = "untethered.phonePumpReturnDate"
    private static let cleanLookKey = "untethered.phonePumpReturnCleanLookDate"

    static var date: Date? {
        UserDefaults.standard.object(forKey: key) as? Date
    }

    /// The last return that ended a look only: the watch answered "not holding" for the phone's own session, and the
    /// pod's delivered total matched the records. Only after such a return may a refused bolus be given by itself: after
    /// any other (the watch ran a session, released, or the audit booked insulin no record explains) the bolus was
    /// worked out without insulin the phone didn't know of (Claude Fable's review, 14 November).
    static var cleanLookDate: Date? {
        UserDefaults.standard.object(forKey: cleanLookKey) as? Date
    }

    static func note(_ date: Date = Date(), cleanLook: Bool) {
        UserDefaults.standard.set(date, forKey: key)
        if cleanLook { UserDefaults.standard.set(date, forKey: cleanLookKey) }
    }
}

/// When the phone last enacted a dose command on the pod: a temp basal or a bolus, automatic or by hand. Sent to the
/// watch with its state, where it counts as word from the phone besides its readings: a phone that doses is looping,
/// even when one of its readings didn't come (8 November, 17:21: the watch looked at the pod a minute after the phone's
/// bolus, its newest reading being 5.5 minutes old). Pod contact alone doesn't count: a phone without a sensor still
/// reaches the pod for status reads and heartbeats, and that would keep the watch from taking over from a phone that
/// can't loop (8 November, 11:48 to 14:06).
enum PhoneLastDose {
    private static let key = "untethered.phoneLastDoseDate"

    static var date: Date? {
        UserDefaults.standard.object(forKey: key) as? Date
    }

    static func note(_ date: Date = Date()) {
        UserDefaults.standard.set(date, forKey: key)
    }
}

// MARK: - Split bolus (kk-boost)

/// kk-boost: what `APSManager` checks of a split bolus, from any queue.
enum SplitBolusGate {
    static let busyMessage = String(localized: "A split bolus is under way. Wait for its last part, or stop it.")
    static let stoppedMessage = String(localized: "The split bolus was stopped.")

    /// One part's pass through `APSManager.enactBolus`, as a task local: only the plan's own task carries it, so a
    /// remote bolus at the same moment can't pass as a part.
    struct Part: Sendable {
        let plan: UUID
        let index: Int
        let isLast: Bool
    }

    @TaskLocal static var currentPart: Part?

    private static let lock = NSLock()
    nonisolated(unsafe) private static var activePlan: UUID?
    nonisolated(unsafe) private static var stoppedPlans: Set<UUID> = []

    static var isRunning: Bool { lock.withLock { activePlan != nil } }

    static func isStopped(_ part: Part) -> Bool {
        lock.withLock { stoppedPlans.contains(part.plan) || activePlan != part.plan }
    }

    /// The pump took this part; after the last one the loop may dose again.
    static func partStarted(_ part: Part) {
        guard part.isLast else { return }
        lock.withLock { if activePlan == part.plan { activePlan = nil } }
    }

    static func begin(_ plan: UUID) -> Bool {
        lock.withLock {
            guard activePlan == nil else { return false }
            activePlan = plan
            return true
        }
    }

    static func isActive(_ plan: UUID) -> Bool { lock.withLock { activePlan == plan } }

    /// Ends `plan`, or the running one; true when it was running.
    @discardableResult static func end(_ plan: UUID? = nil, stopped: Bool) -> Bool {
        lock.withLock {
            guard let active = activePlan, plan == nil || plan == active else { return false }
            if stopped { stoppedPlans.insert(active) }
            activePlan = nil
            return true
        }
    }
}


/// A manual bolus given in up to three parts, each 30 s after the one before has finished (kk-boost, 23 December: asked
/// for by Kristin's T1D). While it runs the loop gives no SMB and no temp above zero, so it doesn't add insulin for the
/// parts still to come, and no other bolus goes out. Stop on the home screen, or cancelling a part, stops the rest. A
/// part that can't start within 3 minutes of its time (Trio held back in the background) isn't given late, and a notice
/// booked ahead says so even when Trio was closed.
@MainActor @Observable final class SplitBolus {
    static let shared = SplitBolus()

    nonisolated static let pause: TimeInterval = 30
    nonisolated static let maxParts = 3
    /// A part this late isn't given any more.
    nonisolated static let lateLimit: TimeInterval = 3 * 60
    /// The pod's delivery rate (Omnipod 40 s per unit) and the most a part is waited for, per unit.
    nonisolated static let secondsPerUnit: TimeInterval = 40
    nonisolated static let secondsPerUnitLimit: TimeInterval = 60

    nonisolated private static let unconfirmedNoticeID = "splitBolus.unconfirmed"

    typealias Part = SplitBolusGate.Part

    /// For the home screen: what is under way.
    struct Status: Equatable {
        let nextPart: Int
        let parts: Int
        let units: [Double]
    }

    private(set) var status: Status?
    @ObservationIgnored private var runTask: Task<Void, Never>?

    /// `total` in `count` parts of whole pump increments; the last takes what is left. Fewer parts when a part
    /// would be below one increment.
    nonisolated static func parts(total: Double, count: Int, increment: Double) -> [Double] {
        guard total > 0, increment > 0 else { return [] }
        let steps = Int((total / increment).rounded())
        let n = max(1, min(count, maxParts, steps))
        let base = steps / n
        var result = [Double](repeating: Double(base) * increment, count: n)
        result[n - 1] = Double(steps - base * (n - 1)) * increment
        return result.map { ($0 / increment).rounded() * increment }
    }

    /// Gives the first part now and starts the plan for the rest. True when the first part went out, or may have.
    func start(total: Double, count: Int, aps: APSManager) async -> Bool {
        guard let pump = aps.pumpManager else { return false }
        guard !SplitBolusGate.isRunning else {
            notify(title: String(localized: "Split Bolus Not Started"), body: SplitBolusGate.busyMessage, id: "splitBolus.busy")
            return false
        }
        let increment = pump.supportedBolusVolumes.first ?? 0.05
        let parts = Self.parts(total: total, count: count, increment: increment)
        guard let first = parts.first else { return false }
        guard parts.count > 1 else {
            var result: BolusEnactmentResult?
            await aps.enactBolus(amount: first, isSMB: false) { result = $0 }
            switch result {
            case .enacted,
                 .uncertainDelivery: return true
            case .failed,
                 .none: return false
            }
        }
        let plan = UUID()
        guard SplitBolusGate.begin(plan) else { return false }
        info(.bolus, "Split bolus: \(total) U in \(parts.count) parts \(parts.map { "\($0)" }.joined(separator: " + ")) U, 30 s apart")
        status = Status(nextPart: 1, parts: parts.count, units: parts)
        // booked ahead: comes also if Trio is closed before the last part
        let expectedEnd = parts.reduce(0) { $0 + $1 * Self.secondsPerUnit } + Double(parts.count - 1) * Self.pause
        bookUnconfirmedNotice(after: expectedEnd + Self.lateLimit + 60, total: total)

        let result = await enact(parts[0], part: Part(plan: plan, index: 0, isLast: false), aps: aps)
        switch result {
        case .enacted:
            runTask = Task { @MainActor [weak self] in
                await self?.deliverRest(parts, plan: plan, aps: aps)
            }
            return true
        case .uncertainDelivery:
            finish(plan, given: 0, total: total, uncertain: parts[0], why: result?.message ?? "")
            return true
        case .failed,
             .none:
            finish(plan, given: 0, total: total, uncertain: nil, why: nil)
            return false
        }
    }

    /// Stops the parts still to come. True when a plan was running.
    @discardableResult func stop(reason: String) async -> Bool {
        guard SplitBolusGate.end(stopped: true) else { return false }
        runTask?.cancel()
        status = nil
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.unconfirmedNoticeID])
        info(.bolus, "Split bolus stopped: \(reason)")
        return true
    }

    private func enact(_ units: Double, part: Part, aps: APSManager) async -> BolusEnactmentResult? {
        var result: BolusEnactmentResult?
        await SplitBolusGate.$currentPart.withValue(part) {
            await aps.enactBolus(amount: units, isSMB: false) { result = $0 }
        }
        return result
    }

    private func deliverRest(_ parts: [Double], plan: UUID, aps: APSManager) async {
        var given = parts[0]
        let total = parts.reduce(0, +)
        var partStarted = Date()
        for index in 1 ..< parts.count {
            func stopped() -> Bool { !SplitBolusGate.isActive(plan) }
            // when this part is due: the one before delivered at the pod's rate, then the pause
            let due = partStarted.addingTimeInterval(parts[index - 1] * Self.secondsPerUnit + Self.pause)
            let limit = Date().addingTimeInterval(parts[index - 1] * Self.secondsPerUnitLimit + 60)
            while !stopped(), Date() < limit, aps.pumpManager?.status.bolusState != .noBolus {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            if stopped() { return }
            guard aps.pumpManager?.status.bolusState == .noBolus else {
                return finish(plan, given: given, total: total, uncertain: nil,
                              why: String(localized: "The pump still reports the part before as running."))
            }
            status = Status(nextPart: index, parts: parts.count, units: parts)
            try? await Task.sleep(nanoseconds: UInt64(Self.pause * 1_000_000_000))
            if stopped() { return }
            guard Date().timeIntervalSince(due) < Self.lateLimit else {
                return finish(plan, given: given, total: total, uncertain: nil,
                              why: String(localized: "Trio was held back in the background, and a late part isn't given."))
            }
            guard UntetheredGate.phoneMayDose else {
                return finish(plan, given: given, total: total, uncertain: nil, why: String(localized: "The iPhone may not dose now."))
            }
            let result = await enact(parts[index], part: Part(plan: plan, index: index, isLast: index == parts.count - 1), aps: aps)
            switch result {
            case .enacted:
                given += parts[index]
                partStarted = Date()
                // the notice moves on with the plan: what is still to come, and its margin
                let rest = parts[(index + 1)...].reduce(0) { $0 + $1 * Self.secondsPerUnit + Self.pause }
                bookUnconfirmedNotice(after: parts[index] * Self.secondsPerUnit + rest + Self.lateLimit + 60, total: total)
                info(.bolus, "Split bolus: part \(index + 1) of \(parts.count), \(parts[index]) U, started")
            case .uncertainDelivery:
                return finish(plan, given: given, total: total, uncertain: parts[index], why: result?.message ?? "")
            case .failed,
                 .none:
                if stopped() { return }
                return finish(plan, given: given, total: total, uncertain: nil, why: result?.message ?? "")
            }
        }
        finish(plan, given: given, total: total, uncertain: nil, why: nil)
    }

    /// Ends the plan; `why` set: stopped early, said in a notice.
    private func finish(_ plan: UUID, given: Double, total: Double, uncertain: Double?, why: String?) {
        SplitBolusGate.end(plan, stopped: false)
        status = nil
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.unconfirmedNoticeID])
        guard let why else { return }
        let left = max(0, total - given - (uncertain ?? 0))
        warning(.bolus, "Split bolus stopped after \(given) of \(total) U\(uncertain.map { ", \($0) U unconfirmed" } ?? ""): \(why)")
        var body = String(localized: "\(given.formatted()) U of \(total.formatted()) U given.")
        if let uncertain {
            body += " " + String(localized: "\(uncertain.formatted()) U may have been given: the pump's answer was lost. Don't repeat it.")
        }
        if left > 0 { body += " " + String(localized: "\(left.formatted()) U not given.") }
        body += " " + why
        notify(title: String(localized: "Split Bolus Stopped"), body: body, id: "splitBolus.stopped")
    }

    private func bookUnconfirmedNotice(after seconds: TimeInterval, total: Double) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Split Bolus Not Confirmed")
        content.body = String(
            localized: "Trio couldn't confirm all parts of the \(total.formatted()) U split bolus. Check the pump's history before giving more."
        )
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: Self.unconfirmedNoticeID,
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
        ))
    }

    private func notify(title: String, body: String, id: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: id, content: content, trigger: nil),
            withCompletionHandler: nil
        )
    }
}

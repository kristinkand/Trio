import Combine
import CoreData
import Foundation
import LoopKit
import LoopKitUI
import SwiftDate
import Swinject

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
    var iobFileDidUpdate: PassthroughSubject<Void, Never> { get }
    /// Returns once no loop is running, no bolus is under way and the pump's events are stored.
    func awaitPumpIdle() async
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
actor LoopGuard {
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
    @Injected() private var watchLoanGate: WatchLoanGate!
    @Persisted(key: "lastLoopStartDate") private var lastLoopStartDate: Date = .distantPast
    private var lastDosingMode: DosingMode?
    @Persisted(key: "lastLoopDate") var lastLoopDate: Date = .distantPast {
        didSet {
            lastLoopDateSubject.send(lastLoopDate)
        }
    }

    private var openAPS: OpenAPS!

    private var lifetime = Lifetime()

    // internal for tests
    let loopGuard = LoopGuard()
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

            guard watchLoanGate.permits("Loop") else { return }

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
        if let refusal = watchLoanGate.refusal("Bolus", userInitiated: true) {
            return APSError.invalidPumpState(message: refusal)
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
        guard OrefRun.isAutosensFresh(await storage.retrieveAsync(OpenAPS.Settings.autosense, as: Autosens.self), now: Date())
        else {
            let result = try await openAPS.autosense(
                shouldSmoothGlucose: settingsManager.settings.smoothGlucose
            )
            return result != nil
        }

        return false
    }

    /// Calculates and stores the Total Daily Dose (TDD)
    private func calculateAndStoreTDD() async throws {
        guard let pumpManager, watchLoanGate.permits("Total daily dose") else { return }

        let basalProfile = storage.retrieve(OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self) ?? []

        // Calculate TDD; uncovered gaps are inferred from the basal profile in memory
        let tddResult = try await tddStorage.calculateTDD(
            pumpManager: pumpManager,
            pumpHistory: pumpHistoryStorage.getPumpHistory(),
            basalProfile: basalProfile
        )

        // Store TDD in Core Data
        await tddStorage.storeTDD(tddResult)
    }

    @discardableResult func determineBasal() async throws -> Determination? {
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

            switch LoopGlucoseGuard.check(lastHour: glucose.map(\.date), now: Date()) {
            case let .notEnoughReadings(count):
                debug(.loop, "Glucose check failed: \(count) readings in the last hour, need 3")
                invalidGlucoseError =
                    String(
                        localized: "Not enough glucose data. You need at least three glucose readings in the last six hours to run the algorithm."
                    )
                return false
            case .stale:
                debug(.loop, "Glucose check failed: latest reading older than 12 min")
                invalidGlucoseError =
                    String(localized: "Glucose data is stale. The most recent glucose reading is from more than 12 minutes ago.")
                return false
            case nil:
                break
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

            let smbHoldEnd = watchLoanGate.smbHoldEnd(at: now)
            if let smbHoldEnd {
                info(.loop, "SMBs wait for the last doses from Apple Watch, until \(smbHoldEnd) at the latest")
            }
            let determination = try await openAPS.determineBasal(
                for: settingsManager.settings.dosingMode,
                currentTemp: currentTemp,
                supportedBasalRates: supportedBasalRates,
                shouldSmoothGlucose: settingsManager.settings.smoothGlucose,
                clock: now,
                microBolusAllowed: smbHoldEnd == nil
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

    func awaitPumpIdle() async {
        await loopGuard.waitForLoop()
        while !Task.isCancelled, pumpManager?.status.bolusState ?? .noBolus != .noBolus {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        await deviceDataManager.awaitPumpEventStorage()
    }

    func determineBasalSync() async throws {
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
            try await pump.enactBolus(doseId: UUID(), units: roundedAmount, automatic: isSMB)
            // kk-boost: the last part of a split bolus is with the pump: the loop that follows counts all of it
            if let splitPart { SplitBolusGate.partStarted(splitPart) }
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
            issueAlertForCategory(
                .bolusFailed,
                title: String(localized: "Bolus failed"),
                body: String(localized: "Check pump history before repeating.")
                    + "\n\n\(bolusError.localizedDescription)"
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
                message: String(localized: "Error! Bolus failed with error: \(bolusError.localizedDescription)"),
                error: bolusError
            ))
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
        if let refusal = watchLoanGate.refusal("Bolus cancel", userInitiated: true) {
            callback?(false, refusal)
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
    func enactDetermination(id: UUID?) async throws -> Bool {
        if let refusal = watchLoanGate.refusal("Determination") {
            throw APSError.invalidPumpState(message: refusal)
        }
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

        let (rateDecimal, durationInSeconds, smbToDeliver, tempBasalDoseId, smbDoseId) = values

        // kk-boost: while a split bolus runs, the loop sees only its parts given so far and would add insulin for the
        // rest: no SMB and no temp basal above zero until its last part is with the pump. A zero temp still goes.
        if SplitBolusGate.isRunning {
            if let rate = rateDecimal, let duration = durationInSeconds, rate.decimalValue == 0 {
                try await performBasal(pump: pump, doseId: tempBasalDoseId, rate: rate, duration: duration)
                info(.loop, "Zero temp enacted during a split bolus; no SMB")
                return true
            }
            info(.loop, "Determination not enacted: a split bolus is under way")
            return false
        }

        if let rate = rateDecimal, let duration = durationInSeconds {
            try await performBasal(pump: pump, doseId: tempBasalDoseId, rate: rate, duration: duration)
            info(.loop, "Temp basal enacted: \(rate) U/h for \(Int(duration / 60)) min")
        }

        // only perform a bolus if smbToDeliver is > 0
        if let smb = smbToDeliver, smb.compare(NSDecimalNumber(value: 0)) == .orderedDescending {
            try await performBolus(pump: pump, doseId: smbDoseId, smbToDeliver: smb)
            info(.loop, "SMB enacted: \(smb) U")
        }
        return true
    }

    /// Temp basal and SMB of the determination with this id; nil if it wasn't saved or was already enacted.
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
        try await pump.enactBolus(doseId: doseId, units: smbToDeliver.decimalValue.nearestDouble, automatic: true)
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
        guard settings.dosingMode == .basalTesting, previous != .basalTesting else { return }

        Task { await cancelAutomaticTempBasal() }
    }

    /// Clears a Trio-set temp so a basal test starts from the scheduled rate.
    func cancelAutomaticTempBasal() async {
        guard let pump = pumpManager, watchLoanGate.permits("Temp basal cancel") else { return }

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
            // Trio on Watch running: the watch has the pump
            guard TrioApp.resolver.resolve(WatchLoanGate.self)?.phoneMayCommandPump ?? true else {
                return finish(plan, given: given, total: total, uncertain: nil, why: String(localized: "Trio on Watch is running."))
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

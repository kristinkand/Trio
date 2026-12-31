import Foundation

/// The bolus calculator's arithmetic, shared by the phone and the untethered watch so both
/// recommend the same bolus from the same inputs.
enum BolusCalculator {
    /// Calculates the recommended insulin dose based on various parameters
    static func calculate(_ input: CalculationInput, roundBolus: (Decimal) -> Decimal) -> CalculationResult {
        // insulin needed for the current blood glucose
        let targetDifference = input.currentBG - input.target

        let targetDifferenceInsulin = targetDifference / input.isf

        // more or less insulin because of bg trend in the last 15 minutes
        let fifteenMinutesInsulin = input.deltaBG / input.isf

        // determine whole COB for which we want to dose insulin for and then determine insulin for wholeCOB
        // we need to take backdated carbs into account - so we are using a freshly created (simulated) COB if carbs are backdated, otherwise it will default to the mostRecentDeterminations' COB value (as before)
        let wholeCob = min(Decimal(input.cob) + input.carbs, input.maxCOB)
        let wholeCobInsulin = wholeCob / input.carbRatio

        // determine how much the calculator reduces/ increases the bolus because of IOB
        let iobInsulinReduction = (-1) * input.iob

        // adding everything together
        // add a calc for the case that no fifteenMinInsulin is available
        let wholeCalc: Decimal
        if input.deltaBG != 0 {
            wholeCalc = (targetDifferenceInsulin + iobInsulinReduction + wholeCobInsulin + fifteenMinutesInsulin)
        } else {
            // add (rare) case that no glucose value is available -> maybe display warning?
            // if no bg is available, ?? sets its value to 0
            if input.currentBG == 0 {
                wholeCalc = (iobInsulinReduction + wholeCobInsulin)
            } else {
                wholeCalc = (targetDifferenceInsulin + iobInsulinReduction + wholeCobInsulin)
            }
        }

        // c330: the same full bolus from oref's prediction. Its eventual BG already holds the current BG, the trend,
        // the IOB and the COB, each once; the calculator above counts a meal still absorbing twice on a second
        // helping (the rise in BG and the COB still booked, against one IOB). Only the carbs oref doesn't know yet
        // come on top: the new entry, or a backdated entry's COB beyond what oref holds.
        var orefWhole: Decimal?
        var orefCorrection: Decimal = 0
        var orefNewCarbsInsulin: Decimal = 0
        if input.eventualBG > 0, input.isf > 0, input.carbRatio > 0 {
            let held = input.orefCob ?? Decimal(input.cob)
            let newCarbs = min(input.carbs + max(0, Decimal(input.cob) - held), max(0, input.maxCOB - held))
            orefCorrection = (input.eventualBG - input.target) / input.isf
            orefNewCarbsInsulin = newCarbs / input.carbRatio
            orefWhole = orefCorrection + orefNewCarbsInsulin
        }
        let usesOref = input.useOrefPrediction && orefWhole != nil
        let classicWhole = wholeCalc

        let isLoopStale = Date().timeIntervalSince(input.lastLoopDate) > 15 * 60
        // the factors, the super bolus and the limits, the same for either full bolus
        func finish(_ whole: Decimal) -> (factored: Decimal, superBolus: Decimal, insulin: Decimal) {
            // apply custom factor at the end of the calculations
            // Apply Recommended Bolus Percentage (input.fraction) and if selected apply Reduced Bolus Percentage
            // (input.fattyMealFactor). If the full bolus is negative, though, don't apply either
            var factored = whole
            if factored > 0 {
                factored *= input.fraction
                if input.useFattyMealCorrectionFactor {
                    factored *= input.fattyMealFactor
                }
            }
            // Calculate and add super bolus insulin if enabled
            var superBolus: Decimal = 0
            if input.useSuperBolus {
                superBolus = input.sweetMealFactor * input.basal
                factored += superBolus
            }
            // don't recommend insulin when current glucose or minPredBG is < 54 or last sucessful loop was over 15
            // minutes ago
            // dev #1951: smoothing lags a fast drop, so the raw reading also counts
            guard min(input.currentBG, input.rawBG ?? input.currentBG) >= 54, input.minPredBG >= 54, !isLoopStale
            else { return (factored, superBolus, 0) }
            // no negative insulin, not above maxBolus or what maxIOB leaves, rounded to the bolus increment
            var insulin = max(factored, 0)
            insulin = min(insulin, input.maxBolus)
            insulin = min(insulin, input.maxIOB - input.iob)
            return (factored, superBolus, roundBolus(insulin))
        }
        let classic = finish(classicWhole)
        let oref = orefWhole.map { finish($0) }
        let chosen = usesOref ? oref! : classic
        let factoredInsulin = chosen.factored
        let superBolusInsulin = chosen.superBolus
        let insulinCalculated = chosen.insulin

        // one line per calculation: each step had its own, 19 lines for every calculation and about 2,500 a night
        // (27 October, second tester's log)
        func r(_ value: Decimal) -> String { String(format: "%.2f", NSDecimalNumber(decimal: value).doubleValue) }
        let orefPart = orefWhole.map { whole in
            " | oref: eventual \(input.eventualBG) (correction \(r(orefCorrection)) U, new carbs \(r(orefNewCarbsInsulin)) U), whole \(r(whole)) U → \(oref?.insulin ?? 0) U"
        } ?? " | oref: no eventual BG"
        debug(
            .bolus,
            "Calculator: BG \(input.currentBG) (target diff \(targetDifference) → \(r(targetDifferenceInsulin)) U, 15 min \(r(fifteenMinutesInsulin)) U), COB \(wholeCob) g → \(r(wholeCobInsulin)) U, IOB \(r(iobInsulinReduction)) U, whole \(r(classicWhole)) U → \(classic.insulin) U\(orefPart); minPredBG \(input.minPredBG), loop stale \(isLoopStale), super \(r(superBolusInsulin)) U, used: \(usesOref ? "oref" : "calculator") → \(insulinCalculated) U"
        )
        return CalculationResult(
            insulinCalculated: insulinCalculated,
            factoredInsulin: factoredInsulin,
            wholeCalc: usesOref ? orefWhole! : classicWhole,
            iobInsulinReduction: iobInsulinReduction,
            superBolusInsulin: superBolusInsulin,
            targetDifference: targetDifference,
            targetDifferenceInsulin: targetDifferenceInsulin,
            fifteenMinutesInsulin: fifteenMinutesInsulin,
            wholeCob: wholeCob,
            wholeCobInsulin: wholeCobInsulin,
            classicWholeCalc: classicWhole,
            classicInsulinCalculated: classic.insulin,
            orefWholeCalc: orefWhole,
            orefEventualBG: orefWhole == nil ? nil : input.eventualBG,
            orefCorrectionInsulin: orefWhole == nil ? nil : orefCorrection,
            orefNewCarbsInsulin: orefWhole == nil ? nil : orefNewCarbsInsulin,
            orefInsulinCalculated: oref?.insulin,
            usedOrefPrediction: usesOref
        )
    }

    /// The value of a daily schedule (basal, carb ratio, target, ISF) at `now`.
    static func scheduleValue(
        _ entries: [(start: String, value: Decimal)],
        at now: Date,
        calendar: Calendar = .current
    ) -> Decimal {
        for (index, entry) in entries.enumerated() {
            guard let entryTime = TherapySettingsUtil.parseTime(entry.start) else {
                debug(.bolus, "Invalid entry start time: \(entry.start)")
                continue
            }

            let entryComponents = calendar.dateComponents([.hour, .minute, .second], from: entryTime)
            let entryStartTime = calendar.date(
                bySettingHour: entryComponents.hour!,
                minute: entryComponents.minute!,
                second: entryComponents.second ?? 0, // Set seconds to 0 if not provided
                of: now
            )!

            let entryEndTime: Date
            if index < entries.count - 1 {
                if let nextEntryTime = TherapySettingsUtil.parseTime(entries[index + 1].start) {
                    let nextEntryComponents = calendar.dateComponents([.hour, .minute, .second], from: nextEntryTime)
                    entryEndTime = calendar.date(
                        bySettingHour: nextEntryComponents.hour!,
                        minute: nextEntryComponents.minute!,
                        second: nextEntryComponents.second ?? 0,
                        of: now
                    )!
                } else {
                    entryEndTime = calendar.date(byAdding: .day, value: 1, to: entryStartTime)!
                }
            } else {
                entryEndTime = calendar.date(byAdding: .day, value: 1, to: entryStartTime)!
            }

            if now >= entryStartTime, now < entryEndTime {
                return entry.value
            }
        }
        return 0
    }

    /// Current glucose is the newest reading regardless of age; the delta spans the readings of the
    /// last 20 minutes. `newestFirst` as stored, newest first.
    static func glucoseVariables(
        newestFirst: [(date: Date?, glucose: Decimal)],
        now: Date
    ) -> (currentBG: Decimal, deltaBG: Decimal) {
        let lastGlucose = newestFirst.first?.glucose ?? 0
        let twentyMinutesAgo = now.addingTimeInterval(-20 * 60)
        let recent = newestFirst.filter { ($0.date ?? .distantPast) > twentyMinutesAgo }
        let delta = recent.count >= 2 ? (recent.first?.glucose ?? 0) - (recent.last?.glucose ?? 0) : 0
        return (lastGlucose, delta)
    }
}

/// Input parameters required for bolus calculation
struct CalculationInput: Sendable {
    let carbs: Decimal // Carbohydrates to be consumed (in grams)
    let currentBG: Decimal // Current blood glucose level
    let deltaBG: Decimal // Blood glucose change in last 15 minutes
    let target: Decimal // Target blood glucose level
    let isf: Decimal // Insulin Sensitivity Factor
    let carbRatio: Decimal // Carb to insulin ratio
    let iob: Decimal // Insulin on Board
    let cob: Int16 // Carbs on Board
    let useFattyMealCorrectionFactor: Bool // Whether to apply reduced bolus correction
    let fattyMealFactor: Decimal // Factor for reduced bolus adjustment
    let useSuperBolus: Bool // Whether to use super bolus calculation
    let sweetMealFactor: Decimal // Factor for sweet meal adjustment
    let basal: Decimal // Current basal rate
    let fraction: Decimal // General correction factor
    let maxBolus: Decimal // Maximum allowed bolus
    let maxIOB: Decimal // Maximum allowed IOB to be used for rec. bolus calculation
    let maxCOB: Decimal // Maximum allowed COB to be used for rec. bolus calculation
    let minPredBG: Decimal // Minimum Predicted Glucose determined by Oref
    var rawBG: Decimal? = nil // Unsmoothed current glucose; currentBG is smoothed when smoothing is on
    let lastLoopDate: Date // Date at which loop last completed successfully
    /// c330: oref's eventual BG from the last loop (0 = none: the calculator's own way only)
    var eventualBG: Decimal = 0
    /// c330: the COB oref held at the last loop, when `cob` is a backdated entry's simulation
    var orefCob: Decimal? = nil
    /// c330: recommend from oref's prediction instead of the current BG and trend
    var useOrefPrediction: Bool = false
}

/// Results of the bolus calculation
struct CalculationResult: Sendable {
    let insulinCalculated: Decimal // Final calculated insulin amount which respects limits
    let factoredInsulin: Decimal // Total calculation after adjustments
    let wholeCalc: Decimal // Total calculation before adjustments
    let iobInsulinReduction: Decimal // IOB reduction amount
    let superBolusInsulin: Decimal // Additional insulin for super bolus
    let targetDifference: Decimal // Difference from target BG
    let targetDifferenceInsulin: Decimal // Insulin needed for target difference
    let fifteenMinutesInsulin: Decimal // Trend-based insulin adjustment
    let wholeCob: Decimal // Total carbs (COB + new carbs)
    let wholeCobInsulin: Decimal // Insulin needed for total carbs
    /// c330: the calculator's own full bolus and recommendation, and the same from oref's prediction, to compare
    var classicWholeCalc: Decimal? = nil
    var classicInsulinCalculated: Decimal? = nil
    var orefWholeCalc: Decimal? = nil
    var orefEventualBG: Decimal? = nil
    var orefCorrectionInsulin: Decimal? = nil
    var orefNewCarbsInsulin: Decimal? = nil
    var orefInsulinCalculated: Decimal? = nil
    var usedOrefPrediction: Bool = false
}

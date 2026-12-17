import Foundation

/// Explicit provenance for synthetic UI fixtures authored as Gregorian civil days.
/// Never used by readers/migrations or ambiguity tests; malformed labels stay unresolved.
func syntheticDayLedger(_ raw: ActivityLedger) -> ActivityLedger {
    guard raw.dayBuckets.isEmpty else { return raw }
    var result = raw
    let context = ActivityDayContext.current
    for (label, models) in raw.days {
        guard let date = hourDate(label + "T12", calendar: context.calendar),
              dayKey(date, calendar: context.calendar) == label,
              let interval = context.calendar.dateInterval(of: .day, for: date) else { continue }
        let bucket = ActivityDayBucket(context: context, label: label, start: interval.start, end: interval.end,
                                       models: models, projects: raw.projects[label] ?? [:])
        result.dayBuckets[bucket.id] = bucket
    }
    return result
}
func syntheticDayLedgers(_ raw: [Provider: ActivityLedger]) -> [Provider: ActivityLedger] { raw.mapValues(syntheticDayLedger) }

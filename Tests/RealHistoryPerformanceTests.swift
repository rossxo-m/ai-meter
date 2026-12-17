/// Explicit local benchmark. Reads metadata-only caches; no credentials, transcripts or provider requests.
import AppKit
import SwiftUI
@main struct RealHistoryPerformance {
 @MainActor static func main() async throws {
  let now = Date(), root = LocalLogScanner.defaultCacheURL!
  func timing<T>(_ label:String, _ body:() throws -> T) rethrows -> T {
   let start = DispatchTime.now().uptimeNanoseconds
   let result = try body()
   print("\(label): \(Double(DispatchTime.now().uptimeNanoseconds-start)/1e6) ms")
   return result
  }
  // Copy metadata-only history before constructing BurnHistory, whose recovery may persist.
  let scratch = URL(fileURLWithPath:"/private/tmp/ai-meter-real-burn-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at:scratch,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
  defer { try? FileManager.default.removeItem(at:scratch) }
  for name in ["burn-history.plist","burn-cadence.plist"] { try FileManager.default.copyItem(at:root.appendingPathComponent(name),to:scratch.appendingPathComponent(name)) }
  // Separate private copies preserve the same baseline and never point either loader at canonical files.
  let hydrationScratch = scratch.appendingPathComponent("background-hydration")
  try FileManager.default.createDirectory(at:hydrationScratch,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
  for name in ["burn-history.plist","burn-cadence.plist"] { try FileManager.default.copyItem(at:root.appendingPathComponent(name),to:hydrationScratch.appendingPathComponent(name)) }
  let hydrationStart = DispatchTime.now().uptimeNanoseconds
  let hydrating = timing("real burn background init enqueue") { BurnHistory(hydrating:hydrationScratch.appendingPathComponent("burn-history.plist"),now:now) }
  let turnStart = DispatchTime.now().uptimeNanoseconds
  await withCheckedContinuation { (continuation:CheckedContinuation<Void,Never>) in DispatchQueue.main.async { continuation.resume() } }
  print("real burn hydration main-actor next turn: \(Double(DispatchTime.now().uptimeNanoseconds-turnStart)/1e6) ms")
  await hydrating.waitForHydrationForTests()
  print("real burn background load-to-publication: \(Double(DispatchTime.now().uptimeNanoseconds-hydrationStart)/1e6) ms; state \(hydrating.hydrationState.status)")
  hydrating.flush()
  let burn = timing("real burn init decode and cadence recovery") { BurnHistory(url:scratch.appendingPathComponent("burn-history.plist"),now:now) }
  precondition(hydrating.samples == burn.samples && hydrating.cadence == burn.cadence,"Background private-copy hydration matches explicit synchronous recovery")
  burn.flush()
  let sample = UsageEntry(id:"main/session",bucketId:"main",bucketName:"Main",window:RateLimitWindow(usedPercent:10,windowDurationMins:300,resetsAt:now.addingTimeInterval(7200).timeIntervalSince1970))
  timing("real burn record and enqueue") { burn.record(.codex,report:UsageReport(entries:[sample]),at:now) }
  burn.flush()
  timing("real burn serialize samples") { _ = try? PropertyListEncoder().encode(burn.samples) }
  timing("real burn serialize cadence") { _ = try? PropertyListEncoder().encode(burn.cadence) }
  var local:[Provider:ActivityLedger] = [:], coverage:[Provider:ActivityCoverage] = [:], readTimes:[Date] = []
  for provider in [Provider.claude,.codex] {
   let cache = try timing("\(provider.rawValue) cache decode") { try PropertyListDecoder().decode(LocalLogScanner.Cache.self,from:Data(contentsOf:root.appendingPathComponent("activity-\(provider.rawValue).plist"))) }
   var ledger = cache.archive
   timing("\(provider.rawValue) retained ledger merge") { for key in cache.files.keys.sorted() { ledger.merge(cache.files[key]!.contribution) }; ledger.trimHours(before:hourKey(now.addingTimeInterval(-ActivityLedger.hourRetention)),now:now) }
   local[provider] = ledger; coverage[provider] = cache.coverageEvidence ?? ActivityCoverage()
   readTimes.append(cache.coverageCheckpointAt ?? cache.coverageThrough ?? .distantPast)
   print("\(provider.rawValue): \(cache.files.count) cached files; \(ledger.days.count) days; \(ledger.hours.count) hour buckets; \(ledger.fine.count) fine buckets")
  }
  let peers = try timing("peer archive native decode") { try PropertyListDecoder().decode([PeerActivityArchive].self,from:Data(contentsOf:root.appendingPathComponent("peer-activity.plist"))) }
  let suite = "AIMeter.RealHistory.Private.\(UUID().uuidString)", prefs = UserDefaults(suiteName:suite)!
  defer { prefs.removePersistentDomain(forName:suite) }
  let accounts = AccountCache(preferences:prefs)
  let activity = ActivityStore(accounts:accounts,preferences:prefs,cacheDirectory:root,
   scanLocal:{ _ in fatalError("No scanners") },readCodexUsage:{ fatalError("No provider reads") },readCursor:{ _ in fatalError("No provider reads") })
  await activity.waitForCursorHistoryForTests()
  precondition(activity.cursorHistoryAvailability == "ready", "Retained Cursor history must finish loading before measurement")
  let retainedCursor = activity.cursor
  if let cursorRead = activity.lastSuccessfulRead[.cursor] { readTimes.append(cursorRead) }
  activity.load(local:local,cursor:retainedCursor,at:readTimes.min() ?? .distantPast,coverage:coverage); activity.peers = peers.map(\.peer)
  precondition(activity.cursor == retainedCursor, "Benchmark fixture preserves all loaded Cursor fields")
  let enabled:Set<Provider> = [.codex,.claude,.cursor]
  _ = NSApplication.shared
  for range in [-24,90,0] {
   activity.rangeDays = range
   for style in TokenChartStyle.allCases {
    prefs.set(style.rawValue,forKey:"activityChartStyle")
    prefs.set(range < 0 ? 5 : 60,forKey:"activityBucketMinutes")
    for width in [CGFloat(280),760] {
     func rootView(_ date:Date) -> AnyView {
      var section = ActivitySection(activity:activity,accounts:accounts,enabled:enabled,width:width,now:date)
      section.usePreferencesForTests(prefs)
      return AnyView(section.frame(width:width).defaultAppStorage(prefs))
     }
     let label = "full surface \(range) \(style.rawValue) \(Int(width))"
     let view = timing(label+" mount") { NSHostingView(rootView:rootView(now)) }
     let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:width,height:1000),styleMask:[.borderless],backing:.buffered,defer:false)
     window.isReleasedWhenClosed = false; window.contentView = view
     timing(label+" initial layout") { view.layoutSubtreeIfNeeded(); view.frame = NSRect(origin:.zero,size:view.fittingSize); window.setContentSize(view.fittingSize) }
     if let bitmap = view.bitmapImageRepForCachingDisplay(in:view.bounds) { timing(label+" bitmap") { view.cacheDisplay(in:view.bounds,to:bitmap) } }
     var updates:[Double] = []
     for tick in 1...5 {
      let start = DispatchTime.now().uptimeNanoseconds
      view.rootView = rootView(now.addingTimeInterval(Double(tick*15))); view.layoutSubtreeIfNeeded()
      updates.append(Double(DispatchTime.now().uptimeNanoseconds-start)/1e6)
     }
     updates.sort();print(label+" clock layout median \(updates[2]) ms max \(updates.last!) ms")
     window.contentView = nil;window.close()
    }
   }
  }

 }
}

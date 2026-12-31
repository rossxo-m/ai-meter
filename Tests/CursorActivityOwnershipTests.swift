import Foundation
import Darwin

@main enum CursorActivityOwnershipTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let ownerA = "issuer-A|same-user", ownerB = "issuer-B|same-user"
    static func json(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
    static func session(_ subject: String, signature: String = "test") throws -> CursorSession {
        let payload = try json(["sub":subject,"exp":now.addingTimeInterval(86400).timeIntervalSince1970]).base64EncodedString()
            .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        return CursorSession(accessToken: "test.\(payload).\(signature)")!
    }
    final class Box: @unchecked Sendable {
        var value: CursorSession?
        init(_ value: CursorSession?) { self.value = value }
        func load(_ mode: CursorSession.ReadMode) throws -> CursorSession { guard let value else { throw CursorClientError.notSignedIn }; return value }
    }
    static func row(_ input: Int = 100, charge: Double? = nil) -> [String:Any] {
        var row: [String:Any] = ["timestamp":String(Int64(now.addingTimeInterval(-3600).timeIntervalSince1970*1000)),
            "model":"synthetic-unpriced", "tokenUsage":["inputTokens":input,"outputTokens":10,"totalCents":999]]
        if let charge { row["chargedCents"] = charge }
        return row
    }
    @MainActor static func main() async throws {
        try await binding()
        try await accountHistory()
        try await invalidAndFailedPersistence()
        try publishedPriceBasis()
        try peerAccountReplacement()
        try concurrentPersistence()
        try await totalOverPageLimit()
        try await queuedOwnedGenerations()
        print("Cursor activity ownership tests passed: publication, per-account history, watermark isolation, durability and money bases")
    }
    static func totalOverPageLimit() async throws {
        var requests = 0, total = 301
        let box = Box(try session("too-many-events|fixture"))
        var client = CursorClient(loadSession: box.load, publicationClock: { now })
        client.activityTransport = { _, _, _ in
            requests += 1
            return (try json(["totalUsageEventsCount": total, "usageEventsDisplay": Array(repeating: row(), count: 100)]), 200)
        }
        func read(_ after: TimeInterval) async throws -> CursorActivityRead {
            try await client.readActivityForPublication(now: now.addingTimeInterval(after), maximumPages: 3) { _ in now.addingTimeInterval(-86400) }
        }
        for quarter in 0..<96 {
            do {
                _ = try await read(Double(quarter) * 900)
                preconditionFailure("A total over the page limit cannot be read")
            } catch let error as CursorActivityTooLarge { precondition(error.retryAt == now.addingTimeInterval(86_400)) }
        }
        precondition(requests == 1, "One request a day while the total is over the page limit")
        box.value = try session("other-account|fixture"); total = 300
        let other = try await read(0)
        precondition(requests == 4 && other.ledger.counts(since: "").requests == 300, "Exactly the limit is read, and another account does not wait")
    }
    static func binding() async throws {
        let a = try session(ownerA), b = try session(ownerB)
        for change in [Optional(b), nil, Optional(try session(ownerA, signature:"rotated"))] {
            let box = Box(a)
            var requested: [String] = [], subjects: [String] = []
            var client = CursorClient(loadSession: box.load, publicationClock:{now})
            client.activityTransport = { _, body, headers in
                requested.append(headers["Cookie"]!)
                if body["page"] as? Int == 2 { box.value = change }
                return (try json(["totalUsageEventsCount":2,"usageEventsDisplay":[row()]]),200)
            }
            do {
                _ = try await client.readActivityForPublication(now:now) { subject in subjects.append(subject); return now.addingTimeInterval(-86400) }
                preconditionFailure("Changed session must not publish activity")
            } catch is CursorClientError {}
            precondition(subjects == [ownerA] && requested.count == 2 && Set(requested).count == 1)
        }
        var unreported = row(); unreported["chargedCents"] = NSNull()
        let parsed = try CursorUsage.events(from:json(["totalUsageEventsCount":1,"usageEventsDisplay":[unreported]]))
        precondition(parsed.0[0].chargedCents == nil, "Explicit null remains unreported, never a known zero")
        let box = Box(a)
        var client = CursorClient(loadSession:box.load, publicationClock:{now})
        client.activityTransport = { _,_,_ in (try json(["totalUsageEventsCount":2,"usageEventsDisplay":[row(charge:0),row()]]),200) }
        let read = try await client.readActivityForPublication(now:now) { _ in now.addingTimeInterval(-86400) }
        precondition(read.subject == ownerA && read.through == now)
        let costs = read.reportedCost.models(since: "")
        precondition(costs.first{$0.model == "reported"}?.counts.requests == 1)
        precondition(costs.first{$0.model == "reported"}?.counts.cents == 0)
        precondition(costs.first{$0.model == "missing"}?.counts.requests == 1)
        precondition(read.ledger.counts(since: "").cents == 0, "tokenUsage.totalCents cannot become a billed amount")
        for invalid in [row(Int.max), row(charge:-1)] {
            client.activityTransport = {_,_,_ in (try json(["totalUsageEventsCount":1,"usageEventsDisplay":[invalid]]),200)}
            do { _ = try await client.readActivityForPublication(now:now) {_ in now.addingTimeInterval(-86400)}; preconditionFailure("Invalid counts or charges cannot publish") }
            catch is ProviderError {}
        }
        box.value = b
        do { try read.validatePublication(); preconditionFailure("Publication boundary rechecks identity") } catch is CursorClientError {}
        box.value = a
        client.activityTransport = { _,_,_ in
            try? await Task.sleep(nanoseconds:20_000_000)
            return (try json(["totalUsageEventsCount":1,"usageEventsDisplay":[row()]]),200)
        }
        let task = Task { try await client.readActivityForPublication(now:now) { _ in now.addingTimeInterval(-86400) } }
        task.cancel()
        do { _ = try await task.value; preconditionFailure("Cancellation must not publish") } catch is CancellationError {}
    }
    @MainActor static func accountHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cursor-owned-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let prefs = UserDefaults(suiteName:"cursor-owned-\(UUID().uuidString)")!
        struct Legacy:Codable { var ledger:ActivityLedger; var fetchedThrough:Date; var coveredSince:Date; var bucketVersion=3; var dayStorageVersion=1 }
        var old = ActivityLedger(); old.add(now.addingTimeInterval(-7200),model:"legacy-unowned",TokenCounts(input:999),now:now)
        let oldURL = root.appendingPathComponent("activity-cursor.day-v1.plist")
        let oldBytes = try PropertyListEncoder().encode(Legacy(ledger:old,fetchedThrough:now,coveredSince:now.addingTimeInterval(-100*86400)))
        try oldBytes.write(to:oldURL)
        let box = Box(try session(ownerA))
        var starts: [String:[Date]] = [:]
        var client = CursorClient(loadSession:box.load,publicationClock:{now})
        client.activityTransport = { _,_,_ in
            let rows = box.value!.subject == ownerA ? [row(charge:0),row()] : [row(500,charge:5)]
            return (try json(["totalUsageEventsCount":rows.count,"usageEventsDisplay":rows]),200)
        }
        let reader: ([String:CursorActivityAccount],Date) async throws -> CursorActivityRead = { accounts,cutoff in
            try await client.readActivityForPublication(now:cutoff) { subject in
                let saved=accounts[subject]
                let start=cursorRefreshStart(fetchedThrough:saved?.fetchedThrough,coveredSince:saved?.coveredSince,now:cutoff)
                starts[subject,default:[]].append(start); return start
            }
        }
        let accounts = AccountCache(preferences:prefs)
        let store = ActivityStore(accounts:accounts,preferences:prefs,cacheDirectory:root,readCursorAccount:reader,clock:{now})
        await store.waitForCursorHistoryForTests()
        precondition(store.cursorActivityOwner == nil && store.cursor.counts(since: "").total == 0 && store.cursorUnownedActivity.counts(since: "").total == 999)
        func refresh() async { store.refresh(enabled:[.cursor],force:true); while store.loading.contains(.cursor) { await Task.yield() }; await store.waitForCursorCacheForTests() }
        await refresh()
        precondition(store.cursorActivityOwner == ownerA && store.cursor.counts(since: "").total == 220)
        let costA = store.cursorReportedCost(since: "")
        precondition(costA.cents == 0 && costA.reported == 1 && costA.missing == 1)
        box.value = try session(ownerB); await refresh()
        precondition(store.cursorActivityAccounts.accounts.count == 2 && store.cursorActivityOwner == ownerB)
        precondition(store.cursor.counts(since: "").total == 510 && store.cursorUnownedActivity.counts(since: "").total == 999)
        precondition(store.cursorActivityAccounts.accounts[ownerA]!.ledger.counts(since: "").total == 220)
        precondition(starts[ownerA]!.first == starts[ownerB]!.first, "Each new opaque account receives its own full backfill")
        box.value = try session(ownerA); await refresh()
        precondition(starts[ownerA]!.last! > starts[ownerA]!.first!, "Only the same known owner resumes incrementally")
        precondition(store.cursor.counts(since: "").total == 220, "Refetch replaces rather than duplicates")
        store.scope = .cursor
        let value = store.value(enabled:[.cursor],since:"",days:30,capabilities:nil,plans:[.cursor:"Ultra"])
        precondition(value.byProvider.isEmpty && value.unpricedTokens == 220 && value.planCost.isEmpty && value.multiple == nil)
        box.value = nil; await refresh()
        precondition(store.errors[.cursor] != nil && store.cursorActivityOwner == ownerA && store.cursor.counts(since: "").total == 220)
        let originalAfter = try Data(contentsOf:oldURL)
        precondition(originalAfter == oldBytes, "Owned cache never overwrites or adopts unowned source bytes")
        let restart = ActivityStore(accounts:accounts,preferences:prefs,cacheDirectory:root,readCursorAccount:reader,clock:{now})
        await restart.waitForCursorHistoryForTests()
        precondition(restart.cursorActivityAccounts.accounts.count == 2 && restart.cursorActivityOwner == ownerA)
        precondition(restart.cursorUnownedActivity == old && restart.cursor.counts(since: "").total == 220)
        let retained = ActivityStore.prepareRetainedDayRows(restart.retainedDayInputs(enabled:[.cursor]))
        precondition(retained.contains{$0.source.contains(ownerA)} && retained.contains{$0.source.contains(ownerB)} && retained.contains{$0.source.contains("unowned")})
        let path = root.appendingPathComponent("activity-cursor.accounts-v1.plist")
        let saved = try ActivityCacheDecoder.decode(CursorActivityAccounts.self,from:Data(contentsOf:path))
        precondition(saved.valid && saved.accounts.count == 2)
    }
    @MainActor static func invalidAndFailedPersistence() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("cursor-failure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        let prefs=UserDefaults(suiteName:"cursor-failure-\(UUID().uuidString)")!
        let accounts=AccountCache(preferences:prefs)
        let path=root.appendingPathComponent("activity-cursor.accounts-v1.plist")
        let invalid=Data("synthetic invalid cache".utf8); try invalid.write(to:path)
        let blocked=ActivityStore(accounts:accounts,preferences:prefs,cacheDirectory:root,
            readCursorAccount:{_,_ in preconditionFailure("Unreadable history must block overwrite")},clock:{now})
        await blocked.waitForCursorHistoryForTests()
        blocked.refresh(enabled:[.cursor],force:true)
        while blocked.loading.contains(.cursor) {await Task.yield()}
        precondition(blocked.cursorPersistenceWarning != nil && blocked.errors[.cursor] != nil)
        let unchanged=try Data(contentsOf:path);precondition(unchanged == invalid)
        try FileManager.default.removeItem(at:path)
        var row=ActivityLedger();row.add(now,model:"synthetic",TokenCounts(input:5),now:now)
        let reader:([String:CursorActivityAccount],Date) async throws -> CursorActivityRead = {_,_ in
            CursorActivityRead(subject:ownerA,ledger:row,reportedCost:ActivityLedger(),since:now.addingTimeInterval(-86400),through:now,validatePublication:{})
        }
        let fresh=ActivityStore(accounts:accounts,preferences:prefs,cacheDirectory:root,readCursorAccount:reader,clock:{now})
        await fresh.waitForCursorHistoryForTests()
        try FileManager.default.createDirectory(at:path,withIntermediateDirectories:false)
        fresh.refresh(enabled:[.cursor],force:true)
        while fresh.loading.contains(.cursor) {await Task.yield()}
        await fresh.waitForCursorCacheForTests()
        precondition(fresh.cursor.counts(since:"").total == 5 && fresh.cursorPersistenceWarning != nil)
        let rejected=ActivityStore(accounts:accounts,preferences:prefs,cacheDirectory:nil,readCursorAccount:{_,_ in
            CursorActivityRead(subject:ownerB,ledger:row,reportedCost:ActivityLedger(),since:now.addingTimeInterval(-86400),through:now,
                validatePublication:{throw CursorClientError.notSignedIn})
        },clock:{now})
        rejected.refresh(enabled:[.cursor],force:true)
        while rejected.loading.contains(.cursor) {await Task.yield()}
        precondition(rejected.cursorActivityOwner == nil && rejected.cursor.isEmpty && rejected.errors[.cursor] != nil)
    }

    @MainActor static func publishedPriceBasis() throws {
        let prefs=UserDefaults(suiteName:"cursor-price-\(UUID().uuidString)")!
        let store=ActivityStore(accounts:AccountCache(preferences:prefs),preferences:prefs,cacheDirectory:nil)
        var ledger=ActivityLedger()
        let counts=TokenCounts(input:1_000_000,output:1_000_000,cents:999_999)
        ledger.add(now,model:"composer-2.5",counts,now:now)
        store.load(local:[:],cursor:ledger,at:now);store.scope = .cursor
        let catalog=try JSONDecoder().decode(ModelCapabilities.self,from:Data(contentsOf:URL(fileURLWithPath:"docs/model-capabilities.json")))
        let result=store.value(enabled:[.cursor],since:"",days:30,capabilities:catalog,plans:[.cursor:"Ultra"])
        let quote=catalog.priceQuote(for:"composer-2.5")!
        precondition(result.total == quote.price.estimate(counts).minimum && result.total != counts.cents/100)
        precondition(result.includesCursorProduct && result.label.contains("Published"))
        precondition(result.pricingVerificationDates.contains(quote.verifiedAt!) && !result.pricingContexts.isEmpty)
        precondition(result.planCost.isEmpty && result.multiple == nil)
    }

    static func peerAccountReplacement() throws {
        var a=ActivityLedger(),b=ActivityLedger()
        a.add(now.addingTimeInterval(-7200),model:"account-a",TokenCounts(input:99),now:now)
        b.add(now.addingTimeInterval(-3600),model:"account-b",TokenCounts(input:7),now:now)
        func peer(_ ledger:ActivityLedger) throws -> PeerDevice {
            // Current exporters omit account time maps, but older retained archives or
            // optional full-set publishers can carry them. No owner continuity is implied.
            var history=ledger.dayHistoryWire as! [String:Any]
            history["hours"]=ledger.hours;history["fine"]=ledger.fine;history["hourModels"]=ledger.hourModels
            let bytes=try json(["schema":"ai-meter.snapshot/1","generated_at":now.timeIntervalSince1970,
                "device":["id":"synthetic-sender","name":"Synthetic","platform":"macos"],"providers":[],
                "activity":["day_history_version":1,"device_day_history":[:],"account_day_history":["cursor":history]]])
            return PeerDevice.parse(bytes,fetchedAt:now)!
        }
        let received=try peer(b).retainingActivity(from:peer(a)).accountActivity[.cursor]!.ledger
        precondition(received.days == b.days && received.hours == b.hours && received.fine == b.fine)
        precondition(received.hourModels == b.hourModels,"Account snapshots cannot refill another owner's omitted time dimensions")
    }

    static func concurrentPersistence() throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("cursor-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:directory)}
        let path=directory.appendingPathComponent("activity-cursor.accounts-v1.plist")
        func history(_ subject:String,_ time:Double,_ tokens:Int64)->CursorActivityAccounts {
            var account=CursorActivityAccount(subject:subject)
            account.ledger.add(now,model:"synthetic",TokenCounts(input:tokens),now:now)
            account.fetchedThrough=now.addingTimeInterval(time);account.coveredSince=now.addingTimeInterval(-86400)
            return CursorActivityAccounts(accounts:[subject:account],lastSelectedSubject:subject)
        }
        func load() throws -> CursorActivityAccounts {try ActivityCacheDecoder.decode(CursorActivityAccounts.self,from:Data(contentsOf:path))}
        let a=CursorOwnedCacheWriter(),b=CursorOwnedCacheWriter()
        let first=history(ownerA,1,10),second=history(ownerB,2,20)
        _=try a.commit(first,to:path)
        let both=try b.commit(second,to:path)
        precondition(both.accounts.count==2 && both.accounts[ownerA]==first.accounts[ownerA])
        let newer=history(ownerA,3,30)
        _=try a.commit(newer,to:path)
        let saved=try Data(contentsOf:path)
        let stale=CursorOwnedCacheWriter(baseline:first)
        do {_=try stale.commit(history(ownerA,2,15),to:path);preconditionFailure("Stale writer cannot overwrite a newer owner")}
        catch CursorOwnedCacheWriter.Failure.conflict {}
        let unchanged=try Data(contentsOf:path);precondition(unchanged==saved)
        // Same-owner divergence is not resolved by guessing that a later cutoff includes
        // another process's corrections. Both disk and unsaved input remain intact.
        do {_=try stale.commit(history(ownerA,4,40),to:path);preconditionFailure("Concurrent divergence requires reconciliation")}
        catch CursorOwnedCacheWriter.Failure.conflict {}
        let stillUnchanged=try Data(contentsOf:path);precondition(stillUnchanged==saved)
        var bUpdate=both;bUpdate.accounts[ownerB]=history(ownerB,5,50).accounts[ownerB]
        let merged=try b.commit(bUpdate,to:path)
        precondition(merged.accounts[ownerA]==newer.accounts[ownerA] && merged.accounts[ownerB]?.ledger.counts(since:"").total==50)
        let lock=Darwin.open(path.appendingPathExtension("lock").path,O_RDWR|O_CREAT,mode_t(0o600))
        precondition(lock>=0 && flock(lock,LOCK_EX|LOCK_NB)==0)
        do {_=try b.commit(bUpdate,to:path);preconditionFailure("Busy lock must fail without blocking")}
        catch CursorOwnedCacheWriter.Failure.busy {}
        flock(lock,LOCK_UN);Darwin.close(lock)
        let beforeCancellation=try Data(contentsOf:path)
        do {_=try b.commit(bUpdate,to:path,validate:{
            let staged=try FileManager.default.contentsOfDirectory(atPath:directory.path);precondition(staged.contains{$0.hasSuffix(".tmp")})
            throw CancellationError()
        });preconditionFailure("Cancelled commit must not publish")} catch is CancellationError {}
        let cancelled=try Data(contentsOf:path);precondition(cancelled==beforeCancellation)
        let cleaned=try FileManager.default.contentsOfDirectory(atPath:directory.path);precondition(!cleaned.contains{$0.hasSuffix(".tmp")})
        let blocked=directory.appendingPathComponent("blocked.accounts-v1.plist")
        do {_=try CursorOwnedCacheWriter().commit(first,to:blocked,validate:{
            try FileManager.default.createDirectory(at:blocked,withIntermediateDirectories:false)
        });preconditionFailure("Failed atomic rename must not publish")} catch CursorOwnedCacheWriter.Failure.storage {}
        let failedFiles=try FileManager.default.contentsOfDirectory(atPath:directory.path)
        precondition(!failedFiles.contains{$0.hasSuffix(".tmp")})
        let restored=try load();precondition(restored.accounts.count==2 && restored.valid)
        // A failed lock/write can be retried without discarding a different unsaved account.
        var unsaved=restored;unsaved.accounts["issuer-C|synthetic"]=history("issuer-C|synthetic",6,60).accounts["issuer-C|synthetic"]
        unsaved.lastSelectedSubject="issuer-C|synthetic"
        let retry=try b.commit(unsaved,to:path);precondition(retry.accounts.count==3)
    }

    @MainActor static func queuedOwnedGenerations() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("cursor-generations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:directory)}
        let prefs=UserDefaults(suiteName:"cursor-generations-\(UUID().uuidString)")!
        let started=DispatchSemaphore(value:0),release=DispatchSemaphore(value:0)
        var index=0
        let store=ActivityStore(accounts:AccountCache(preferences:prefs),preferences:prefs,cacheDirectory:directory,
            readCursorAccount:{_,_ in
                index+=1;let iteration=index
                let subject=iteration==2 ? ownerB : ownerA
                var ledger=ActivityLedger();ledger.add(now,model:"synthetic",TokenCounts(input:Int64(iteration*10)),now:now)
                return CursorActivityRead(subject:subject,ledger:ledger,reportedCost:ActivityLedger(),
                    since:now.addingTimeInterval(-86400),through:now.addingTimeInterval(Double(iteration)),validatePublication:{
                        if iteration==1 && !Thread.isMainThread {
                            started.signal();precondition(release.wait(timeout:.now()+15) == .success)
                        }
                    })
            },clock:{now.addingTimeInterval(10)})
        await store.waitForCursorHistoryForTests()
        func refresh() async {store.refresh(enabled:[.cursor],force:true);while store.loading.contains(.cursor){await Task.yield()}}
        await refresh()
        let entered=await withCheckedContinuation { (continuation:CheckedContinuation<Bool,Never>) in
            DispatchQueue.global().async {continuation.resume(returning:started.wait(timeout:.now()+10) == .success)}
        }
        precondition(entered)
        await refresh();await refresh()
        precondition(store.cursorActivityAccounts.accounts[ownerA]?.ledger.counts(since:"").total==30)
        release.signal();await store.waitForCursorCacheForTests()
        precondition(store.cursorPersistenceWarning==nil && store.cursorActivityOwner==ownerA)
        precondition(store.cursorActivityAccounts.accounts[ownerA]?.ledger.counts(since:"").total==30)
        precondition(store.cursorActivityAccounts.accounts[ownerB]?.ledger.counts(since:"").total==20)
        let saved=try ActivityCacheDecoder.decode(CursorActivityAccounts.self,from:Data(contentsOf:directory.appendingPathComponent("activity-cursor.accounts-v1.plist")))
        precondition(saved.accounts[ownerA]?.ledger.counts(since:"").total==30 && saved.accounts[ownerB]?.ledger.counts(since:"").total==20)
    }

}

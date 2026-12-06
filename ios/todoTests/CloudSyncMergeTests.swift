import Foundation
import SwiftData
import Testing
@testable import todo

/// Multi-device scenarios for conflict suppression. Each device owns its stores,
/// installation and journal. Devices either share one revision store (always
/// online) or own separate mirrors connected by `deliver`, which reproduces two
/// CloudKit saves that happened before either device imported the other.
@MainActor
@Suite("Cloud sync conflict suppression across devices", .serialized)
struct CloudSyncMergeTests {
    @MainActor
    private final class Device {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudMerge-\(UUID().uuidString)")
        let app: ModelContext
        let email: ModelContext
        let meeting: ModelContext
        let cloud: ModelContext
        let installation = UUID().uuidString
        private(set) var engine: FullCloudSyncEngine

        init(sharedCloud: ModelContainer? = nil) throws {
            func context(_ schema: Schema) throws -> ModelContext {
                let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
                let context = ModelContext(try ModelContainer(for: schema, configurations: [configuration]))
                context.autosaveEnabled = false
                return context
            }
            app = try context(AppDataContainer.appSchema)
            email = try context(AppDataContainer.emailSchema)
            meeting = try context(AppDataContainer.meetingSchema)
            if let sharedCloud {
                cloud = ModelContext(sharedCloud)
                cloud.autosaveEnabled = false
            } else {
                cloud = try context(Schema([CloudDataRevision.self]))
            }
            engine = try FullCloudSyncEngine(cloud: cloud, installationID: installation,
                journalURL: root.appendingPathComponent("journal.json"))
        }

        /// Process restart with the same durable journal.
        func restart() throws {
            engine = try FullCloudSyncEngine(cloud: cloud, installationID: installation,
                journalURL: root.appendingPathComponent("journal.json"))
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func snapshot() throws -> CloudModelCodec.Snapshot {
            try CloudModelCodec.capture(app: app, email: email, meeting: meeting)
        }

        func todo(_ id: UUID) throws -> Todo {
            try #require(app.fetch(FetchDescriptor<Todo>()).first { $0.id == id })
        }

        func todoCount() throws -> Int { try app.fetch(FetchDescriptor<Todo>()).count }

        func payload(_ key: String) throws -> Data { try #require(snapshot().records[key]) }

        func rows(_ key: String) throws -> [CloudDataRevision] {
            try cloud.fetch(FetchDescriptor<CloudDataRevision>()).filter { $0.itemKey == key }
        }

        func conflicts() async throws -> [CloudSyncConflict] {
            try await engine.modelConflicts(local: snapshot())
        }

        /// Same composition as the production pass: reviewed keys are held.
        func sync(isValid: @escaping () -> Bool = { true }, afterApply: @escaping () -> Void = {},
                  beforeReconcile: () throws -> Void = {}) async throws {
            let snapshot = try snapshot()
            let conflicts = try await engine.modelConflicts(local: snapshot)
            try beforeReconcile()
            try await engine.reconcile(digests: snapshot.records.mapValues(CloudFileStore.digest),
                temporarilyUnavailable: snapshot.conflictingKeys.union(conflicts.map(\.itemKey))
                    .union(engine.unavailableConflictKeys),
                isValid: isValid,
                load: { snapshot.records[$0] },
                apply: { key, payload in
                    try CloudModelCodec.apply(key: key, payload: payload, app: self.app, email: self.email, meeting: self.meeting)
                    for context in [self.app, self.email, self.meeting] where context.hasChanges { try context.save() }
                    afterApply()
                })
        }
    }

    private let date = Date(timeIntervalSinceReferenceDate: 810_000_000)

    private func key(_ id: UUID) -> String { "Todo/" + id.uuidString.lowercased() }

    private func sharedCloud() throws -> ModelContainer {
        let schema = Schema([CloudDataRevision.self])
        return try ModelContainer(for: schema, configurations: [
            ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
    }

    @discardableResult
    private func insertTodo(on device: Device, id: UUID, title: String, created: Date? = nil) throws -> Todo {
        let row = Todo(title: title, notes: "Original notes")
        row.id = id
        row.createdAt = created ?? date
        row.updatedAt = created ?? date
        device.app.insert(row)
        try device.app.save()
        return row
    }

    /// Copies revisions another device saved, as the CloudKit mirror would.
    private func deliver(from source: Device, to destination: Device) throws {
        let present = Set(try destination.cloud.fetch(FetchDescriptor<CloudDataRevision>()).map(\.revisionID))
        for row in try source.cloud.fetch(FetchDescriptor<CloudDataRevision>()) where !present.contains(row.revisionID) {
            let copy = CloudDataRevision(itemKey: row.itemKey, clock: row.logicalClock,
                installationID: row.installationID, payload: row.payload, digest: row.contentDigest)
            copy.revisionID = row.revisionID
            copy.isTombstone = row.isTombstone
            destination.cloud.insert(copy)
        }
        try destination.cloud.save()
    }

    private func exchange(_ a: Device, _ b: Device) throws {
        try deliver(from: a, to: b)
        try deliver(from: b, to: a)
    }

    /// Both devices hold the same synced task.
    private func establish(_ a: Device, _ b: Device, id: UUID, shared: Bool) async throws {
        try insertTodo(on: a, id: id, title: "Quarterly plan")
        try await a.sync()
        if !shared { try deliver(from: a, to: b) }
        try await b.sync()
        try await a.sync()
        #expect(try a.payload(key(id)) == b.payload(key(id)))
    }

    /// Marks the task done and recomputes a device-derived priority, as each
    /// device does after the same user action.
    private func complete(_ device: Device, id: UUID, at time: Date, score: Double, clockSkew: TimeInterval = 0) throws {
        let row = try device.todo(id)
        row.isCompleted = true
        row.completedAt = time
        row.updatedAt = time.addingTimeInterval(clockSkew)
        row.computedPriorityScore = score
        try device.app.save()
    }

    @Test("Two devices completing the same task at the same moment converge to identical bytes without review")
    func simultaneousEquivalentEditsConverge() async throws {
        let a = try Device(), b = try Device()
        defer { a.remove(); b.remove() }
        let id = UUID()
        try await establish(a, b, id: id, shared: false)
        // B's wall clock runs ten years ahead; timestamps never pick a user value.
        try complete(a, id: id, at: date.addingTimeInterval(60), score: 0.2)
        try complete(b, id: id, at: date.addingTimeInterval(90), score: 0.9, clockSkew: 86_400 * 3_650)

        try await a.sync()
        try await b.sync()
        try exchange(a, b)
        #expect(Set(try a.rows(key(id)).map(\.logicalClock)).count == 1)
        #expect(try a.rows(key(id)).count == 2)
        #expect(try await a.conflicts().isEmpty)
        #expect(try await b.conflicts().isEmpty)

        try await a.sync()
        try await b.sync()
        try exchange(a, b)
        try await a.sync()
        try await b.sync()

        for device in [a, b] {
            let row = try device.todo(id)
            #expect(row.isCompleted)
            #expect(row.completedAt == date.addingTimeInterval(60))
            #expect(row.updatedAt == date.addingTimeInterval(90 + 86_400 * 3_650))
            #expect(try device.rows(key(id)).count == 1)
            #expect(try await device.conflicts().isEmpty)
        }
        #expect(try a.payload(key(id)) == b.payload(key(id)))
        #expect(try a.rows(key(id)).first?.contentDigest == CloudFileStore.digest(a.payload(key(id))))
    }

    @Test("A third device with no local edit adopts the peers' merge without review or stale derived values")
    func uneditedThirdDeviceTakesMerge() async throws {
        let a = try Device(), b = try Device(), c = try Device()
        defer { a.remove(); b.remove(); c.remove() }
        let id = UUID()
        try await establish(a, b, id: id, shared: false)
        try deliver(from: a, to: c)
        try await c.sync()
        try complete(a, id: id, at: date.addingTimeInterval(60), score: 0.2)
        try complete(b, id: id, at: date.addingTimeInterval(90), score: 0.9)
        try await a.sync()
        try await b.sync()
        try exchange(a, b)
        try deliver(from: a, to: c)
        try deliver(from: b, to: c)

        #expect(try await c.conflicts().isEmpty)
        try await a.sync()
        try await c.sync()
        let row = try c.todo(id)
        #expect(row.isCompleted)
        #expect(row.completedAt == date.addingTimeInterval(60))
        #expect([0.2, 0.9].contains(row.computedPriorityScore))
        #expect(c.engine.deferredKeys.isEmpty)
        #expect(try c.payload(key(id)) == a.payload(key(id)))
    }

    @Test("Concurrent edits to different user fields stay an explicit review and lose neither version")
    func disjointUserEditsStayReviewed() async throws {
        let a = try Device(), b = try Device()
        defer { a.remove(); b.remove() }
        let id = UUID()
        try await establish(a, b, id: id, shared: false)
        try a.todo(id).title = "Title from A"
        try a.app.save()
        try b.todo(id).notes = "Notes from B"
        try b.app.save()
        try await a.sync()
        try await b.sync()
        try exchange(a, b)

        let review = try #require(try await a.conflicts().first)
        #expect(review.itemKey == key(id))
        #expect(Set(review.versions.compactMap(\.payload)).count == 2)
        try await a.sync()
        #expect(try a.todo(id).title == "Title from A")
        #expect(try a.todo(id).notes == "Original notes")
        #expect(try a.rows(key(id)).count == 2)
    }

    @Test("A rename reverted on another device while this one edits is reviewed, never silently re-applied")
    func revertedRenameIsNotResurrected() async throws {
        let shared = try sharedCloud()
        let a = try Device(sharedCloud: shared), b = try Device(sharedCloud: shared)
        defer { a.remove(); b.remove() }
        let id = UUID()
        try await establish(a, b, id: id, shared: true)
        try a.todo(id).title = "Renamed"
        try a.app.save()
        try await a.sync()
        try await b.sync()
        #expect(try b.todo(id).title == "Renamed")
        try b.todo(id).title = "Quarterly plan"
        try b.app.save()
        try await b.sync()
        try a.todo(id).notes = "Edited while the revert was in flight"
        try a.app.save()

        #expect(try await a.conflicts().map(\.itemKey) == [key(id)])
        try await a.sync()
        #expect(try a.todo(id).title == "Renamed")
        #expect(try a.rows(key(id)).first?.installationID == b.installation)
        #expect(try b.todo(id).title == "Quarterly plan")
    }

    @Test("An offline completion reconnecting after several remote publications converges onto the latest remote")
    func offlineEquivalentEditReconnects() async throws {
        let shared = try sharedCloud()
        let a = try Device(sharedCloud: shared), b = try Device(sharedCloud: shared)
        defer { a.remove(); b.remove() }
        let id = UUID()
        try await establish(a, b, id: id, shared: true)

        try complete(a, id: id, at: date.addingTimeInterval(30), score: 0.1) // Offline on A.
        try complete(b, id: id, at: date.addingTimeInterval(120), score: 0.5)
        try await b.sync()
        try b.todo(id).computedPriorityScore = 0.6 // A second remote publication.
        try b.todo(id).updatedAt = date.addingTimeInterval(180)
        try b.app.save()
        try await b.sync()
        #expect(try b.rows(key(id)).count == 1)

        #expect(try await a.conflicts().isEmpty)
        try await a.sync()
        try await b.sync()
        for device in [a, b] {
            let row = try device.todo(id)
            #expect(row.isCompleted)
            #expect(row.completedAt == date.addingTimeInterval(30))
            #expect(row.updatedAt == date.addingTimeInterval(180))
        }
        #expect(try a.payload(key(id)) == b.payload(key(id)))
        #expect(try a.rows(key(id)).count == 1)
    }

    @Test("An offline user edit reconnecting after a remote edit is held for review, not published over the remote")
    func offlineDivergentEditIsHeld() async throws {
        let shared = try sharedCloud()
        let a = try Device(sharedCloud: shared), b = try Device(sharedCloud: shared)
        defer { a.remove(); b.remove() }
        let id = UUID()
        try await establish(a, b, id: id, shared: true)
        try a.todo(id).notes = "Offline notes"
        try a.app.save()
        try b.todo(id).title = "Remote title"
        try b.app.save()
        try await b.sync()

        #expect(try await a.conflicts().map(\.itemKey) == [key(id)])
        try await a.sync()
        #expect(try a.todo(id).notes == "Offline notes")
        #expect(try a.todo(id).title == "Quarterly plan")
        #expect(try a.rows(key(id)).count == 1)
        #expect(try a.rows(key(id)).first?.installationID == b.installation)
    }

    @Test("A divergent peer arriving between review detection and reconcile holds the key instead of overwriting it")
    func peerArrivingMidPassIsHeld() async throws {
        let shared = try sharedCloud()
        let a = try Device(sharedCloud: shared), b = try Device(sharedCloud: shared)
        defer { a.remove(); b.remove() }
        let id = UUID()
        try await establish(a, b, id: id, shared: true)
        try complete(a, id: id, at: date.addingTimeInterval(30), score: 0.1)
        try complete(b, id: id, at: date.addingTimeInterval(60), score: 0.4)
        try await b.sync()
        let renamed = try b.payload(key(id))

        try await a.sync(beforeReconcile: {
            // Another installation's rename imports after modelConflicts ran.
            let envelope = try JSONSerialization.jsonObject(with: renamed) as! [String: Any]
            var fields = envelope["fields"] as! [String: String]
            fields["title"] = Data(#""Renamed elsewhere""#.utf8).base64EncodedString()
            var changed = envelope
            changed["fields"] = fields
            let payload = try JSONSerialization.data(withJSONObject: changed, options: [.sortedKeys])
            let latest = try #require(try a.rows(key(id)).first)
            a.cloud.insert(CloudDataRevision(itemKey: key(id), clock: latest.logicalClock,
                installationID: UUID().uuidString, payload: payload))
            try a.cloud.save()
        })
        #expect(a.engine.deferredKeys.contains(key(id)))
        #expect(try a.rows(key(id)).count == 2)
        #expect(try a.todo(id).completedAt == date.addingTimeInterval(30))
        #expect(try await a.conflicts().map(\.itemKey) == [key(id)])
    }

    @Test("A merge interrupted after the local apply replays after restart without review or loss")
    func interruptedMergeReplays() async throws {
        let shared = try sharedCloud()
        let a = try Device(sharedCloud: shared), b = try Device(sharedCloud: shared)
        defer { a.remove(); b.remove() }
        let id = UUID()
        try await establish(a, b, id: id, shared: true)
        try complete(a, id: id, at: date.addingTimeInterval(30), score: 0.1)
        try complete(b, id: id, at: date.addingTimeInterval(60), score: 0.4)
        try await b.sync()

        var interrupted = false
        await #expect(throws: CancellationError.self) {
            try await a.sync(isValid: { !interrupted }, afterApply: { interrupted = true })
        }
        // The merged bytes committed locally; the cloud publication did not.
        #expect(try a.todo(id).completedAt == date.addingTimeInterval(30))
        #expect(try a.todo(id).updatedAt == date.addingTimeInterval(60))
        #expect(try a.rows(key(id)).count == 1)
        #expect(try a.rows(key(id)).first?.installationID == b.installation)

        try a.restart()
        #expect(try await a.conflicts().isEmpty)
        try await a.sync()
        try await b.sync()
        #expect(try a.rows(key(id)).count == 1)
        #expect(try a.rows(key(id)).first?.installationID == a.installation)
        #expect(try b.todo(id).completedAt == date.addingTimeInterval(30))
        #expect(try a.payload(key(id)) == b.payload(key(id)))
    }

    @Test("Two devices creating one stable identity converge to a single task with the earliest creation time",
          arguments: [false, true])
    func duplicateCreationConverges(simultaneous: Bool) async throws {
        let shared = try sharedCloud()
        let a = try Device(sharedCloud: simultaneous ? nil : shared)
        let b = try Device(sharedCloud: simultaneous ? nil : shared)
        defer { a.remove(); b.remove() }
        // A deterministic mail-action identity ingested on both devices.
        let id = EmailAnalysisContract.deterministicTodoID(provider: .gmail, sourceAccountNamespace: "user@example.com",
            messageID: "synthetic-message", itemIdentity: EmailAnalysisContract.actionIdentifier("Send the report"))
        let first = try insertTodo(on: a, id: id, title: "Send the report", created: date)
        first.computedPriorityScore = 0.4
        try a.app.save()
        let second = try insertTodo(on: b, id: id, title: "Send the report", created: date.addingTimeInterval(45))
        second.computedPriorityScore = 0.7
        try b.app.save()

        try await a.sync()
        try await b.sync()
        if simultaneous {
            try exchange(a, b)
            #expect(try await a.conflicts().isEmpty)
            try await a.sync()
            try await b.sync()
            try exchange(a, b)
        }
        try await a.sync()
        try await b.sync()

        for device in [a, b] {
            #expect(try device.todoCount() == 1)
            #expect(try device.todo(id).createdAt == date)
            #expect(try device.todo(id).updatedAt == date.addingTimeInterval(45))
            #expect(try device.rows(key(id)).count == 1)
            #expect(try await device.conflicts().isEmpty)
        }
        #expect(try a.payload(key(id)) == b.payload(key(id)))
    }

    @Test("Simultaneous duplicate creations with different user text stay reviewable instead of silently keeping one")
    func divergentDuplicateCreationIsReviewed() async throws {
        let a = try Device(), b = try Device()
        defer { a.remove(); b.remove() }
        let id = UUID()
        try insertTodo(on: a, id: id, title: "Call the bank")
        try insertTodo(on: b, id: id, title: "Call the bank about the card")
        try await a.sync()
        try await b.sync()
        try exchange(a, b)
        #expect(try await a.conflicts().map(\.itemKey) == [key(id)])
        try await a.sync()
        #expect(try a.todo(id).title == "Call the bank")
        #expect(try a.rows(key(id)).count == 2)
    }

    @Test("Field merge policy is symmetric, deterministic and fails closed")
    func codecMergeContract() throws {
        let device = try Device()
        defer { device.remove() }
        let id = UUID()
        let row = try insertTodo(on: device, id: id, title: "Base")
        row.computedPriorityScore = 0.3
        try device.app.save()
        let older = try device.payload(key(id))
        row.computedPriorityScore = 0.8
        row.updatedAt = date.addingTimeInterval(10)
        try device.app.save()
        let newer = try device.payload(key(id))
        row.title = "Edited"
        try device.app.save()
        let edited = try device.payload(key(id))

        let merged = try #require(CloudModelCodec.mergedPayload(key: key(id), candidates: [older, newer]))
        #expect(merged == newer)
        #expect(CloudModelCodec.mergedPayload(key: key(id), candidates: [merged]) == merged)
        // Dates combine symmetrically; derived values follow the given revision order.
        let reversed = try #require(CloudModelCodec.mergedPayload(key: key(id), candidates: [newer, older]))
        #expect(reversed != merged)
        #expect(CloudModelCodec.mergedPayload(key: key(id), candidates: [older, edited]) == nil)
        #expect(!CloudModelCodec.supportsFieldMerge(key: "EmailMessage/synthetic"))
        #expect(!CloudModelCodec.supportsFieldMerge(key: "MeetingRecord/synthetic"))
        #expect(CloudModelCodec.mergedPayload(key: "EmailMessage/synthetic", candidates: [older]) == nil)
    }
}

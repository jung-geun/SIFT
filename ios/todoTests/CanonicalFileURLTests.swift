import Foundation
import Testing
@testable import todo

/// Devices keep containers under `/private/var` (`/var` is a symlink); the
/// simulator does not, so these tests force a `/private` root on both.
@Suite("Existence-independent canonical file paths")
struct CanonicalFileURLTests {
    private func privateRoot() -> URL {
        let temporary = FileManager.default.temporaryDirectory.path
        let base = temporary.hasPrefix("/private/") ? temporary : "/private/tmp"
        return URL(fileURLWithPath: base, isDirectory: true)
            .appendingPathComponent("SIFTCanonical-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("A root canonicalized before creation equals its canonical form afterwards")
    func canonicalFormDoesNotDependOnExistence() throws {
        let root = privateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = root.appendingPathComponent("Meetings/child").canonicalFileURL
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Meetings/child"),
            withIntermediateDirectories: true)
        #expect(before.path == root.appendingPathComponent("Meetings/child").canonicalFileURL.path)
        #expect(before.resolvingSymlinksInPath().path == before.path)
    }

    @Test("A cloud file store created before its root exists can inventory and restore meeting files")
    func fileStoreRootCreatedLater() async throws {
        let root = privateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CloudFileStore(root: root)
        let id = UUID().uuidString.lowercased()
        let key = CloudFileStore.prefix + "Meetings/\(id)/audio/part-00.flac"
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Meetings"),
            withIntermediateDirectories: true)
        #expect(try await store.capture().isEmpty)
        let bytes = Data("synthetic flac bytes".utf8)
        let result = try await store.apply(key: key, payload: bytes, expectedDigest: nil,
            isAuthorized: { true }, isMeetingAuthorized: { _ in true })
        #expect(result == .applied)
        #expect(try await store.capture()[key]?.digest == CloudFileStore.digest(bytes))
    }

    @Test("A deletion fence recorded under a root created later is found again")
    func deletionFenceRootCreatedLater() throws {
        let root = privateRoot().appendingPathComponent("Meetings", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let id = UUID().uuidString.lowercased()
        try MeetingDeletionFence.recordDeletion(meetingID: id, rootURL: root)
        #expect(try MeetingDeletionFence.isDeleted(meetingID: id, rootURL: root))
        try MeetingDeletionFence.removeDeletedContent(meetingID: id, rootURL: root)
    }
}

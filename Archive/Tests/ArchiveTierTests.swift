import XCTest
import Shared
import Storage
@testable import Archive
@testable import Database

/// Runs the archive tier against a real migrated SQLite database and a scratch directory.
final class ArchiveTierTests: XCTestCase {
    private var root: URL!
    private var database: DatabaseManager!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("archive-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        database = DatabaseManager(databasePath: root.appendingPathComponent("retrace.db").path, storageRootPath: root.path)
        try await database.initialize()
    }

    override func tearDown() async throws {
        try await database.close()
        try? FileManager.default.removeItem(at: root)
    }

    private func makeManager(allowLocalDeletion: Bool = false) -> ArchiveManager {
        ArchiveManager(
            database: database,
            imageExtractor: HEVCStorageExtractor(storageRoot: root.path),
            config: ArchiveConfig(
                cloudRootPath: root.appendingPathComponent("cloud").path,
                allowLocalDeletion: allowLocalDeletion
            )
        )
    }

    func testMigratedDatabaseStoresBucketsAndMembership() async throws {
        try await database.insertArchiveBucket(
            bucketID: "b1", startDate: 1_000, endDate: 2_000, status: ArchiveBucketStatus.compressing.rawValue, createdAt: 3_000
        )
        try await database.recordArchiveMembership(frameIDs: [FrameID(value: 7), FrameID(value: 8)], bucketID: "b1")
        try await database.updateArchiveBucketAfterUpload(
            bucketID: "b1", status: ArchiveBucketStatus.uploaded.rawValue, cloudRelativePath: "2025/01/b1.rtarchive",
            originalByteSize: 100, compressedByteSize: 10
        )

        let members = try await database.getFrameIDsForArchiveBucket(bucketID: "b1")
        XCTAssertEqual(Set(members.map(\.value)), [7, 8])
        let status = try await database.getArchiveBucketStatus(bucketID: "b1")
        XCTAssertEqual(status, ArchiveBucketStatus.uploaded.rawValue)
    }

    func testDisabledByDefault() {
        XCTAssertFalse(ArchiveConfig().enabled)
        XCTAssertFalse(ArchiveConfig().allowLocalDeletion)
    }

    func testReclaimRefusesWithoutConfigSwitchAndConfirmation() async throws {
        do {
            _ = try await makeManager().reclaimLocalStorage(bucketID: "b1", confirm: true)
            XCTFail("reclaim must be refused while allowLocalDeletion is off")
        } catch ArchiveManager.ReclaimError.notAllowedByConfig {}

        do {
            _ = try await makeManager(allowLocalDeletion: true).reclaimLocalStorage(bucketID: "b1", confirm: false)
            XCTFail("reclaim must be refused without confirm")
        } catch ArchiveManager.ReclaimError.notConfirmed {}
    }
}

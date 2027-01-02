import Photos
import UniformTypeIdentifiers
import XCTest
@testable import BranchDAM

final class AppleCameraRollImportNotifierTests: XCTestCase {

    private var engine: FakePendingImportEngine!
    private var recorder: AfterImportRecorder!
    private var afterImport: [(AppleCameraRollImportNotifier.Action, Int)] { recorder.calls }

    override func setUp() {
        super.setUp()
        engine = FakePendingImportEngine()
        recorder = AfterImportRecorder()
        UserDefaults.standard.removeObject(forKey: AppleCameraRollImportNotifier.keyAutoImportEnabled)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: AppleCameraRollImportNotifier.keyAutoImportEnabled)
        super.tearDown()
    }

    private func makeNotifier(failing: Set<String> = []) -> AppleCameraRollImportNotifier {
        AppleCameraRollImportNotifier(
            engine: engine,
            stager: FakeAssetStager(failing: failing),
            budget: .open(),
            approvals: .ephemeral(),
            afterImport: { [recorder = self.recorder!] action, queued in
                recorder.record(action, queued)
            }
        )
    }

    private func asset(_ id: String, at unix: Int64 = 1_724_000_000) -> DiscoveredAsset {
        DiscoveredAsset(localIdentifier: id, filename: "IMG_\(id.prefix(4)).HEIC", creationDateUnix: unix)
    }

    private func run(
        _ notifier: AppleCameraRollImportNotifier,
        _ action: AppleCameraRollImportNotifier.Action,
        stagedBefore: Int64 = .max,
        timeout: TimeInterval = 15.0
    ) -> Bool {
        let handled = HandledFlag()
        waitForRunningTime("\(action)", timeout: timeout) { complete in
            notifier.handleAction(action, stagedBeforeUnix: stagedBefore) { ok in
                handled.value = ok
                complete()
            }
        }
        return handled.value
    }

    func testConstants() {
        XCTAssertEqual(AppleCameraRollImportNotifier.keyAutoImportEnabled, "branchdam_auto_import_camera_roll")
        XCTAssertEqual(AppleCameraRollImportNotifier.categoryIdentifier, "com.branchdam.category.cameraRollImport")
        XCTAssertEqual(AppleCameraRollImportNotifier.actionImportNow, "com.branchdam.action.importNow")
        XCTAssertEqual(AppleCameraRollImportNotifier.actionLater, "com.branchdam.action.later")
        XCTAssertEqual(AppleCameraRollImportNotifier.actionSkip, "com.branchdam.action.skip")
    }

    func testAutoImportPreferencePersistence() {
        let notifier = makeNotifier()
        XCTAssertFalse(notifier.autoImportEnabled)

        notifier.autoImportEnabled = true
        XCTAssertTrue(notifier.autoImportEnabled)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: AppleCameraRollImportNotifier.keyAutoImportEnabled))

        notifier.autoImportEnabled = false
        XCTAssertFalse(notifier.autoImportEnabled)
    }

    func testStagedAssetsArePersistedInTheEngine() {
        let notifier = makeNotifier()
        XCTAssertEqual(notifier.stagePendingAsset(asset("A/L0/001")), .staged)

        let pending = notifier.getPendingAssets()
        XCTAssertEqual(pending.map(\.localId), ["A/L0/001"])
        XCTAssertEqual(pending.first?.filename, "IMG_A/L0.HEIC")
        XCTAssertEqual(pending.first?.capturedAtUnix, 1_724_000_000)
    }

    func testImportNowStagesFilesAndForgetsQueuedAssets() {
        let notifier = makeNotifier()
        _ = notifier.stagePendingAsset(asset("A/L0/001"))
        _ = notifier.stagePendingAsset(asset("B/L0/001"))

        XCTAssertTrue(run(notifier, .importNow))

        XCTAssertEqual(Set(engine.enqueued.map { $0.localID }), ["A/L0/001", "B/L0/001"])
        for entry in engine.enqueued {
            XCTAssertFalse(entry.localPath.hasPrefix("ph://"), "the engine can't read a ph:// path: \(entry.localPath)")
            XCTAssertTrue(entry.localPath.hasPrefix("/staged/"))
        }
        XCTAssertTrue(notifier.getPendingAssets().isEmpty, "queued assets must leave pending_import")
        XCTAssertEqual(afterImport.first?.0, .importNow)
        XCTAssertEqual(afterImport.first?.1, 2)
    }

    func testLivePhotoVideoIsQueuedAndLinkedInConfirmationMode() {
        let links = LinkRecorder()
        let notifier = AppleCameraRollImportNotifier(
            engine: engine,
            stager: FakeAssetStager(livePhotos: ["A/L0/001"]),
            budget: .open(),
            approvals: .ephemeral(),
            afterImport: { _, _ in },
            linkPairedVideo: { still, video, stillName, videoName in
                links.record("\(still) -> \(video) (\(stillName), \(videoName))")
            }
        )
        XCTAssertFalse(notifier.autoImportEnabled, "confirmation mode")
        _ = notifier.stagePendingAsset(asset("A/L0/001"))
        _ = notifier.stagePendingAsset(asset("B/L0/001"))

        XCTAssertTrue(run(notifier, .importNow))

        let videoID = AppleCameraRollImportNotifier.pairedVideoLocalID(stillLocalID: "A/L0/001")
        XCTAssertEqual(videoID, "A/L0/001/pairedVideo")
        XCTAssertEqual(Set(engine.enqueued.map { $0.localID }), ["A/L0/001", "B/L0/001", videoID])
        XCTAssertEqual(links.entries, ["A/L0/001 -> A/L0/001/pairedVideo (IMG_A/L0.HEIC, IMG_LIVE.MOV)"])
    }

    func testFailedMotionTrackKeepsTheRowAndALaterPassQueuesOnlyTheVideo() {
        _ = engine.stagePendingImport(PendingImportItem(localId: "A/L0/001", filename: "a.heic", capturedAtUnix: 1, createdAtUnix: 0))
        let failing = AppleCameraRollImportNotifier(
            engine: engine,
            stager: FakeAssetStager(livePhotos: ["A/L0/001"], failingVideos: ["A/L0/001"]),
            budget: .open(),
            approvals: .ephemeral(),
            afterImport: { _, _ in },
            linkPairedVideo: { _, _, _, _ in }
        )

        XCTAssertTrue(run(failing, .importNow))
        XCTAssertEqual(engine.enqueued.map { $0.localID }, ["A/L0/001"])
        XCTAssertEqual(engine.listPendingImports()?.map(\.localId), ["A/L0/001"],
                       "the row must survive until the motion track is queued")

        let working = AppleCameraRollImportNotifier(
            engine: engine,
            stager: FakeAssetStager(livePhotos: ["A/L0/001"]),
            budget: .open(),
            approvals: .ephemeral(),
            afterImport: { _, _ in },
            linkPairedVideo: { _, _, _, _ in }
        )
        XCTAssertTrue(run(working, .importNow))
        XCTAssertEqual(engine.enqueued.map { $0.localID }, ["A/L0/001", "A/L0/001/pairedVideo"],
                       "the already-queued still is not staged or queued again")
        XCTAssertTrue(working.getPendingAssets().isEmpty)
    }

    func testImportStagesAFewAssetsAtATime() {
        let stager = ConcurrencyProbeStager()
        let notifier = AppleCameraRollImportNotifier(engine: engine, stager: stager, budget: .open(), approvals: .ephemeral(), afterImport: { _, _ in })
        for i in 0..<10 {
            _ = notifier.stagePendingAsset(asset("A/L0/\(i)"))
        }

        XCTAssertTrue(run(notifier, .importNow))

        XCTAssertEqual(engine.enqueued.count, 10)
        XCTAssertLessThanOrEqual(stager.maxInFlight, AppleCameraRollImportNotifier.importChunkSize)
        XCTAssertGreaterThan(stager.maxInFlight, 0)
    }

    func testGalleryImportStagesInsteadOfEnqueueingAPhotoKitPath() async {
        let notifier = makeNotifier()
        let queued = await notifier.importAssets([
            PendingImportItem(localId: "G/L0/001", filename: "g.heic", capturedAtUnix: 1, createdAtUnix: 0)
        ]).queued

        XCTAssertEqual(queued, 1)
        XCTAssertEqual(engine.enqueued.map { $0.localID }, ["G/L0/001"])
        XCTAssertTrue(engine.enqueued.allSatisfy { $0.localPath.hasPrefix("/staged/") })
    }

    func testForcedReuploadRequeuesOnlyTheNamedCompletedAssets() async {
        let notifier = makeNotifier()
        let trashed = PendingImportItem(localId: "G/L0/005", filename: "t.heic", capturedAtUnix: 1, createdAtUnix: 0)
        let other = PendingImportItem(localId: "G/L0/006", filename: "o.heic", capturedAtUnix: 1, createdAtUnix: 0)
        engine.statusOverrides["G/L0/005"] = "COMPLETED"
        engine.statusOverrides["G/L0/006"] = "COMPLETED"

        _ = await notifier.importAssets([trashed, other])
        XCTAssertTrue(engine.enqueued.isEmpty, "a completed asset is not re-queued without the flag")

        _ = await notifier.importAssets([trashed, other], forceReupload: ["G/L0/005"])
        XCTAssertEqual(engine.enqueued.map { $0.localID }, ["G/L0/005"])
    }

    func testGalleryReimportOfAQueuedAssetCountsAsQueued() async {
        let notifier = makeNotifier()
        let item = PendingImportItem(localId: "G/L0/002", filename: "g.heic", capturedAtUnix: 1, createdAtUnix: 0)

        let first = await notifier.importAssets([item]).queued
        let again = await notifier.importAssets([item]).queued

        XCTAssertEqual(first, 1)
        XCTAssertEqual(again, 1, "an asset already in the upload queue is not a failure")
        XCTAssertEqual(engine.enqueued.map { $0.localID }, ["G/L0/002"], "and is not queued twice")
    }

    func testGalleryReimportOfAFailedUploadQueuesItAgain() async {
        let notifier = makeNotifier()
        let item = PendingImportItem(localId: "G/L0/003", filename: "g.heic", capturedAtUnix: 1, createdAtUnix: 0)
        engine.statusOverrides["G/L0/003"] = "FAILED"

        let queued = await notifier.importAssets([item]).queued

        XCTAssertEqual(queued, 1)
        XCTAssertEqual(engine.enqueued.map { $0.localID }, ["G/L0/003"],
                       "a FAILED upload is never picked again on its own, so it must be enqueued again")
        XCTAssertEqual(engine.mediaStatus(localID: "G/L0/003"), "PENDING")
    }

    func testUnreadableStatusStillQueuesTheAsset() async {
        let notifier = makeNotifier()
        engine.failStatusReads = true
        let item = PendingImportItem(localId: "G/L0/004", filename: "g.heic", capturedAtUnix: 1, createdAtUnix: 0)

        let queued = await notifier.importAssets([item]).queued

        XCTAssertEqual(queued, 1)
        XCTAssertEqual(engine.enqueued.map { $0.localID }, ["G/L0/004"])
        XCTAssertNil(notifier.uploadStatus(localID: "G/L0/004"))
    }

    func testUploadStatusCountsOnlyRowsTheUploaderWillPick() {
        for status in ["PENDING", "IN_PROGRESS", "COMPLETED", "OFFLOADED"] {
            XCTAssertTrue(UploadStatus.isQueued(status), status)
        }
        for status in ["FAILED", "NOT_ENQUEUED", ""] {
            XCTAssertFalse(UploadStatus.isQueued(status), status)
        }
    }

    func testAssetWhoseStagingFailsStaysPending() {
        let notifier = makeNotifier(failing: ["B/L0/001"])
        _ = notifier.stagePendingAsset(asset("A/L0/001"))
        _ = notifier.stagePendingAsset(asset("B/L0/001"))

        XCTAssertTrue(run(notifier, .later))

        XCTAssertEqual(engine.enqueued.map { $0.localID }, ["A/L0/001"])
        XCTAssertEqual(notifier.getPendingAssets().map(\.localId), ["B/L0/001"])
        XCTAssertEqual(afterImport.first?.0, .later)
    }

    func testImportAssetPostsPendingImportsChangedOnlyWhenQueued() async {
        let notifier = makeNotifier(failing: ["B/L0/001"])
        // The post is dispatched to the main queue before `importAsset`
        // resumes, so draining that queue is enough; no wall-clock wait.
        @Sendable func drainMain() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        await drainMain()
        let posts = HandledCount()
        posts.value = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .branchdamPendingImportsChanged, object: nil, queue: nil
        ) { _ in posts.value += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        let failed = await notifier.importAsset(
            PendingImportItem(localId: "B/L0/001", filename: "b.heic", capturedAtUnix: 1, createdAtUnix: 0))
        await drainMain()
        XCTAssertEqual(failed, .failed)
        XCTAssertEqual(posts.value, 0)

        let queued = await notifier.importAsset(
            PendingImportItem(localId: "A/L0/001", filename: "a.heic", capturedAtUnix: 1, createdAtUnix: 0))
        await drainMain()
        XCTAssertEqual(queued, .queued)
        XCTAssertEqual(posts.value, 1)
    }

    func testGalleryImportOfAnAssetWhoseStagingFailsQueuesNothing() async {
        // The same staging-failure path as above, driven without any wall-clock
        // wait: `importAssets` suspends until the import finishes, so the only
        // thing a starved CI host can do to this test is make it slower (#284).
        let notifier = makeNotifier(failing: ["G/L0/005"])
        let item = PendingImportItem(localId: "G/L0/005", filename: "g.heic", capturedAtUnix: 1, createdAtUnix: 0)

        let queued = await notifier.importAssets([item]).queued

        XCTAssertEqual(queued, 0)
        XCTAssertTrue(engine.enqueued.isEmpty, "an asset whose staging failed is not in the upload queue")
    }

    func testImportAssetsReportsProgressOncePerItemIncludingFailuresAndTriggersFirstQueuedOnce() async {
        final class ProgressRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var _events: [(Int, Int)] = []
            private var _firstQueuedCalls = 0

            func record(done: Int, total: Int) {
                lock.lock()
                _events.append((done, total))
                lock.unlock()
            }

            func recordFirstQueued() {
                lock.lock()
                _firstQueuedCalls += 1
                lock.unlock()
            }

            var events: [(Int, Int)] {
                lock.lock()
                defer { lock.unlock() }
                return _events
            }

            var firstQueuedCalls: Int {
                lock.lock()
                defer { lock.unlock() }
                return _firstQueuedCalls
            }
        }

        let notifier = makeNotifier(failing: ["G/L0/002"])
        let recorder = ProgressRecorder()
        let items = [
            PendingImportItem(localId: "G/L0/001", filename: "1.heic", capturedAtUnix: 1, createdAtUnix: 0),
            PendingImportItem(localId: "G/L0/002", filename: "2.heic", capturedAtUnix: 2, createdAtUnix: 0),
            PendingImportItem(localId: "G/L0/003", filename: "3.heic", capturedAtUnix: 3, createdAtUnix: 0),
        ]

        let queued = await notifier.importAssets(
            items,
            progress: { done, total in recorder.record(done: done, total: total) },
            onFirstQueued: { recorder.recordFirstQueued() }
        ).queued

        XCTAssertEqual(queued, 2)
        XCTAssertEqual(recorder.events.count, 3)
        XCTAssertEqual(recorder.events.map(\.0).sorted(), [1, 2, 3])
        XCTAssertTrue(recorder.events.allSatisfy { $0.1 == 3 })
        XCTAssertEqual(recorder.firstQueuedCalls, 1)
    }

    func testImportAssetsDoesNotCallOnFirstQueuedWhenAllFail() async {
        let firstQueued = HandledCount()
        firstQueued.value = 0
        let notifier = makeNotifier(failing: ["G/L0/001", "G/L0/002"])
        let items = [
            PendingImportItem(localId: "G/L0/001", filename: "1.heic", capturedAtUnix: 1, createdAtUnix: 0),
            PendingImportItem(localId: "G/L0/002", filename: "2.heic", capturedAtUnix: 2, createdAtUnix: 0),
        ]

        let queued = await notifier.importAssets(
            items,
            onFirstQueued: { firstQueued.value += 1 }
        ).queued

        XCTAssertEqual(queued, 0)
        XCTAssertEqual(firstQueued.value, 0)
    }

    func testSkipSuppressesAndScansDoNotReofferTheAsset() {
        let notifier = makeNotifier()
        _ = notifier.stagePendingAsset(asset("A/L0/001"))

        XCTAssertTrue(run(notifier, .skip))

        XCTAssertTrue(notifier.isAssetSuppressed(identifier: "A/L0/001"))
        XCTAssertTrue(notifier.getPendingAssets().isEmpty)
        XCTAssertEqual(notifier.stagePendingAsset(asset("A/L0/001")), .suppressed,
                       "a skipped asset must not be staged again by a later scan")
        XCTAssertTrue(engine.enqueued.isEmpty)
    }

    func testActionsOnlyApplyToAssetsStagedBeforeTheNotification() {
        let notifier = makeNotifier()
        engine.clock = 100
        _ = notifier.stagePendingAsset(asset("A/L0/001"))
        engine.clock = 200
        _ = notifier.stagePendingAsset(asset("B/L0/001"))

        XCTAssertTrue(run(notifier, .skip, stagedBefore: 150))

        XCTAssertTrue(notifier.isAssetSuppressed(identifier: "A/L0/001"))
        XCTAssertFalse(notifier.isAssetSuppressed(identifier: "B/L0/001"))
        XCTAssertEqual(notifier.getPendingAssets().map(\.localId), ["B/L0/001"])
    }

    func testUnreadablePendingListLeavesEverythingAlone() {
        let notifier = makeNotifier()
        _ = notifier.stagePendingAsset(asset("A/L0/001"))
        engine.failListing = true

        XCTAssertFalse(run(notifier, .importNow))
        XCTAssertTrue(engine.enqueued.isEmpty)
    }

    func testImportAllPendingResumesAssetsLeftByAnEarlierProcess() {
        // Staged by a process that died before importing them.
        _ = engine.stagePendingImport(PendingImportItem(localId: "A/L0/001", filename: "a.heic", capturedAtUnix: 1, createdAtUnix: 1))
        let notifier = makeNotifier()

        let count = HandledCount()
        waitForRunningTime("importAllPending") { complete in
            notifier.importAllPending { queued in
                count.value = queued
                complete()
            }
        }

        XCTAssertEqual(count.value, 1)
        XCTAssertEqual(engine.enqueued.map { $0.localID }, ["A/L0/001"])
        XCTAssertTrue(notifier.getPendingAssets().isEmpty)
    }

    /// The background task waits here before draining (#613):
    /// `importAllPending`'s completion returns at once while a pass runs.
    func testWhenAutoImportIdleWaitsForTheRunningPassAndItsFollowUp() {
        _ = engine.stagePendingImport(PendingImportItem(localId: "A/L0/001", filename: "a.heic", capturedAtUnix: 1, createdAtUnix: 1))
        let stager = HeldStager()
        let notifier = AppleCameraRollImportNotifier(engine: engine, stager: stager, budget: .open(), approvals: .ephemeral(), afterImport: { _, _ in })
        let idle = HandledFlag()
        let finished = expectation(description: "auto-import idle")

        let firstStaging = expectation(description: "first pass staging")
        stager.onStage = { firstStaging.fulfill() }
        notifier.importAllPending()
        waitForRunningTime(for: [firstStaging], timeout: 15.0)

        // A second request while the first runs is folded into a follow-up
        // pass, which re-offers the asset the first one failed on.
        notifier.importAllPending()
        notifier.whenAutoImportIdle {
            idle.value = true
            finished.fulfill()
        }

        let secondStaging = expectation(description: "follow-up pass staging")
        stager.onStage = { secondStaging.fulfill() }
        stager.release()
        waitForRunningTime(for: [secondStaging], timeout: 15.0)
        XCTAssertFalse(idle.value)

        stager.release()
        waitForRunningTime(for: [finished], timeout: 15.0)
    }

    /// The scan requests the import and then waits, with nothing running
    /// yet: the waiter must not overtake the request.
    func testWhenAutoImportIdleWaitsForAPassRequestedJustBefore() {
        _ = engine.stagePendingImport(PendingImportItem(localId: "A/L0/001", filename: "a.heic", capturedAtUnix: 1, createdAtUnix: 1))
        let stager = HeldStager()
        let notifier = AppleCameraRollImportNotifier(engine: engine, stager: stager, budget: .open(), approvals: .ephemeral(), afterImport: { _, _ in })
        let idle = HandledFlag()
        let finished = expectation(description: "auto-import idle")
        let staging = expectation(description: "pass staging")
        stager.onStage = { staging.fulfill() }

        notifier.importAllPending()
        notifier.whenAutoImportIdle {
            idle.value = true
            finished.fulfill()
        }

        waitForRunningTime(for: [staging], timeout: 15.0)
        XCTAssertFalse(idle.value)
        stager.release()
        waitForRunningTime(for: [finished], timeout: 15.0)
    }

    func testStillPairPlanSelectionUsesUniformTypeNotOrder() {
        let dng = UTType.rawImage.identifier
        let jpg = UTType.jpeg.identifier
        let heic = UTType.heic.identifier
        let mov = UTType.quickTimeMovie.identifier

        let rawFirst = AssetResourcePlan.stillPairPlan(of: [
            .init(type: .photo, uniformTypeIdentifier: dng),
            .init(type: .alternatePhoto, uniformTypeIdentifier: jpg),
        ])
        XCTAssertEqual(rawFirst, .init(primaryIndex: 0, alternateIndex: 1, alternateIsRaw: false, shouldLinkAsProRawPair: true))

        let jpegFirst = AssetResourcePlan.stillPairPlan(of: [
            .init(type: .photo, uniformTypeIdentifier: jpg),
            .init(type: .alternatePhoto, uniformTypeIdentifier: dng),
        ])
        XCTAssertEqual(jpegFirst, .init(primaryIndex: 0, alternateIndex: 1, alternateIsRaw: true, shouldLinkAsProRawPair: true))

        let altTypeRawFirst = AssetResourcePlan.stillPairPlan(of: [
            .init(type: .alternatePhoto, uniformTypeIdentifier: dng),
            .init(type: .photo, uniformTypeIdentifier: heic),
        ])
        XCTAssertEqual(altTypeRawFirst, .init(primaryIndex: 0, alternateIndex: 1, alternateIsRaw: false, shouldLinkAsProRawPair: true))

        let altTypeHeicFirst = AssetResourcePlan.stillPairPlan(of: [
            .init(type: .alternatePhoto, uniformTypeIdentifier: heic),
            .init(type: .photo, uniformTypeIdentifier: dng),
        ])
        XCTAssertEqual(altTypeHeicFirst, .init(primaryIndex: 0, alternateIndex: 1, alternateIsRaw: true, shouldLinkAsProRawPair: true))

        let proRawOnly = AssetResourcePlan.stillPairPlan(of: [
            .init(type: .photo, uniformTypeIdentifier: dng),
        ])
        XCTAssertEqual(proRawOnly, .init(primaryIndex: 0, alternateIndex: nil, alternateIsRaw: false, shouldLinkAsProRawPair: false))

        let livePhoto = AssetResourcePlan.stillPairPlan(of: [
            .init(type: .photo, uniformTypeIdentifier: heic),
            .init(type: .pairedVideo, uniformTypeIdentifier: mov),
        ])
        XCTAssertEqual(livePhoto, .init(primaryIndex: 0, alternateIndex: nil, alternateIsRaw: false, shouldLinkAsProRawPair: false))

        XCTAssertNil(AssetResourcePlan.stillPairPlan(of: []))
    }

    func testRawJpegAssetQueuesBothAndLinksRawAsParentRegardlessOfOrder() {
        let links = LinkRecorder()
        let stager = FakeAssetStager(alternatePhotos: [
            "R/L0/001": (filename: "IMG_0001.JPG", alternateIsRaw: false, shouldLinkAsProRawPair: true),
            "J/L0/002": (filename: "IMG_0002.DNG", alternateIsRaw: true, shouldLinkAsProRawPair: true),
        ])
        let notifier = AppleCameraRollImportNotifier(
            engine: engine,
            stager: stager,
            budget: .open(),
            approvals: .ephemeral(),
            afterImport: { _, _ in },
            linkAlternatePhoto: { parent, child, parentName, childName in
                links.record("\(parent) -> \(child) (\(parentName), \(childName))")
            }
        )
        _ = engine.stagePendingImport(PendingImportItem(localId: "R/L0/001", filename: "IMG_0001.DNG", capturedAtUnix: 1, createdAtUnix: 0))
        _ = engine.stagePendingImport(PendingImportItem(localId: "J/L0/002", filename: "IMG_0002.JPG", capturedAtUnix: 2, createdAtUnix: 0))

        XCTAssertTrue(run(notifier, .importNow))

        let alt1 = AppleCameraRollImportNotifier.alternatePhotoLocalID(stillLocalID: "R/L0/001")
        let alt2 = AppleCameraRollImportNotifier.alternatePhotoLocalID(stillLocalID: "J/L0/002")
        XCTAssertEqual(alt1, "R/L0/001/alternatePhoto")
        XCTAssertEqual(Set(engine.enqueued.map(\.localID)), ["R/L0/001", alt1, "J/L0/002", alt2])
        XCTAssertEqual(Set(engine.enqueued.map(\.localPath)).count, 4, "each resource needs a distinct staged path")
        XCTAssertEqual(Set(links.entries), [
            "R/L0/001 -> R/L0/001/alternatePhoto (IMG_0001.DNG, IMG_0001.JPG)",
            "J/L0/002/alternatePhoto -> J/L0/002 (IMG_0002.DNG, IMG_0002.JPG)",
        ])
        XCTAssertTrue(notifier.getPendingAssets().isEmpty)
    }

    func testFailedSecondStillKeepsPendingRowAndRetryQueuesOnlyMissingOne() {
        let links = LinkRecorder()
        _ = engine.stagePendingImport(PendingImportItem(localId: "R/L0/001", filename: "IMG_0001.DNG", capturedAtUnix: 1, createdAtUnix: 0))
        let failing = AppleCameraRollImportNotifier(
            engine: engine,
            stager: FakeAssetStager(
                alternatePhotos: ["R/L0/001": (filename: "IMG_0001.JPG", alternateIsRaw: false, shouldLinkAsProRawPair: true)],
                failingAlternates: ["R/L0/001"]
            ),
            budget: .open(),
            approvals: .ephemeral(),
            afterImport: { _, _ in },
            linkAlternatePhoto: { parent, child, _, _ in links.record("\(parent) -> \(child)") }
        )

        XCTAssertTrue(run(failing, .importNow))
        XCTAssertEqual(engine.enqueued.map(\.localID), ["R/L0/001"])
        XCTAssertEqual(engine.listPendingImports()?.map(\.localId), ["R/L0/001"])
        XCTAssertTrue(links.entries.isEmpty)

        let working = AppleCameraRollImportNotifier(
            engine: engine,
            stager: FakeAssetStager(
                alternatePhotos: ["R/L0/001": (filename: "IMG_0001.JPG", alternateIsRaw: false, shouldLinkAsProRawPair: true)]
            ),
            budget: .open(),
            approvals: .ephemeral(),
            afterImport: { _, _ in },
            linkAlternatePhoto: { parent, child, _, _ in links.record("\(parent) -> \(child)") }
        )
        XCTAssertTrue(run(working, .importNow))
        XCTAssertEqual(engine.enqueued.map(\.localID), ["R/L0/001", "R/L0/001/alternatePhoto"])
        XCTAssertEqual(links.entries, ["R/L0/001 -> R/L0/001/alternatePhoto"])
        XCTAssertTrue(working.getPendingAssets().isEmpty)
    }

    func testProRawOnlyAssetQueuesOneUploadAndNoPairLink() {
        let links = LinkRecorder()
        let notifier = AppleCameraRollImportNotifier(
            engine: engine,
            stager: FakeAssetStager(),
            budget: .open(),
            approvals: .ephemeral(),
            afterImport: { _, _ in },
            linkAlternatePhoto: { parent, child, _, _ in links.record("\(parent) -> \(child)") }
        )
        _ = engine.stagePendingImport(PendingImportItem(localId: "P/L0/001", filename: "IMG_0001.DNG", capturedAtUnix: 1, createdAtUnix: 0))

        XCTAssertTrue(run(notifier, .importNow))
        XCTAssertEqual(engine.enqueued.map(\.localID), ["P/L0/001"])
        XCTAssertTrue(links.entries.isEmpty)
        XCTAssertTrue(notifier.getPendingAssets().isEmpty)
    }

    func testRemovingUploadedRawJpegAssetQueuesDeletesForBothIDs() {
        let notifier = makeNotifier()
        _ = engine.enqueueStagedMedia(localPath: "/staged/raw.dng", filename: "IMG_0001.DNG", capturedAtUnix: 1, localID: "R/L0/001")
        _ = engine.enqueueStagedMedia(localPath: "/staged/jpg.jpg", filename: "IMG_0001.JPG", capturedAtUnix: 1, localID: "R/L0/001/alternatePhoto")

        let observer = PhotoKitObserver(notifier: notifier)
        var deletedIDs = [String]()
        observer.processRemovals(["R/L0/001"]) { deletedIDs.append($0) }

        XCTAssertEqual(deletedIDs, ["R/L0/001", "R/L0/001/alternatePhoto"])
    }

    func testSingleAssetHoldingBothIsExcludedFromCrossAssetPairCandidates() {
        let combined = DiscoveredAsset(
            localIdentifier: "C/L0/001",
            filename: "IMG_0001.DNG",
            creationDateUnix: 100,
            isRaw: true,
            hasAlternatePhoto: true
        )
        let standaloneRaw = DiscoveredAsset(
            localIdentifier: "R/L0/002",
            filename: "IMG_0002.DNG",
            creationDateUnix: 101,
            isRaw: true
        )
        let standaloneJpeg = DiscoveredAsset(
            localIdentifier: "J/L0/003",
            filename: "IMG_0001.JPG",
            creationDateUnix: 100,
            isRaw: false
        )

        let (raws, jpegs) = PhotoKitObserver.crossAssetProRawCandidates(from: [combined, standaloneRaw, standaloneJpeg])
        XCTAssertEqual(raws.map(\.localIdentifier), ["R/L0/002"])
        XCTAssertEqual(jpegs.map(\.localIdentifier), ["J/L0/003"])
    }

    func testProcessRemovalsUsesBulkStatusMapWithoutEngineQueries() {
        let notifier = makeNotifier()
        // Intentionally do not enqueue into engine; the bulk map alone should
        // decide which companion deletes are emitted.
        let observer = PhotoKitObserver(notifier: notifier)
        let bulk: [String: String] = [
            "R/L0/001": "COMPLETED",
            "R/L0/001/alternatePhoto": "PENDING",
            "L/L0/002": "COMPLETED",
            "L/L0/002/pairedVideo": "COMPLETED"
        ]
        var deletedIDs = [String]()
        observer.processRemovals(["R/L0/001", "L/L0/002", "U/L0/003"], statuses: bulk) {
            deletedIDs.append($0)
        }

        XCTAssertEqual(deletedIDs, [
            "R/L0/001", "R/L0/001/alternatePhoto",
            "L/L0/002", "L/L0/002/pairedVideo",
            "U/L0/003"
        ])
    }

    func testCombinedBackupStatusRequiresBothHalvesForRawJpeg() {
        XCTAssertEqual(GalleryViewModel.combinedBackupStatus(primary: "COMPLETED", alternate: "COMPLETED"), "COMPLETED")
        XCTAssertEqual(GalleryViewModel.combinedBackupStatus(primary: "OFFLOADED", alternate: "OFFLOADED"), "OFFLOADED")
        XCTAssertEqual(GalleryViewModel.combinedBackupStatus(primary: "COMPLETED", alternate: "OFFLOADED"), "COMPLETED")
        XCTAssertEqual(GalleryViewModel.combinedBackupStatus(primary: "COMPLETED", alternate: "PENDING"), "PENDING")
        XCTAssertEqual(GalleryViewModel.combinedBackupStatus(primary: "COMPLETED", alternate: "IN_PROGRESS"), "IN_PROGRESS")
        XCTAssertEqual(GalleryViewModel.combinedBackupStatus(primary: "COMPLETED", alternate: "FAILED"), "FAILED")
        XCTAssertEqual(GalleryViewModel.combinedBackupStatus(primary: "COMPLETED", alternate: "NOT_ENQUEUED"), "NOT_ENQUEUED")
        XCTAssertEqual(GalleryViewModel.combinedBackupStatus(primary: "PENDING", alternate: "NOT_ENQUEUED"), "PENDING")
    }

    func testEditIndexAndFilenameSelection() {
        XCTAssertEqual(AssetResourcePlan.editIndex(of: [.photo, .adjustmentData, .fullSizePhoto]), 2)
        XCTAssertEqual(AssetResourcePlan.editIndex(of: [.video, .adjustmentData, .fullSizeVideo]), 2)
        XCTAssertNil(AssetResourcePlan.editIndex(of: [.photo, .fullSizeVideo]))
        XCTAssertNil(AssetResourcePlan.editIndex(of: [.photo, .adjustmentData]))

        XCTAssertEqual(
            AssetResourcePlan.editFilename(originalFilename: "IMG_0001.HEIC", renditionFilename: "FullSizeRender.jpg"),
            "IMG_0001_edit.jpg"
        )
        XCTAssertEqual(
            AssetResourcePlan.editFilename(originalFilename: "IMG_0002.MOV", renditionFilename: "FullSizeRender.mov"),
            "IMG_0002_edit.mov"
        )
    }

    func testEditedAssetQueuesOriginalAndEditAndLinksThemOnce() {
        let links = LinkRecorder()
        let stager = FakeAssetStager(editedAssets: [
            "E/L0/001": "FullSizeRender.jpg",
            "V/L0/002": "FullSizeRender.mov",
        ])
        let notifier = AppleCameraRollImportNotifier(
            engine: engine,
            stager: stager,
            budget: .open(),
            approvals: .ephemeral(),
            afterImport: { _, _ in },
            linkEdit: { parent, child, parentName, childName in
                links.record("\(parent) -> \(child) (\(parentName), \(childName))")
            }
        )
        _ = engine.stagePendingImport(PendingImportItem(localId: "E/L0/001", filename: "IMG_0001.HEIC", capturedAtUnix: 1, createdAtUnix: 0))
        _ = engine.stagePendingImport(PendingImportItem(localId: "V/L0/002", filename: "IMG_0002.MOV", capturedAtUnix: 2, createdAtUnix: 0))

        XCTAssertTrue(run(notifier, .importNow))

        let edit1 = AppleCameraRollImportNotifier.editLocalID(stillLocalID: "E/L0/001")
        let edit2 = AppleCameraRollImportNotifier.editLocalID(stillLocalID: "V/L0/002")
        XCTAssertEqual(edit1, "E/L0/001/edit")
        XCTAssertEqual(edit2, "V/L0/002/edit")
        XCTAssertEqual(Set(engine.enqueued.map(\.localID)), ["E/L0/001", edit1, "V/L0/002", edit2])
        XCTAssertEqual(engine.enqueuedFilenames[edit1], "IMG_0001_edit.jpg")
        XCTAssertEqual(engine.enqueuedFilenames[edit2], "IMG_0002_edit.mov")
        XCTAssertEqual(Set(engine.enqueued.map(\.localPath)).count, 4)
        XCTAssertEqual(links.entries.count, 2)
        XCTAssertEqual(Set(links.entries), [
            "E/L0/001 -> E/L0/001/edit (IMG_0001.HEIC, IMG_0001_edit.jpg)",
            "V/L0/002 -> V/L0/002/edit (IMG_0002.MOV, IMG_0002_edit.mov)",
        ])
        XCTAssertTrue(notifier.getPendingAssets().isEmpty)
    }

    func testFailedEditKeepsPendingRowAndRetryQueuesOnlyEdit() {
        let links = LinkRecorder()
        _ = engine.stagePendingImport(PendingImportItem(localId: "E/L0/001", filename: "IMG_0001.HEIC", capturedAtUnix: 1, createdAtUnix: 0))
        let failing = AppleCameraRollImportNotifier(
            engine: engine,
            stager: FakeAssetStager(
                editedAssets: ["E/L0/001": "FullSizeRender.jpg"],
                failingEdits: ["E/L0/001"]
            ),
            budget: .open(),
            approvals: .ephemeral(),
            afterImport: { _, _ in },
            linkEdit: { parent, child, _, _ in links.record("\(parent) -> \(child)") }
        )

        XCTAssertTrue(run(failing, .importNow))
        XCTAssertEqual(engine.enqueued.map(\.localID), ["E/L0/001"])
        XCTAssertEqual(engine.listPendingImports()?.map(\.localId), ["E/L0/001"])
        XCTAssertTrue(links.entries.isEmpty)

        let working = AppleCameraRollImportNotifier(
            engine: engine,
            stager: FakeAssetStager(editedAssets: ["E/L0/001": "FullSizeRender.jpg"]),
            budget: .open(),
            approvals: .ephemeral(),
            afterImport: { _, _ in },
            linkEdit: { parent, child, _, _ in links.record("\(parent) -> \(child)") }
        )
        XCTAssertTrue(run(working, .importNow))
        XCTAssertEqual(engine.enqueued.map(\.localID), ["E/L0/001", "E/L0/001/edit"])
        XCTAssertEqual(links.entries, ["E/L0/001 -> E/L0/001/edit"])
        XCTAssertTrue(working.getPendingAssets().isEmpty)
    }

    func testAlreadyQueuedEditStillEmitsLinkAndClearsPendingRow() {
        let links = LinkRecorder()
        _ = engine.stagePendingImport(PendingImportItem(localId: "E/L0/001", filename: "IMG_0001.HEIC", capturedAtUnix: 1, createdAtUnix: 0))
        _ = engine.enqueueStagedMedia(localPath: "/staged/orig.heic", filename: "IMG_0001.HEIC", capturedAtUnix: 1, localID: "E/L0/001")
        _ = engine.enqueueStagedMedia(localPath: "/staged/edit.jpg", filename: "IMG_0001_edit.jpg", capturedAtUnix: 1, localID: "E/L0/001/edit")

        let notifier = AppleCameraRollImportNotifier(
            engine: engine,
            stager: FakeAssetStager(editedAssets: ["E/L0/001": "FullSizeRender.jpg"]),
            budget: .open(),
            approvals: .ephemeral(),
            afterImport: { _, _ in },
            linkEdit: { parent, child, _, _ in links.record("\(parent) -> \(child)") }
        )

        XCTAssertTrue(run(notifier, .importNow))
        XCTAssertEqual(links.entries, ["E/L0/001 -> E/L0/001/edit"])
        XCTAssertTrue(notifier.getPendingAssets().isEmpty)
    }

    func testGalleryEffectiveBackupStatusFoldsEditAndAlternatePhoto() {
        XCTAssertEqual(
            GalleryViewModel.effectiveBackupStatus(
                id: "E/L0/001",
                hasPairedVideo: false,
                hasAlternatePhoto: false,
                hasEdit: true,
                primaryStatus: "COMPLETED",
                allStatuses: ["E/L0/001": "COMPLETED", "E/L0/001/edit": "PENDING"]
            ),
            "PENDING"
        )
        XCTAssertEqual(
            GalleryViewModel.effectiveBackupStatus(
                id: "E/L0/001",
                hasPairedVideo: false,
                hasAlternatePhoto: false,
                hasEdit: true,
                primaryStatus: "COMPLETED",
                allStatuses: ["E/L0/001": "COMPLETED", "E/L0/001/edit": "FAILED"]
            ),
            "FAILED"
        )
        XCTAssertEqual(
            GalleryViewModel.effectiveBackupStatus(
                id: "E/L0/001",
                hasPairedVideo: false,
                hasAlternatePhoto: true,
                hasEdit: true,
                primaryStatus: "OFFLOADED",
                allStatuses: [
                    "E/L0/001": "OFFLOADED",
                    "E/L0/001/alternatePhoto": "COMPLETED",
                    "E/L0/001/edit": "OFFLOADED",
                ]
            ),
            "COMPLETED"
        )
    }

    func testRemovingUploadedEditedAssetQueuesDeletesForBothIDs() {
        let notifier = makeNotifier()
        _ = engine.enqueueStagedMedia(localPath: "/staged/orig.heic", filename: "IMG_0001.HEIC", capturedAtUnix: 1, localID: "E/L0/001")
        _ = engine.enqueueStagedMedia(localPath: "/staged/edit.jpg", filename: "IMG_0001_edit.jpg", capturedAtUnix: 1, localID: "E/L0/001/edit")

        let observer = PhotoKitObserver(notifier: notifier)
        var deletedIDs = [String]()
        observer.processRemovals(["E/L0/001"]) { deletedIDs.append($0) }

        XCTAssertEqual(deletedIDs, ["E/L0/001", "E/L0/001/edit"])
    }
}

/// Collects afterImport callbacks. A separate Sendable box, because the
/// callback is @Sendable and the XCTestCase itself is not.
private final class AfterImportRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(AppleCameraRollImportNotifier.Action, Int)] = []

    func record(_ action: AppleCameraRollImportNotifier.Action, _ queued: Int) {
        lock.lock()
        _calls.append((action, queued))
        lock.unlock()
    }

    var calls: [(AppleCameraRollImportNotifier.Action, Int)] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }
}

/// Stages asynchronously with a short delay and records how many stagings
/// were in flight at once.
private final class ConcurrencyProbeStager: AssetStager, @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = 0
    private var _maxInFlight = 0

    var maxInFlight: Int {
        lock.lock()
        defer { lock.unlock() }
        return _maxInFlight
    }

    func stage(localIdentifier: String, filename: String, completion: @escaping @Sendable (String?) -> Void) {
        lock.lock()
        inFlight += 1
        _maxInFlight = max(_maxInFlight, inFlight)
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) {
            self.lock.lock()
            self.inFlight -= 1
            self.lock.unlock()
            completion("/staged/\(localIdentifier.replacingOccurrences(of: "/", with: "_"))")
        }
    }
}

/// Holds each staging call until `release`, which then fails it.
private final class HeldStager: AssetStager, @unchecked Sendable {
    private let lock = NSLock()
    private var held: (@Sendable (String?) -> Void)?
    private var _onStage: (() -> Void)?

    var onStage: (() -> Void)? {
        get { lock.withLock { _onStage } }
        set { lock.withLock { _onStage = newValue } }
    }

    func stage(localIdentifier: String, filename: String, completion: @escaping @Sendable (String?) -> Void) {
        lock.withLock { held = completion }
        onStage?()
    }

    func release() {
        let completion = lock.withLock {
            defer { held = nil }
            return held
        }
        completion?(nil)
    }
}

private final class LinkRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _entries = [String]()

    func record(_ entry: String) {
        lock.lock()
        _entries.append(entry)
        lock.unlock()
    }

    var entries: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _entries
    }
}

private final class HandledFlag: @unchecked Sendable {
    var value = false
}

private final class HandledCount: @unchecked Sendable {
    var value = -1
}

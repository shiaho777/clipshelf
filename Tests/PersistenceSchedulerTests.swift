import XCTest
@testable import ClipShelf

final class PersistenceSchedulerTests: XCTestCase {
    func testExportBarrierFlushesOnlyTheLatestPendingValueOnce() {
        var writes = [Int]()
        let scheduler = PersistenceScheduler<Int>(debounce: 60) { writes.append($0) }
        scheduler.schedule(1)
        scheduler.schedule(2)
        scheduler.flushPending()
        scheduler.flushPending()
        XCTAssertFalse(scheduler.hasPending)
        XCTAssertEqual(writes, [2])
    }


    private final class Snapshot {}

    func testReplacingAndCancellingReleaseSnapshotsImmediately() {
        let scheduler = PersistenceScheduler<Snapshot>(debounce: 60) { _ in XCTFail() }
        var first: Snapshot? = Snapshot()
        var second: Snapshot? = Snapshot()
        weak var previous = first
        weak var next = second
        scheduler.schedule(first!)
        first = nil
        XCTAssertNotNil(previous)
        scheduler.schedule(second!)
        second = nil
        XCTAssertNil(previous)
        XCTAssertNotNil(next)
        scheduler.cancel()
        XCTAssertNil(next)
    }

    func testCompletedWorkReleasesSnapshot() {
        let queue = DispatchQueue(label: "test.release")
        let saved = expectation(description: "persisted")
        let scheduler = PersistenceScheduler<Snapshot>(queue: queue, debounce: 0) { _ in saved.fulfill() }
        var snapshot: Snapshot? = Snapshot()
        weak var reference = snapshot
        scheduler.schedule(snapshot!)
        snapshot = nil
        wait(for: [saved], timeout: 1)
        queue.sync {}
        XCTAssertNil(reference)
        XCTAssertFalse(scheduler.hasPending)
    }

    func testScheduleFiresAfterDebounce() {
        let exp = expectation(description: "persist called")
        var persistedValue: Int?
        let scheduler = PersistenceScheduler<Int>(
            queue: DispatchQueue(label: "test.persist"),
            debounce: 0.1
        ) { value in
            persistedValue = value
            exp.fulfill()
        }
        scheduler.schedule(42)
        wait(for: [exp], timeout: 1.0)
        XCTAssertEqual(persistedValue, 42)
    }

    func testScheduleCancelsPrevious() {
        let exp = expectation(description: "persist called once")
        var callCount = 0
        var lastValue: String?
        let scheduler = PersistenceScheduler<String>(
            queue: DispatchQueue(label: "test.persist"),
            debounce: 0.15
        ) { value in
            callCount += 1
            lastValue = value
            exp.fulfill()
        }
        scheduler.schedule("first")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            scheduler.schedule("second")
        }
        wait(for: [exp], timeout: 1.0)
        let noExtra = expectation(description: "no extra call")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { noExtra.fulfill() }
        wait(for: [noExtra], timeout: 1.0)
        XCTAssertEqual(callCount, 1, "Only the last scheduled value should persist")
        XCTAssertEqual(lastValue, "second")
    }

    func testFlushExecutesImmediately() {
        var persistedValue: Int?
        let scheduler = PersistenceScheduler<Int>(
            queue: DispatchQueue(label: "test.persist"),
            debounce: 10.0
        ) { value in
            persistedValue = value
        }
        scheduler.flush(99)
        XCTAssertEqual(persistedValue, 99)
    }

    func testCancelPreventsPersist() {
        var called = false
        let scheduler = PersistenceScheduler<Int>(
            queue: DispatchQueue(label: "test.persist"),
            debounce: 0.1
        ) { _ in
            called = true
        }
        scheduler.schedule(1)
        scheduler.cancel()
        let exp = expectation(description: "wait for debounce to pass")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exp.fulfill() }
        wait(for: [exp], timeout: 1.0)
        XCTAssertFalse(called, "Persist should not be called after cancel")
    }

    func testHasPending() {
        let scheduler = PersistenceScheduler<Int>(
            queue: DispatchQueue(label: "test.persist"),
            debounce: 5.0
        ) { _ in }
        XCTAssertFalse(scheduler.hasPending)
        scheduler.schedule(1)
        XCTAssertTrue(scheduler.hasPending)
        scheduler.cancel()
        XCTAssertFalse(scheduler.hasPending)
    }

    func testHasPendingAfterFlush() {
        let scheduler = PersistenceScheduler<Int>(
            queue: DispatchQueue(label: "test.persist"),
            debounce: 5.0
        ) { _ in }
        scheduler.schedule(1)
        XCTAssertTrue(scheduler.hasPending)
        scheduler.flush(1)
        XCTAssertFalse(scheduler.hasPending)
    }
}

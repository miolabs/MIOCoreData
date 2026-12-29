//
//  RemoteContextMergeTests.swift
//  MIOCoreDataTests
//
//  registeredObject(for:), object(with:) and
//  mergeChanges(fromRemoteContextSave:into:) in CoreDataSwift.
//
//  The same scenarios, with the same names and assertions, run against real
//  Apple Core Data in AppleRemoteContextMergeTests: that file is the
//  reference, this one must agree with it. The store's rows are changed
//  underneath the context, the way a remote store's rows change when the
//  server answers.
//
//  One difference in the set-up only: Apple's context holds its objects
//  weakly, CoreDataSwift's keeps them by default (retainsRegisteredObjects),
//  so these tests need not hold the objects themselves.
//

#if !APPLE_CORE_DATA

import XCTest
import Foundation
import MIOCore
@testable import CoreDataSwift

// MARK: - Runtime classes

class CDRemoteMergeItem: CoreDataSwift.NSManagedObject {}

// MARK: - Store

/// Rows live in a dictionary the test edits directly, to stand for a change
/// made by someone else.
final class CDRemoteMergeRowStore: CoreDataSwift.NSIncrementalStore
{
    static let storeType = "CDRemoteMergeRowStore"

    struct Row {
        var values: [String: Any]
        var version: UInt64
    }

    nonisolated(unsafe) var rows: [String: Row] = [:]
    nonisolated(unsafe) var valueRequests = 0
    nonisolated(unsafe) var saveRequests = 0
    nonisolated(unsafe) var savedDeletes: [String] = []

    override func loadMetadata() throws {
        self.metadata = [CoreDataSwift.NSStoreUUIDKey: UUID().uuidString, CoreDataSwift.NSStoreTypeKey: CDRemoteMergeRowStore.storeType]
    }

    func objectID(forKey key: String) -> CoreDataSwift.NSManagedObjectID {
        let entity = persistentStoreCoordinator!.managedObjectModel.entitiesByName["CDRemoteMergeItem"]!
        return newObjectID(for: entity, referenceObject: key)
    }

    override func execute(_ request: CoreDataSwift.NSPersistentStoreRequest, with context: CoreDataSwift.NSManagedObjectContext?) throws -> Any {
        if let save = request as? CoreDataSwift.NSSaveChangesRequest {
            saveRequests += 1
            for object in save.deletedObjects ?? [] {
                savedDeletes.append(referenceObject(for: object.objectID) as! String)
            }
            return []
        }

        return rows.keys.sorted().map { context!.object(with: objectID(forKey: $0)) }
    }

    override func newValuesForObject(with objectID: CoreDataSwift.NSManagedObjectID, with context: CoreDataSwift.NSManagedObjectContext) throws -> CoreDataSwift.NSIncrementalStoreNode {
        valueRequests += 1
        let key = referenceObject(for: objectID) as! String
        guard let row = rows[key] else { throw CDRemoteMergeStoreError.noRow(key) }
        return CoreDataSwift.NSIncrementalStoreNode(objectID: objectID, withValues: row.values, version: row.version)
    }
}

enum CDRemoteMergeStoreError: Error { case noRow(String) }

// MARK: - Test model

private let remoteMergeModelXML = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<model type="com.apple.IDECoreDataModeler.DataModel" documentVersion="1.0">
    <entity name="CDRemoteMergeItem" representedClassName="CDRemoteMergeItem" syncable="YES">
        <attribute name="key" attributeType="String" optional="YES"/>
        <attribute name="name" attributeType="String" optional="YES"/>
        <attribute name="counter" attributeType="Integer 32" optional="YES"/>
    </entity>
</model>
"""

private let registerRemoteMergeRuntimeClasses: Void = {
    _MIOCoreRegisterClass(type: CDRemoteMergeItem.self, forKey: "CDRemoteMergeItem")
    CoreDataSwift.NSPersistentStoreCoordinator.registerStoreClass(CDRemoteMergeRowStore.self, forStoreType: CDRemoteMergeRowStore.storeType)
}()

private func remoteMergeModel() -> CoreDataSwift.NSManagedObjectModel {
    _ = registerRemoteMergeRuntimeClasses
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("CDRemoteMergeModel-\(ProcessInfo.processInfo.processIdentifier).xml")
    if FileManager.default.fileExists(atPath: url.path) == false {
        try! remoteMergeModelXML.data(using: .utf8)!.write(to: url)
    }
    return CoreDataSwift.NSManagedObjectModel(contentsOf: url)!
}

// MARK: - Tests

final class RemoteContextMergeTests: XCTestCase
{
    typealias Context = CoreDataSwift.NSManagedObjectContext
    typealias ManagedObject = CoreDataSwift.NSManagedObject
    typealias ObjectID = CoreDataSwift.NSManagedObjectID

    var container: CoreDataSwift.NSPersistentContainer!
    var store: CDRemoteMergeRowStore!
    var context: Context!

    override func setUp() {
        super.setUp()

        container = CoreDataSwift.NSPersistentContainer(name: "CDRemoteMergeTest", managedObjectModel: remoteMergeModel())
        let description = CoreDataSwift.NSPersistentStoreDescription()
        description.type = CDRemoteMergeRowStore.storeType
        container.persistentStoreDescriptions = [description]
        container.loadPersistentStores { _, error in
            if let error = error { fatalError("Store failed to load: \(error)") }
        }
        store = (container.persistentStoreCoordinator.persistentStores[0] as! CDRemoteMergeRowStore)
        context = newContext()

        store.rows["a"] = .init(values: ["key": "a", "name": "first", "counter": Int32(1)], version: 1)
        store.rows["b"] = .init(values: ["key": "b", "name": "second", "counter": Int32(2)], version: 1)
    }

    override func tearDown() {
        context = nil
        store = nil
        container = nil
        super.tearDown()
    }

    private func newContext() -> Context {
        let context = Context(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = container.persistentStoreCoordinator
        return context
    }

    /// Reads the row into the object.
    private func load(_ id: ObjectID, in context: Context) -> ManagedObject {
        let object = context.object(with: id)
        _ = object.value(forKey: "name")
        return object
    }

    /// What the context reported in its change notification.
    final class Reported: @unchecked Sendable {
        var objects: [String: [ManagedObject]] = [:]
        var notifications = 0
    }

    /// Merges and returns what the context reported while doing it.
    @discardableResult
    private func merge(_ changes: [String: [ObjectID]]) -> Reported {
        let reported = Reported()
        // By its raw name: on macOS Foundation sees Apple's Core Data constant
        // of the same Swift name next to CoreDataSwift's
        let name = Notification.Name("NSObjectsChangedInManagingContextNotification")
        let token = NotificationCenter.default.addObserver(forName: name, object: context, queue: nil) { note in
            reported.notifications += 1
            for key in [CoreDataSwift.NSInsertedObjectsKey, CoreDataSwift.NSRefreshedObjectsKey, CoreDataSwift.NSDeletedObjectsKey] {
                if let objects = note.userInfo?[key] as? Set<ManagedObject> { reported.objects[key, default: []] += Array(objects) }
            }
        }
        Context.mergeChanges(fromRemoteContextSave: changes, into: [context])
        NotificationCenter.default.removeObserver(token)
        return reported
    }

    // MARK: registeredObject(for:) and object(with:)

    func testRegisteredObjectIsNilUntilTheObjectIsInTheContext() {
        let id = store.objectID(forKey: "a")
        context.performAndWait {
            XCTAssertNil(context.registeredObject(for: id))

            let object = context.object(with: id)
            XCTAssertTrue(context.registeredObject(for: id) === object)
        }
    }

    func testObjectWithIDReturnsAFaultWithoutAskingTheStore() {
        let id = store.objectID(forKey: "a")
        context.performAndWait {
            let object = context.object(with: id)

            XCTAssertTrue(object.isFault)
            XCTAssertEqual(store.valueRequests, 0)
            XCTAssertTrue(object.objectID == id)
            XCTAssertTrue(object.managedObjectContext === context)

            XCTAssertEqual(object.value(forKey: "name") as? String, "first")
            XCTAssertEqual(store.valueRequests, 1)
        }
    }

    func testObjectWithIDReturnsTheSameObjectEveryTime() {
        let id = store.objectID(forKey: "a")
        context.performAndWait {
            XCTAssertTrue(context.object(with: id) === context.object(with: id))
        }
    }

    func testObjectWithIDReturnsAnObjectEvenWithoutARow() {
        let id = store.objectID(forKey: "missing")
        context.performAndWait {
            let object = context.object(with: id)
            XCTAssertTrue(object.isFault)
            XCTAssertTrue(context.registeredObject(for: id) === object)
        }
    }

    /// CoreDataSwift only: with retainsRegisteredObjects off the context
    /// holds its objects weakly, as Apple's always does.
    func testRegisteredObjectIsNilOnceAWeaklyHeldObjectIsReleased() {
        let id = store.objectID(forKey: "a")
        context.retainsRegisteredObjects = false
        context.performAndWait {
            autoreleasepool { _ = context.object(with: id) }
            XCTAssertNil(context.registeredObject(for: id))
        }
    }

    // MARK: mergeChanges — updated

    func testMergeUpdatedReloadsARegisteredObject() {
        let id = store.objectID(forKey: "a")
        context.performAndWait {
            let object = load(id, in: context)
            XCTAssertEqual(object.value(forKey: "name") as? String, "first")

            store.rows["a"] = .init(values: ["key": "a", "name": "changed", "counter": Int32(10)], version: 2)
            // Not merged yet: the object keeps what it read
            XCTAssertEqual(object.value(forKey: "name") as? String, "first")
        }

        let reported = merge([CoreDataSwift.NSUpdatedObjectsKey: [id]])

        context.performAndWait {
            let object = context.registeredObject(for: id)!
            XCTAssertEqual(object.value(forKey: "name") as? String, "changed")
            XCTAssertEqual(object.value(forKey: "counter") as? Int32, 10)
            XCTAssertFalse(object.hasChanges)
            XCTAssertFalse(context.hasChanges)

            XCTAssertEqual(reported.objects[CoreDataSwift.NSRefreshedObjectsKey]?.count, 1)
            XCTAssertTrue(reported.objects[CoreDataSwift.NSRefreshedObjectsKey]?.first === object)
            XCTAssertNil(reported.objects[CoreDataSwift.NSInsertedObjectsKey])
            XCTAssertNil(reported.objects[CoreDataSwift.NSDeletedObjectsKey])
        }
    }

    func testMergeUpdatedKeepsPendingChanges() {
        let id = store.objectID(forKey: "a")
        context.performAndWait {
            let object = load(id, in: context)
            object.setValue(Int32(99), forKey: "counter")

            store.rows["a"] = .init(values: ["key": "a", "name": "changed", "counter": Int32(10)], version: 2)
        }

        merge([CoreDataSwift.NSUpdatedObjectsKey: [id]])

        context.performAndWait {
            let object = context.registeredObject(for: id)!
            XCTAssertEqual(object.value(forKey: "counter") as? Int32, 99)
            XCTAssertEqual(object.value(forKey: "name") as? String, "changed")
            XCTAssertTrue(object.isUpdated)
            XCTAssertTrue(context.updatedObjects.contains(object))
        }
    }

    func testMergeUpdatedLeavesAnObjectThatIsNotRegisteredOut() {
        let id = store.objectID(forKey: "a")

        let reported = merge([CoreDataSwift.NSUpdatedObjectsKey: [id]])

        context.performAndWait {
            XCTAssertNil(context.registeredObject(for: id))
            XCTAssertEqual(store.valueRequests, 0)
            XCTAssertEqual(reported.notifications, 0)
        }
    }

    func testMergeUpdatedLeavesOtherObjectsAlone() {
        let a = store.objectID(forKey: "a")
        let b = store.objectID(forKey: "b")
        context.performAndWait {
            _ = load(a, in: context)
            _ = load(b, in: context)
            store.rows["b"] = .init(values: ["key": "b", "name": "changed", "counter": Int32(2)], version: 2)
        }

        merge([CoreDataSwift.NSUpdatedObjectsKey: [a]])

        context.performAndWait {
            XCTAssertEqual(context.registeredObject(for: b)!.value(forKey: "name") as? String, "second")
        }
    }

    // MARK: mergeChanges — inserted

    func testMergeInsertedBringsTheObjectInAsAFault() {
        store.rows["c"] = .init(values: ["key": "c", "name": "third", "counter": Int32(3)], version: 1)
        let id = store.objectID(forKey: "c")

        let reported = merge([CoreDataSwift.NSInsertedObjectsKey: [id]])

        context.performAndWait {
            XCTAssertEqual(reported.objects[CoreDataSwift.NSInsertedObjectsKey]?.count, 1)
            guard let object = reported.objects[CoreDataSwift.NSInsertedObjectsKey]?.first else { return }

            XCTAssertTrue(object.objectID == id)
            XCTAssertTrue(object.isFault)
            XCTAssertEqual(store.valueRequests, 0)
            XCTAssertTrue(context.registeredObject(for: id) === object)

            // It is a row that already exists, not a pending insert
            XCTAssertFalse(object.isInserted)
            XCTAssertTrue(context.insertedObjects.isEmpty)
            XCTAssertFalse(context.hasChanges)

            XCTAssertEqual(object.value(forKey: "name") as? String, "third")
        }
    }

    func testMergeInsertedOfAnObjectAlreadyInTheContextRefreshesIt() {
        let id = store.objectID(forKey: "a")
        context.performAndWait {
            _ = load(id, in: context)
            store.rows["a"] = .init(values: ["key": "a", "name": "changed", "counter": Int32(1)], version: 2)
        }

        let reported = merge([CoreDataSwift.NSInsertedObjectsKey: [id]])

        context.performAndWait {
            let object = context.registeredObject(for: id)!
            XCTAssertEqual(reported.objects[CoreDataSwift.NSInsertedObjectsKey]?.count, 1)
            XCTAssertTrue(reported.objects[CoreDataSwift.NSInsertedObjectsKey]?.first === object)

            XCTAssertEqual(object.value(forKey: "name") as? String, "changed")
            XCTAssertFalse(object.isInserted)
            XCTAssertFalse(context.hasChanges)
        }
    }

    // MARK: mergeChanges — deleted

    func testMergeDeletedLeavesARegisteredObjectAsAPendingDelete() throws {
        let id = store.objectID(forKey: "a")
        nonisolated(unsafe) var object: ManagedObject!
        context.performAndWait {
            object = load(id, in: context)
            store.rows["a"] = nil
        }

        let reported = merge([CoreDataSwift.NSDeletedObjectsKey: [id]])

        context.performAndWait {
            XCTAssertTrue(object.isDeleted)
            XCTAssertTrue(context.deletedObjects.contains(object))
            XCTAssertTrue(context.hasChanges)
            XCTAssertTrue(context.registeredObject(for: id) === object)

            XCTAssertEqual(reported.objects[CoreDataSwift.NSDeletedObjectsKey]?.count, 1)
            XCTAssertTrue(reported.objects[CoreDataSwift.NSDeletedObjectsKey]?.first === object)
        }

        // The next save clears the pending delete without sending it to the
        // store: the row is gone already
        nonisolated(unsafe) var saveError: Error?
        context.performAndWait {
            do { try context.save() } catch { saveError = error }
        }
        XCTAssertNil(saveError)
        XCTAssertEqual(store.savedDeletes, [])
        context.performAndWait {
            XCTAssertNil(context.registeredObject(for: id))
            XCTAssertFalse(context.hasChanges)
        }
    }

    func testMergeDeletedIgnoresAnObjectThatIsNotRegistered() {
        let id = store.objectID(forKey: "a")

        let reported = merge([CoreDataSwift.NSDeletedObjectsKey: [id]])

        context.performAndWait {
            XCTAssertNil(context.registeredObject(for: id))
            XCTAssertFalse(context.hasChanges)
            XCTAssertEqual(reported.notifications, 0)
        }
    }

    /// CoreDataSwift only: a delete of our own still reaches the store when a
    /// merged one is pending next to it.
    func testSaveSendsOnlyOurOwnDeletesToTheStore() throws {
        let a = store.objectID(forKey: "a")
        let b = store.objectID(forKey: "b")
        context.performAndWait {
            _ = load(a, in: context)
            context.delete(load(b, in: context))
            store.rows["a"] = nil
        }

        merge([CoreDataSwift.NSDeletedObjectsKey: [a]])

        nonisolated(unsafe) var saveError: Error?
        context.performAndWait {
            do { try context.save() } catch { saveError = error }
        }
        XCTAssertNil(saveError)
        XCTAssertEqual(store.savedDeletes, ["b"])
        XCTAssertEqual(store.saveRequests, 1)
    }

    // MARK: mergeChanges — several contexts

    func testMergeReachesEveryContextGiven() {
        let other = newContext()
        let id = store.objectID(forKey: "a")

        context.performAndWait { _ = load(id, in: context) }
        other.performAndWait { _ = load(id, in: other) }
        store.rows["a"] = .init(values: ["key": "a", "name": "changed", "counter": Int32(1)], version: 2)

        Context.mergeChanges(fromRemoteContextSave: [CoreDataSwift.NSUpdatedObjectsKey: [id]], into: [context, other])

        context.performAndWait {
            XCTAssertEqual(context.registeredObject(for: id)!.value(forKey: "name") as? String, "changed")
        }
        other.performAndWait {
            XCTAssertEqual(other.registeredObject(for: id)!.value(forKey: "name") as? String, "changed")
        }
    }
}

#endif

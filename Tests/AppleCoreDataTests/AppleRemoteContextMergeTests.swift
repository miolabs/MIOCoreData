//
//  AppleRemoteContextMergeTests.swift
//  AppleCoreDataTests
//
//  The reference for RemoteContextMergeTests in MIOCoreDataTests: the same
//  scenarios against REAL Apple Core Data, over an incremental store whose
//  rows are changed underneath the context, the way a remote store's rows
//  change when the server answers.
//
//  Covers registeredObject(for:), object(with:) and
//  mergeChanges(fromRemoteContextSave:into:).
//

#if canImport(CoreData) && !os(Linux)

import Foundation
import XCTest
import CoreData

// MARK: - Store

/// Rows live in a dictionary the test edits directly, to stand for a change
/// made by someone else.
final class RMRowStore: NSIncrementalStore
{
    static let storeType = "RMRowStore"

    override var type: String { RMRowStore.storeType }

    struct Row {
        var values: [String: Any]
        var version: UInt64
    }

    nonisolated(unsafe) var rows: [String: Row] = [:]
    nonisolated(unsafe) var valueRequests = 0
    nonisolated(unsafe) var savedDeletes: [String] = []

    override func loadMetadata() throws {
        metadata = [NSStoreUUIDKey: UUID().uuidString, NSStoreTypeKey: RMRowStore.storeType]
    }

    func objectID(forKey key: String) -> NSManagedObjectID {
        let entity = persistentStoreCoordinator!.managedObjectModel.entitiesByName["RMItem"]!
        return newObjectID(for: entity, referenceObject: key)
    }

    override func execute(_ request: NSPersistentStoreRequest, with context: NSManagedObjectContext?) throws -> Any {
        if let save = request as? NSSaveChangesRequest {
            for object in save.insertedObjects ?? [] {
                let key = referenceObject(for: object.objectID) as! String
                rows[key] = Row(values: object.committedValues(forKeys: nil).filter { !($0.value is NSNull) }, version: 1)
            }
            for object in save.deletedObjects ?? [] {
                savedDeletes.append(referenceObject(for: object.objectID) as! String)
            }
            return []
        }

        return rows.keys.sorted().map { context!.object(with: objectID(forKey: $0)) }
    }

    override func obtainPermanentIDs(for array: [NSManagedObject]) throws -> [NSManagedObjectID] {
        return array.map { objectID(forKey: $0.value(forKey: "key") as! String) }
    }

    override func newValuesForObject(with objectID: NSManagedObjectID, with context: NSManagedObjectContext) throws -> NSIncrementalStoreNode {
        valueRequests += 1
        let key = referenceObject(for: objectID) as! String
        guard let row = rows[key] else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSManagedObjectReferentialIntegrityError)
        }
        return NSIncrementalStoreNode(objectID: objectID, withValues: row.values, version: row.version)
    }
}

// MARK: - Model

private func makeRemoteMergeModel() -> NSManagedObjectModel {

    func attribute(_ name: String, _ type: NSAttributeType) -> NSAttributeDescription {
        let attr = NSAttributeDescription()
        attr.name = name
        attr.attributeType = type
        attr.isOptional = true
        return attr
    }

    let item = NSEntityDescription()
    item.name = "RMItem"
    item.managedObjectClassName = "NSManagedObject"
    item.properties = [
        attribute("key", .stringAttributeType),
        attribute("name", .stringAttributeType),
        attribute("counter", .integer32AttributeType),
    ]

    let model = NSManagedObjectModel()
    model.entities = [item]
    return model
}

// MARK: - Tests

final class AppleRemoteContextMergeTests: XCTestCase
{
    var coordinator: NSPersistentStoreCoordinator!
    var store: RMRowStore!
    var context: NSManagedObjectContext!

    /// Apple's context holds its objects weakly: without this an object with
    /// no changes is released as soon as the test lets go of it.
    nonisolated(unsafe) var held: [NSManagedObject] = []

    /// Reads the row into the object and keeps it alive.
    private func load(_ id: NSManagedObjectID, in context: NSManagedObjectContext) -> NSManagedObject {
        let object = context.object(with: id)
        _ = object.value(forKey: "name")
        held.append(object)
        return object
    }

    override func setUpWithError() throws {
        NSPersistentStoreCoordinator.registerStoreClass(RMRowStore.self, forStoreType: RMRowStore.storeType)
        coordinator = NSPersistentStoreCoordinator(managedObjectModel: makeRemoteMergeModel())
        store = try coordinator.addPersistentStore(ofType: RMRowStore.storeType, configurationName: nil, at: URL(string: "rmrow://test")!, options: nil) as? RMRowStore
        context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator

        store.rows["a"] = .init(values: ["key": "a", "name": "first", "counter": 1], version: 1)
        store.rows["b"] = .init(values: ["key": "b", "name": "second", "counter": 2], version: 1)
    }

    override func tearDown() {
        held = []
        context = nil
        store = nil
        coordinator = nil
    }

    /// What the context reported in its change notification.
    final class Reported: @unchecked Sendable {
        var objects: [String: [NSManagedObject]] = [:]
        var notifications = 0
    }

    /// Merges and returns what the context reported while doing it.
    @discardableResult
    private func merge(_ changes: [String: [NSManagedObjectID]]) -> Reported {
        let reported = Reported()
        let token = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextObjectsDidChange, object: context, queue: nil) { note in
            reported.notifications += 1
            for key in [NSInsertedObjectsKey, NSRefreshedObjectsKey, NSDeletedObjectsKey] {
                if let objects = note.userInfo?[key] as? Set<NSManagedObject> { reported.objects[key, default: []] += Array(objects) }
            }
        }
        NSManagedObjectContext.mergeChanges(fromRemoteContextSave: changes, into: [context])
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

    // MARK: mergeChanges — updated

    func testMergeUpdatedReloadsARegisteredObject() {
        let id = store.objectID(forKey: "a")
        context.performAndWait {
            let object = load(id, in: context)
            XCTAssertEqual(object.value(forKey: "name") as? String, "first")

            store.rows["a"] = .init(values: ["key": "a", "name": "changed", "counter": 10], version: 2)
            // Not merged yet: the object keeps what it read
            XCTAssertEqual(object.value(forKey: "name") as? String, "first")
        }

        let reported = merge([NSUpdatedObjectsKey: [id]])

        context.performAndWait {
            let object = context.registeredObject(for: id)!
            XCTAssertEqual(object.value(forKey: "name") as? String, "changed")
            XCTAssertEqual(object.value(forKey: "counter") as? Int32, 10)
            XCTAssertFalse(object.hasChanges)
            XCTAssertFalse(context.hasChanges)

            XCTAssertEqual(reported.objects[NSRefreshedObjectsKey]?.count, 1)
            XCTAssertTrue(reported.objects[NSRefreshedObjectsKey]?.first === object)
            XCTAssertNil(reported.objects[NSInsertedObjectsKey])
            XCTAssertNil(reported.objects[NSDeletedObjectsKey])
        }
    }

    func testMergeUpdatedKeepsPendingChanges() {
        let id = store.objectID(forKey: "a")
        context.performAndWait {
            let object = load(id, in: context)
            object.setValue(Int32(99), forKey: "counter")

            store.rows["a"] = .init(values: ["key": "a", "name": "changed", "counter": 10], version: 2)
        }

        merge([NSUpdatedObjectsKey: [id]])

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

        let reported = merge([NSUpdatedObjectsKey: [id]])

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
            store.rows["b"] = .init(values: ["key": "b", "name": "changed", "counter": 2], version: 2)
        }

        merge([NSUpdatedObjectsKey: [a]])

        context.performAndWait {
            XCTAssertEqual(context.registeredObject(for: b)!.value(forKey: "name") as? String, "second")
        }
    }

    // MARK: mergeChanges — inserted

    func testMergeInsertedBringsTheObjectInAsAFault() {
        store.rows["c"] = .init(values: ["key": "c", "name": "third", "counter": 3], version: 1)
        let id = store.objectID(forKey: "c")

        let reported = merge([NSInsertedObjectsKey: [id]])

        context.performAndWait {
            XCTAssertEqual(reported.objects[NSInsertedObjectsKey]?.count, 1)
            guard let object = reported.objects[NSInsertedObjectsKey]?.first else { return }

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
            store.rows["a"] = .init(values: ["key": "a", "name": "changed", "counter": 1], version: 2)
        }

        let reported = merge([NSInsertedObjectsKey: [id]])

        context.performAndWait {
            let object = context.registeredObject(for: id)!
            XCTAssertEqual(reported.objects[NSInsertedObjectsKey]?.count, 1)
            XCTAssertTrue(reported.objects[NSInsertedObjectsKey]?.first === object)

            XCTAssertEqual(object.value(forKey: "name") as? String, "changed")
            XCTAssertFalse(object.isInserted)
            XCTAssertFalse(context.hasChanges)
        }
    }

    // MARK: mergeChanges — deleted

    func testMergeDeletedLeavesARegisteredObjectAsAPendingDelete() throws {
        let id = store.objectID(forKey: "a")
        nonisolated(unsafe) var object: NSManagedObject!
        context.performAndWait {
            object = load(id, in: context)
            store.rows["a"] = nil
        }

        let reported = merge([NSDeletedObjectsKey: [id]])

        context.performAndWait {
            XCTAssertTrue(object.isDeleted)
            XCTAssertTrue(context.deletedObjects.contains(object))
            XCTAssertTrue(context.hasChanges)
            XCTAssertTrue(context.registeredObject(for: id) === object)

            XCTAssertEqual(reported.objects[NSDeletedObjectsKey]?.count, 1)
            XCTAssertTrue(reported.objects[NSDeletedObjectsKey]?.first === object)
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

        let reported = merge([NSDeletedObjectsKey: [id]])

        context.performAndWait {
            XCTAssertNil(context.registeredObject(for: id))
            XCTAssertFalse(context.hasChanges)
            XCTAssertEqual(reported.notifications, 0)
        }
    }

    // MARK: mergeChanges — several contexts

    func testMergeReachesEveryContextGiven() {
        let other = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        other.persistentStoreCoordinator = coordinator
        let id = store.objectID(forKey: "a")

        context.performAndWait { _ = load(id, in: context) }
        other.performAndWait { _ = load(id, in: other) }
        store.rows["a"] = .init(values: ["key": "a", "name": "changed", "counter": 1], version: 2)

        NSManagedObjectContext.mergeChanges(fromRemoteContextSave: [NSUpdatedObjectsKey: [id]], into: [context, other])

        context.performAndWait {
            XCTAssertEqual(context.registeredObject(for: id)!.value(forKey: "name") as? String, "changed")
        }
        other.performAndWait {
            XCTAssertEqual(other.registeredObject(for: id)!.value(forKey: "name") as? String, "changed")
        }
    }
}

#endif

//
//  NSManagedObjectContext.swift
//  
//
//  Created by Javier Segura Perez on 12/05/2020.
//

#if !APPLE_CORE_DATA

import Foundation
import MIOCore
import MIOCoreLogger


enum NSManagedObjectContextError: Error
{
    case fetchRequestEntityInvalid(_ entityName: String, functionName: String = #function)
    case parentContextsUnsupported
    case temporaryObjectUnavailable(_ uri: String)
}

extension NSManagedObjectContextError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .fetchRequestEntityInvalid(entityName, functionName):
            return "NSManagedObjectContextError.fetchRequestEntityInvalid:\(entityName) \(functionName)."
        case .parentContextsUnsupported:
            return "NSManagedObjectContextError.parentContextsUnsupported: saving a child context is not implemented — the changes would be silently lost."
        case let .temporaryObjectUnavailable(uri):
            return "NSManagedObjectContextError.temporaryObjectUnavailable: \(uri) — the object of a temporary ID left the context (annihilated insert) and has no store row to fault from."
        }
    }
}

public enum NSManagedObjectValidationError: Error, LocalizedError
{
    case missingMandatoryProperty(entity: String, property: String, objectID: String)
    case tooFewObjects(entity: String, property: String, minimum: Int, count: Int)
    case tooManyObjects(entity: String, property: String, maximum: Int, count: Int)
    case deleteDenied(entity: String, relationship: String)
    case relationshipNotLoaded(entity: String, relationship: String, objectID: String)
    case multiple([Error])

    public var errorDescription: String? {
        switch self {
        case let .missingMandatoryProperty(entity, property, objectID):
            return "\(entity).\(property) is mandatory and has no value (object: \(objectID))."
        case let .tooFewObjects(entity, property, minimum, count):
            return "\(entity).\(property) requires at least \(minimum) objects, has \(count)."
        case let .tooManyObjects(entity, property, maximum, count):
            return "\(entity).\(property) allows at most \(maximum) objects, has \(count)."
        case let .deleteDenied(entity, relationship):
            return "\(entity) cannot be deleted while \(relationship) still contains objects (deny delete rule)."
        case let .relationshipNotLoaded(entity, relationship, objectID):
            return "\(entity).\(relationship) was changed or deleted through while the store could not load it; saving would write a wrong relationship (object: \(objectID))."
        case let .multiple(errors):
            return "Multiple validation errors:\n" + errors.map { "  - \($0.localizedDescription)" }.joined(separator: "\n")
        }
    }
}

extension Notification.Name
{
    public static let NSManagedObjectContextWillSave = Notification.Name("NSManagedObjectContextWillSaveNotification")
    public static let NSManagedObjectContextDidSave = Notification.Name("NSManagedObjectContextDidSaveNotification")
    /// Posted by mergeChanges(fromRemoteContextSave:into:) with the objects
    /// the merge touched in that context. NOTE: unlike Apple's, it is not
    /// posted for the context's own edits yet.
    public static let NSManagedObjectContextObjectsDidChange = Notification.Name("NSObjectsChangedInManagingContextNotification")
}

// userInfo keys of the DidSave and ObjectsDidChange notifications; the
// values are Set<NSManagedObject>
public let NSInsertedObjectsKey = "inserted"
public let NSUpdatedObjectsKey = "updated"
public let NSDeletedObjectsKey = "deleted"
public let NSRefreshedObjectsKey = "refreshed"

/// Carries a non-Sendable value across a @Sendable boundary. Used for perform
/// blocks: corelibs-libdispatch marks DispatchQueue.async's closure @Sendable,
/// but a perform block legitimately captures non-Sendable state (the context,
/// managed objects) — thread safety comes from the serial queue, not from
/// Sendable checking.
private struct MIOUncheckedSendable<T>: @unchecked Sendable {
    let value: T
}

/// Registry slot for one managed object. Holds the object weakly always, and
/// strongly only while the context retains registered objects — flipping
/// `retainsRegisteredObjects` just drops or restores the strong reference.
/// Objects with pending changes are additionally retained by the
/// inserted/updated/deleted tracking sets, so they never die mid-flight even
/// in weak mode.
final class MIORegisteredObjectBox {
    weak var weakObject: NSManagedObject?
    var strongObject: NSManagedObject?

    var object: NSManagedObject? { return strongObject ?? weakObject }

    init(_ object: NSManagedObject, retained: Bool) {
        weakObject = object
        if retained { strongObject = object }
    }
}


public enum NSManagedObjectContextConcurrencyType : UInt
{   
    case confinementConcurrencyType = 0
    case privateQueueConcurrencyType = 1
    case mainQueueConcurrencyType = 2
}

public enum NSMergePolicy
{
    case none
}

open class NSManagedObjectContext : NSObject
{
    var mergePolicy = NSMergePolicy.none
    
#if DEBUG && !os(WASI)
    nonisolated(unsafe) private static var instanceCount = 0
    private static let countQueue = DispatchQueue(label: "context.count")
#endif

#if !os(WASI)
    // Serial work queue for perform/performAndWait. NOTE: deliberately a
    // private queue even for mainQueueConcurrencyType — on a server the main
    // thread may never drain DispatchQueue.main, and binding to it would make
    // performAndWait hang forever. The per-instance specific key makes
    // performAndWait reentrancy-safe.
    let _queue: DispatchQueue
    private let _queueKey = DispatchSpecificKey<Void>()
#endif

    public init(concurrencyType ct: NSManagedObjectContextConcurrencyType) {
#if DEBUG && !os(WASI)
        Self.countQueue.sync { Self.instanceCount += 1 }
#endif
#if !os(WASI)
        _queue = DispatchQueue(label: "com.miocoredata.context")
#endif
        super.init()
        _concurrencyType = ct
#if !os(WASI)
        _queue.setSpecific(key: _queueKey, value: ())
#endif
    }

    deinit {
#if DEBUG && !os(WASI)
        Self.countQueue.sync { Self.instanceCount -= 1 }
        Log.debug("NSManagedObjectContext deinit - objects: \(objectsByID.count) - alive: \(Self.instanceCount)")
#endif
        objectsByID.removeAll()
        objectsByEntityName.removeAll()
    }
    
    /* asynchronously performs the block on the context's queue.  Encapsulates an autorelease pool and a call to processPendingChanges */
    open func perform(_ block: @escaping () -> Void) {
#if os(WASI)
        block()   // wasm is single-threaded: run inline
#else
        let boxed = MIOUncheckedSendable(value: block)
        _queue.async { boxed.value() }
#endif
    }

    /* synchronously performs the block on the context's queue.  May safely be called reentrantly.  */
    open func performAndWait(_ block: () -> Void) {
#if os(WASI)
        block()   // wasm is single-threaded: run inline
#else
        if DispatchQueue.getSpecific(key: _queueKey) != nil {
            // Already on this context's queue (nested performAndWait, or a
            // performAndWait inside perform) — run inline instead of deadlocking
            block()
        }
        else {
            _queue.sync { block() }
        }
#endif
    }
    
    /* coordinator which provides model and handles persistency (multiple contexts can share a coordinator) */
    open var persistentStoreCoordinator: NSPersistentStoreCoordinator?
    
    open weak var parent: NSManagedObjectContext?
    
    /* custom label for a context.  NSPrivateQueueConcurrencyType contexts will set the label on their queue */
    open var name: String?
    
    //open var undoManager: UndoManager?
    
    open var hasChanges: Bool { get { return insertedObjects.count > 0 || updatedObjects.count > 0 || deletedObjects.count > 0 } }
    
    var _userInfo = NSMutableDictionary()
    open var userInfo: NSMutableDictionary { get { return _userInfo } }
    
    var _concurrencyType = NSManagedObjectContextConcurrencyType.mainQueueConcurrencyType
    open var concurrencyType: NSManagedObjectContextConcurrencyType { get { return _concurrencyType } }
    
    
    /* When true (default, and a deliberate deviation from Apple's false) the
       context keeps every registered object alive — the behavior existing
       consumers rely on. Set to false on long-lived contexts so clean fetched
       objects can be released once nothing else holds them; objects with
       pending changes stay retained by the tracking sets either way. */
    open var retainsRegisteredObjects = true {
        didSet {
            guard retainsRegisteredObjects != oldValue else { return }
            for box in objectsByID.values {
                box.strongObject = retainsRegisteredObjects ? box.weakObject : nil
            }
        }
    }

    // Keyed by the full URI string, not its hashValue: hashing alone made a
    // collision silently return the wrong object.
    var objectsByID:[String:MIORegisteredObjectBox] = [:]

    /* the registered objects that are still alive */
    open var registeredObjects: Set<NSManagedObject> {
        return Set( objectsByID.values.compactMap { $0.object } )
    }

    /* returns the object for the specified ID if it is already registered in the context, or faults the object into the context.  It might perform I/O if the data is uncached.  If the object cannot be fetched, or does not exist, or cannot be faulted, it returns nil.  Unlike -objectWithID: it never returns a fault.  */
    open func existingObject(with objectID: NSManagedObjectID) throws -> NSManagedObject {

        // A dead weak box counts as unregistered: the object gets re-created
        var obj = objectsByID[objectID.uriString]?.object

        if obj == nil {
            // A temporary ID has no store row by definition: when its object is
            // no longer registered (an annihilated insert), there is nothing to
            // fault from. Re-creating it here minted hollow "ghosts" — objects
            // whose every attribute reads nil — that poisoned delete propagation
            // and changelog serialization downstream.
            if objectID.isTemporaryID {
                throw NSManagedObjectContextError.temporaryObjectUnavailable(objectID.uriString)
            }

            obj = _registerFault(for: objectID)
        }
        // NOTE: an already-registered object is returned as-is. Refaulting it
        // here (the old behavior) discarded its cached values, so reading a
        // relationship with N members caused N store round-trips.

        return obj!
    }

    /// A new object for that ID, registered in the context as a fault: the
    /// store is not asked for its row until something reads it.
    func _registerFault(for objectID: NSManagedObjectID) -> NSManagedObject {
        //FIX: let objectClass = NSClassFromString(objectID.entity.name!) as! NSManagedObject.Type -> Doesn't work on Linux
        let objectClass = _MIOCoreClassFromString(objectID.entity.name!) as! NSManagedObject.Type
        let obj = objectClass.init()
        obj._objectID = objectID
        obj._managedObjectContext = self

        obj.awakeFromFetch()
        _registerObject(obj)
        return obj
    }

    /* returns the object for the specified ID if it is registered in the context already or nil. It never performs I/O. */
    open func registeredObject(for objectID: NSManagedObjectID) -> NSManagedObject? {
        // A dead weak box counts as unregistered
        return objectsByID[objectID.uriString]?.object
    }

    /* returns the object for the specified ID, registered in the context or not.  An object that is not registered yet comes back as a fault and the store is not asked for it: the row is assumed to exist, and if it does not, the object fails when its values are read. */
    open func object(with objectID: NSManagedObjectID) -> NSManagedObject {
        if let obj = objectsByID[objectID.uriString]?.object { return obj }
        return _registerFault(for: objectID)
    }

    /* Merges into each context the changes someone else made to the store's rows, given as object IDs: a dictionary with NSInsertedObjectsKey, NSUpdatedObjectsKey and NSDeletedObjectsKey, each an array (or set) of NSManagedObjectID.

       Per context, as Apple's Core Data does:
       - inserted: an object that is not in the context yet comes in as a fault. One that is there already is refreshed.
       - updated: an object that is in the context is refreshed, so its next read loads the new row. Its unsaved changes stay on top. One that is not in the context is left out.
       - deleted: an object that is in the context becomes a pending delete (isDeleted, deletedObjects). The next save clears it without sending it to the store, where the row is gone already. Delete rules do not run for it: whoever deleted the row applied them. One that is not in the context is left out.

       A context that was touched posts NSManagedObjectContextObjectsDidChange with the objects under NSInsertedObjectsKey, NSRefreshedObjectsKey and NSDeletedObjectsKey. */
    open class func mergeChanges(fromRemoteContextSave changeNotificationData: [AnyHashable : Any], into contexts: [NSManagedObjectContext]) {

        func objectIDs(_ key: String) -> [NSManagedObjectID] {
            guard let value = changeNotificationData[key] else { return [] }
            if let ids = value as? [NSManagedObjectID] { return ids }
            if let ids = value as? Set<NSManagedObjectID> { return Array(ids) }
            Log.warning("mergeChanges(fromRemoteContextSave:): \(key) is not a list of NSManagedObjectID and is ignored")
            return []
        }

        let inserted = objectIDs(NSInsertedObjectsKey)
        let updated = objectIDs(NSUpdatedObjectsKey)
        let deleted = objectIDs(NSDeletedObjectsKey)
        if inserted.isEmpty && updated.isEmpty && deleted.isEmpty { return }

        for context in contexts {
            context.performAndWait {
                context._mergeRemoteChanges(inserted: inserted, updated: updated, deleted: deleted)
            }
        }
    }

    /// Objects whose row someone else deleted (mergeChanges). They are pending
    /// deletes for the context, but the store must not be asked to delete
    /// them again.
    var _remotelyDeletedObjects: Set<NSManagedObject> = Set()

    func _deleteRemotely(_ object: NSManagedObject) {
        // An unsaved insert has no row anyone else could have deleted
        if insertedObjects.contains(object) { return }

        // Its unsaved changes have no row to go to
        object._changedValues = [:]
        object._unresolvedRelationshipKeys = Set()
        if updatedObjects.remove(object) != nil { object._setIsUpdated(false) }

        // The flag alone, not _setIsDeleted: that one runs the delete rules,
        // which would write to the related rows a second time
        object._isDeleted = true
        deletedObjects.insert(object)
        _remotelyDeletedObjects.insert(object)
    }

    func _mergeRemoteChanges(inserted: [NSManagedObjectID], updated: [NSManagedObjectID], deleted: [NSManagedObjectID]) {

        // Only the rows of this context's own stores mean something here
        func belongs(_ objectID: NSManagedObjectID) -> Bool {
            return objectID.persistentStore?.persistentStoreCoordinator === persistentStoreCoordinator
        }

        var insertedObjects = Set<NSManagedObject>()
        var refreshedObjects = Set<NSManagedObject>()
        var deletedObjects = Set<NSManagedObject>()

        for objectID in inserted where belongs(objectID) {
            if let obj = registeredObject(for: objectID) {
                if obj.isDeleted { continue }
                refresh(obj, mergeChanges: true)
                insertedObjects.insert(obj)
            }
            else {
                insertedObjects.insert(_registerFault(for: objectID))
            }
        }

        for objectID in updated {
            guard let obj = registeredObject(for: objectID), obj.isDeleted == false else { continue }
            refresh(obj, mergeChanges: true)
            refreshedObjects.insert(obj)
        }

        for objectID in deleted {
            guard let obj = registeredObject(for: objectID), obj.isDeleted == false else { continue }
            _deleteRemotely(obj)
            deletedObjects.insert(obj)
        }

        if insertedObjects.isEmpty && refreshedObjects.isEmpty && deletedObjects.isEmpty { return }

        #if !os(WASI) // wasm Foundation lacks the legacy Notification.Name post API
        var userInfo: [AnyHashable : Any] = [:]
        if insertedObjects.isEmpty == false { userInfo[NSInsertedObjectsKey] = insertedObjects }
        if refreshedObjects.isEmpty == false { userInfo[NSRefreshedObjectsKey] = refreshedObjects }
        if deletedObjects.isEmpty == false { userInfo[NSDeletedObjectsKey] = deletedObjects }
        NotificationCenter.default.post(name: .NSManagedObjectContextObjectsDidChange, object: self, userInfo: userInfo)
        #endif
    }
    
    
    // method to fetch objects from the persistent stores into the context (fetch request defines the entity and predicate as well as a sort order for the objects); context will match the results from persistent stores with current changes in the context (so inserted objects are returned even if they are not persisted yet); to fetch a single object with an ID if it is not guaranteed to exist and thus -objectWithObjectID: cannot be used, one would create a predicate like [NSComparisonPredicate predicateWithLeftExpression:[NSExpression expressionForKeyPath:@"objectID"] rightExpression:[NSExpression expressionForConstantValue:<object id>] modifier:NSPredicateModifierDirect type:NSEqualToPredicateOperatorType options:0]
    //open func fetch(_ request: NSFetchRequest<NSFetchRequestResult>) throws -> [Any]
    open func fetch<T>(_ request: NSFetchRequest<T>) throws -> [T] where T : NSFetchRequestResult {
        let offset = request.fetchOffset

        if let store = persistentStoreCoordinator!.persistentStores[0] as? NSIncrementalStore {
            // --- NSLog("Fetch entity: \(request.entityName!)")

            request.entity = self.persistentStoreCoordinator?.managedObjectModel.entitiesByName[request.entityName!]
            if request.entity == nil {
                throw NSManagedObjectContextError.fetchRequestEntityInvalid(request.entityName!)
            }

            // The store executed the entire request in SQL (predicate,
            // ORDER BY, limit, offset), so its result is the committed truth
            // in DB order — never re-filtered or re-sorted here.
            Log.trace( "Fetch: \(request.entityName!)" )
            let store_objs = try store.execute(request, with: self) as! [T]
            Log.trace( "Fetched: \(store_objs.count)" )
            
            // includesPendingChanges == false: committed rows only (Apple
            // parity for the non-default flag value).
            if request.includesPendingChanges == false { return store_objs }
            if request.resultType != .managedObjectResultType { return store_objs }
            // The SQL offset already consumed committed rows; merging pending
            // changes into an offset window is not meaningful.
            if offset > 0 { return store_objs }
            if insertedObjects.isEmpty && updatedObjects.isEmpty && deletedObjects.isEmpty {
                return store_objs
            }

            // Apple parity for the default (includesPendingChanges == true):
            // merge this context's unsaved changes into the committed result —
            // pending deletes disappear, updated objects are re-evaluated
            // against their in-memory values, unsaved inserts join in. Only
            // when the merge actually changes something are the results
            // re-sorted and the limit re-applied.
            let fetch_entity_name = request.entity!.name
            func belongs(_ obj: NSManagedObject) -> Bool {
                var e: NSEntityDescription? = obj.entity
                while let current = e {
                    if current.name == fetch_entity_name { return true }
                    e = current.superentity
                }
                return false
            }
            func matches(_ obj: NSManagedObject) -> Bool {
                guard let predicate = request.predicate else { return true }
                return MIOPredicateEvaluate(object: obj, using: predicate)
            }

            var results = store_objs.map { $0 as! NSManagedObject }
            var merged = false

            if deletedObjects.isEmpty == false {
                let count = results.count
                results.removeAll { deletedObjects.contains($0) }
                merged = merged || results.count != count
            }

            if updatedObjects.isEmpty == false && request.predicate != nil {
                let count = results.count
                results.removeAll { updatedObjects.contains($0) && matches($0) == false }
                merged = merged || results.count != count

                let present = Set(results)
                for obj in updatedObjects {
                    if belongs(obj) && present.contains(obj) == false && matches(obj) {
                        results.append(obj)
                        merged = true
                    }
                }
            }

            for obj in insertedObjects {
                if belongs(obj) && matches(obj) {
                    results.append(obj)
                    merged = true
                }
            }

            if merged == false { return store_objs }

            if request.sortDescriptors != nil { results = results.sortedArray(using: request.sortDescriptors!) }
            if request.fetchLimit > 0 && results.count > request.fetchLimit {
                results = Array(results.prefix(request.fetchLimit))
            }
            return results as! [T]
        }

        // Non-incremental stores (in-memory) have no ordered source: filter
        // and sort the registered objects here. Flags this path does not
        // implement are reported once instead of silently ignored.
        if request.fetchBatchSize > 0 { Self._warnUnsupportedFetchFlagOnce("fetchBatchSize") }
        if request.propertiesToFetch != nil { Self._warnUnsupportedFetchFlagOnce("propertiesToFetch") }
        if request.propertiesToGroupBy != nil { Self._warnUnsupportedFetchFlagOnce("propertiesToGroupBy") }
        if request.havingPredicate != nil { Self._warnUnsupportedFetchFlagOnce("havingPredicate") }
        if request.returnsDistinctResults { Self._warnUnsupportedFetchFlagOnce("returnsDistinctResults") }

        var results = _liveObjects(forEntityName: request.entityName!).filter(using: request.predicate) as! [T]
        if request.sortDescriptors != nil { results = results.sortedArray(using: request.sortDescriptors!) }

        // An offset past the end returns an empty result, like Core Data (slicing there would trap)
        if offset >= results.count { return offset == 0 ? results : [] }
        if request.fetchLimit == 0 { return Array( results[ offset... ] ) }

        let limit = min( offset + request.fetchLimit, results.count )
        return Array( results[ offset..<limit ] )
    }
    
//    open func execute(_ request: NSPersistentStoreRequest) throws -> NSPersistentStoreResult {
//
        //let entityName = request.entityName
//        let entity = NSEntityDescription.entity(forEntityName: entityName, in: self)
//        request.entity = entity;
//
//        //TODO: Get the store from configuration name
//        guard let store = persistentStoreCoordinator!.persistentStores[0] as? NSIncrementalStore else {
//            return [NSManagedObject]()
//        }
//
//        let objs = try store.execute(request, with: self) as! NSPersistentStoreResult
//
//        for (let index = 0; index < objs.length; index++) {
//            let o = objs[index];
//            this._registerObject(o);
//        }
//
//        if (request instanceof MIOFetchRequest) {
//            let fetchRequest = request as MIOFetchRequest;
//            let objects = _MIOPredicateFilterObjects(this.objectsByEntity[entityName], fetchRequest.predicate);
//            objects = _MIOSortDescriptorSortObjects(objects, fetchRequest.sortDescriptors);
//            return objects;
//        }
//
//        return [];
        
//        return objs
//    }
    
    open func insert(_ object: NSManagedObject) {
//        guard let store = persistentStoreCoordinator?.persistentStores[0] as? NSIncrementalStore else {
//            //TODO: Throws error. No Store
//            return
//          }

        //let objectID = object.objectID

//        objectID._setStoreIdentifier(store.identifier)
//        objectID._setPersistentStore(store)

        if updatedObjects.contains(object) { updatedObjects.remove(object) }

        insertedObjects.insert(object)
        // Apple contract (NSIncrementalStore): the store is never notified
        // about temporary IDs — didRegister fires with the permanent ID after
        // the save request (see NSIncrementalStore.save).
        _registerObject(object, notifyStore: object.objectID.isTemporaryID == false)
        object._setIsInserted(true)

        if object._managedObjectContext == nil { object._managedObjectContext = self }

        // Defaults belong to creation, not save: any read after insert must
        // already return them. This covers objects built with the plain init,
        // which never ran the designated init's _setDefaultValues (the call is
        // non-clobbering, so values set by the caller before insert survive).
        object._setDefaultValues()
    }
        
    // if flag is YES, merges an object with the state of the object available in the persistent store coordinator; if flag is NO, simply refaults an object without merging (which also causes other related managed objects to be released, so you can use this method to trim the portion of your object graph you want to hold in memory)
    open func refresh(_ object: NSManagedObject, mergeChanges flag: Bool) {
        if flag == false {
            // Apple semantics: discard the unsaved changes, then refault. The
            // old implementation kept the pending changes and marked the object
            // updated — refresh is not a way to dirty an object (use setValue),
            // it is a way to reload it.
            //
            // Inserted objects are exempt: they have no committed state to
            // reload, so discarding their pending values (which include the
            // model default values applied at init) would leave a hollow
            // object. They keep their values.
            if insertedObjects.contains(object) == false {
                object._changedValues = [:]
                object._unresolvedRelationshipKeys = Set()
                if updatedObjects.contains(object) {
                    updatedObjects.remove(object)
                    object._setIsUpdated(false)
                }
            }
        }

        // Drop the snapshot so the next access reloads from the store; with
        // mergeChanges == true the pending changes stay applied on top.
        object.setIsFault(true)
    }

    nonisolated(unsafe) private static var _warnedFetchFlags = Set<String>()
    private static let _warnedFetchFlagsLock = NSLock()
    static func _warnUnsupportedFetchFlagOnce(_ flag: String) {
        _warnedFetchFlagsLock.lock(); defer { _warnedFetchFlagsLock.unlock() }
        if _warnedFetchFlags.contains(flag) { return }
        _warnedFetchFlags.insert(flag)
        Log.warning("NSFetchRequest.\(flag) is not supported by the in-memory fetch path and is ignored")
    }

    // Track an object as dirty for the next save, without touching its
    // in-memory state. This is what setValue and friends call.
    func _markUpdated(_ object: NSManagedObject) {
        // The set check alone misses annihilated inserts: deleted flag set but
        // tracked in NO set. Delete propagation (deleteByCascade's trailing
        // _markUpdated, a sibling's inverse write) must not revive a deleted
        // object into updatedObjects — the revived ghost serialized as a bogus
        // UPDATE of a row that never existed.
        if object.isDeleted { return }
        if insertedObjects.contains(object) { return }
        if deletedObjects.contains(object) { return }

        if updatedObjects.insert(object).inserted {
            object._setIsUpdated(true)
        }
    }
    
//    open func delete(_ object: NSManagedObject) {
//        var visited: Set<NSManagedObjectID> = Set()
//        _delete(object, visited: &visited)
//    }
    
//    func _delete(_ object: NSManagedObject, visited: inout Set<NSManagedObjectID>) {
    
    open func delete(_ object: NSManagedObject) {
        var cache:Set<NSManagedObject> = Set()
        cache.insert( object )
        _delete(object, cache: &cache)
    }
    
    func _delete(_ object: NSManagedObject, cache: inout Set<NSManagedObject>) {
        if deletedObjects.contains(object) { return }

        // Callback while the object graph is still intact, before delete
        // propagation tears the relationships down
        object.prepareForDeletion()

        // Apple semantics: an object whose insert was never saved annihilates
        // on delete — it must not reach the store as a deletion. Its row does
        // not exist there, and its objectID may still be temporary, carrying
        // a String reference the store never minted (an incremental store
        // force-casting that reference would crash).
        let pendingInsert = insertedObjects.contains(object)

        insertedObjects.remove(object)
        object._setIsInserted(false)
        updatedObjects.remove(object)
        object._setIsUpdated(false)
        if pendingInsert == false {
            deletedObjects.insert(object)
        }

        // Delete propagation still runs either way so inverse relationships
        // on surviving objects are cleaned up
        object._setIsDeleted(true, cache: &cache)

        if pendingInsert {
            _unregisterObject(object)
        }
    }

            
    public var insertedObjects: Set<NSManagedObject> = Set()
    public var updatedObjects: Set<NSManagedObject> = Set()
    public var deletedObjects: Set<NSManagedObject> = Set()
    
    /* Process-wide defaults for the two validation switches below, read once
       from the environment so a deployment can relax validation without a
       code change. Unset or unrecognized values keep the strict defaults.
         CORE_DATA_VALIDATES_ON_SAVE=false             -> skip save validation
         CORE_DATA_MANDATORY_VALIDATION_POLICY=warning -> log mandatory-property
                                                          failures instead of
                                                          failing the save */
    static let validatesOnSaveDefault: Bool = {
        guard let value = MCEnvironmentVar("CORE_DATA_VALIDATES_ON_SAVE")?.lowercased() else { return true }
        let disabled = value == "false" || value == "no" || value == "0"
        if disabled { Log.warning("CORE_DATA_VALIDATES_ON_SAVE=\(value): save validation is DISABLED for every context") }
        return !disabled
    }()

    static let mandatoryValidationPolicyDefault: MIOMandatoryValidationPolicy = {
        guard let value = MCEnvironmentVar("CORE_DATA_MANDATORY_VALIDATION_POLICY")?.lowercased() else { return .error }
        let warning = value == "warning"
        if warning { Log.warning("CORE_DATA_MANDATORY_VALIDATION_POLICY=warning: mandatory-property failures will be logged, not thrown") }
        return warning ? .warning : .error
    }()

    /* When false, save() skips the mandatory-property / delete-rule validation.
       Escape hatch for existing data sets that predate validation — prefer
       fixing the data over disabling the checks. */
    open var validatesOnSave = NSManagedObjectContext.validatesOnSaveDefault

    /* How save() reacts to a non-optional property that has no value and no
       DBDefaultFunction to fill it: fail the save (default), or downgrade to
       a logged warning — an escape hatch for data sets that predate this
       validation. Count limits, deny delete rules and the validateFor* hooks
       always fail regardless of this policy. */
    public enum MIOMandatoryValidationPolicy : Sendable{ case error, warning }
    open var mandatoryValidationPolicy = NSManagedObjectContext.mandatoryValidationPolicyDefault

    open func save() throws {

        // Check if nothing changed... to avoid unnecessay methods calls
        if insertedObjects.count == 0 && updatedObjects.count == 0 && deletedObjects.count == 0 { return }

        // The old implementation silently skipped the store save for child
        // contexts, losing the changes. Fail loudly until parent propagation
        // is implemented.
        guard parent == nil else { throw NSManagedObjectContextError.parentContextsUnsupported }

        // 1. willSave hooks. A willSave implementation may dirty other objects
        //    (or itself) through setValue — loop so newly dirtied objects get
        //    their willSave too. Each object is notified once; the iteration
        //    cap breaks pathological chains.
        var notified = Set<NSManagedObject>()
        var iterations = 0
        while iterations < 100 {
            let pending = insertedObjects.union(updatedObjects).union(deletedObjects).subtracting(notified)
            if pending.isEmpty { break }
            for obj in pending { obj.willSave() }
            notified.formUnion(pending)
            iterations += 1
        }

        #if !os(WASI) // wasm Foundation lacks the legacy Notification.Name post API
        NotificationCenter.default.post(name: .NSManagedObjectContextWillSave, object: self)
        #endif

        // 2. Validation — collect every failure instead of stopping at the
        //    first one, then fail before anything reaches the store.
        var errors: [Error] = []

        // Changes built on relationships the store could not load. Not model
        // validation, so CORE_DATA_VALIDATES_ON_SAVE=false does not skip it:
        // the store would diff the partial set and drop stored members.
        // Rows someone else deleted are not validated and not sent to the store
        let storeDeletedObjects = deletedObjects.subtracting(_remotelyDeletedObjects)

        for obj in updatedObjects.union(storeDeletedObjects) {
            obj._validateResolvedRelationships(errors: &errors)
        }

        if validatesOnSave {
            for obj in insertedObjects {
                obj._validateMandatoryProperties(changedKeysOnly: false, errors: &errors)
                do { try obj.validateForInsert() } catch { errors.append(error) }
            }
            for obj in updatedObjects {
                obj._validateMandatoryProperties(changedKeysOnly: true, errors: &errors)
                do { try obj.validateForUpdate() } catch { errors.append(error) }
            }
            for obj in storeDeletedObjects {
                obj._validateDeleteRules(errors: &errors)
                do { try obj.validateForDelete() } catch { errors.append(error) }
            }

            // A non-optional property that nobody fills (no code value, no
            // DBDefaultFunction) is a modeling/data problem — but existing
            // data sets predate this validation, so by default it warns
            // instead of failing the save
            if mandatoryValidationPolicy == .warning {
                errors = errors.filter { error in
                    if case NSManagedObjectValidationError.missingMandatoryProperty = error {
                        Log.warning("Save validation: \(error.localizedDescription)")
                        return false
                    }
                    return true
                }
            }
        }

        if errors.count == 1 { throw errors[0] }
        if errors.count > 1 { throw NSManagedObjectValidationError.multiple(errors) }

        // Keep the sets for the didSave hooks and the notification: the
        // tracking properties are cleared before those run
        let inserted = insertedObjects
        let updated = updatedObjects
        let deleted = deletedObjects

        // 3. Save to persistent store
        if insertedObjects.isEmpty == false || updatedObjects.isEmpty == false || storeDeletedObjects.isEmpty == false {
            let store = persistentStoreCoordinator!.persistentStores[0]
            try store.save(insertedObjects: insertedObjects, updatedObjects: updatedObjects, deletedObjects: storeDeletedObjects, context: self)
        }

        // 4. Commit in-memory state
        for obj in inserted {
            obj._didCommit(inserted: true)
            obj._setIsInserted(false)
        }

        for obj in updated {
            obj._didCommit()
            obj._setIsUpdated(false)
        }

        for obj in deleted {
            obj._didCommit()
            _unregisterObject(obj)
        }

        insertedObjects = Set()
        updatedObjects = Set()
        deletedObjects = Set()
        _remotelyDeletedObjects = Set()

        // 5. didSave hooks and notification
        for obj in inserted { obj.didSave() }
        for obj in updated  { obj.didSave() }
        for obj in deleted  { obj.didSave() }

        #if os(WASI)
        // wasm Foundation only ships the typed-message NotificationCenter API.
        // TODO(wasm): replace with a WASI-compatible did-save event mechanism
        #else
        NotificationCenter.default.post(name: .NSManagedObjectContextDidSave, object: self, userInfo: [
            NSInsertedObjectsKey: inserted,
            NSUpdatedObjectsKey: updated,
            NSDeletedObjectsKey: deleted,
        ])
        #endif
    }
    
    // entity name -> object URI -> shared registry box (one box per object,
    // shared with objectsByID and every superentity bucket)
    var objectsByEntityName: [ String: [String: MIORegisteredObjectBox] ] = [:]

    /// Live objects registered under an entity name; dead weak boxes found on
    /// the way are compacted out of every registry bucket.
    func _liveObjects(forEntityName entityName: String) -> [NSManagedObject] {
        guard let boxes = objectsByEntityName[entityName] else { return [] }

        var live: [NSManagedObject] = []
        live.reserveCapacity(boxes.count)
        var dead: [String] = []

        for (uri, box) in boxes {
            if let object = box.object { live.append(object) }
            else { dead.append(uri) }
        }

        for uri in dead {
            objectsByID.removeValue(forKey: uri)
            for name in objectsByEntityName.keys { objectsByEntityName[name]?.removeValue(forKey: uri) }
        }

        return live
    }

    func _registerObject(_ object: NSManagedObject, notifyStore:Bool = true) {

        let key = object.objectID.uriString
        if let existing = objectsByID[key], existing.object != nil {
            Log.trace("Trying to register a managed object that has already been registered")
            return
        }

        let box = MIORegisteredObjectBox(object, retained: retainsRegisteredObjects)
        objectsByID[key] = box

        _registerBox(box, uri: key, entity: object.entity)

        if notifyStore == false { return }

        if object.objectID.persistentStore is NSIncrementalStore {
            let store = object.objectID.persistentStore as! NSIncrementalStore
            store.managedObjectContextDidRegisterObjects(with:[object.objectID])
        }
    }

    func _registerBox(_ box: MIORegisteredObjectBox, uri: String, entity: NSEntityDescription) {
        objectsByEntityName[entity.name!, default: [:]][uri] = box

        if entity.superentity != nil {
            _registerBox(box, uri: uri, entity: entity.superentity!)
        }
    }

    func _unregisterObject(_ object: NSManagedObject, notifyStore:Bool = true) {

        let key = object.objectID.uriString
        if objectsByID.removeValue(forKey: key) == nil {
            Log.trace("Trying to unregister a managed object that has not been registered")
            return
        }

        _unregisterObjectForEntityName(object, object.entity)

        if notifyStore == false { return }

        if object.objectID.persistentStore is NSIncrementalStore {
            let store = object.objectID.persistentStore as! NSIncrementalStore
            store.managedObjectContextDidUnregisterObjects(with:[object.objectID])
        }
    }

    func _unregisterObjectForEntityName(_ object: NSManagedObject, _ entity:NSEntityDescription) {
        objectsByEntityName[entity.name!]?.removeValue(forKey: object.objectID.uriString)

        if entity.superentity != nil {
            _unregisterObjectForEntityName(object, entity.superentity!)
        }
    }
    
    open func reset() {
                        
        var idsByStore:[String:Set<NSManagedObjectID>] = [:]
        for ps in persistentStoreCoordinator!.persistentStores {
            idsByStore[ps.identifier] = Set<NSManagedObjectID>()
        }

        for entityName in objectsByEntityName.keys {
            for o in _liveObjects(forEntityName: entityName) {
                idsByStore[o.objectID.persistentStore!.identifier]!.insert(o.objectID)
                _unregisterObject(o, notifyStore: false)
            }
        }

        for ps in persistentStoreCoordinator!.persistentStores {
            if ps is NSIncrementalStore {
                let obj_ids = idsByStore[ps.identifier]!
                (ps as! NSIncrementalStore).managedObjectContextDidUnregisterObjects(with:Array(obj_ids))
            }
        }
    }
    
    open func rollback() {
        // Discard every pending change. Objects deleted in this session come
        // back (their delete propagation lives in other objects' pending
        // changes, which are discarded too); inserted objects leave the
        // context entirely.
        for obj in insertedObjects {
            obj._changedValues = [:]
            obj._setIsInserted(false)
            _unregisterObject(obj)
        }

        for obj in updatedObjects {
            obj._changedValues = [:]
            obj._unresolvedRelationshipKeys = Set()
            obj._setIsUpdated(false)
            obj.setIsFault(true)
        }

        for obj in deletedObjects {
            obj._changedValues = [:]
            obj._unresolvedRelationshipKeys = Set()
            obj._isDeleted = false
            obj.setIsFault(true)
        }

        insertedObjects = Set()
        updatedObjects = Set()
        deletedObjects = Set()
        _remotelyDeletedObjects = Set()
    }
    
    
}


#endif

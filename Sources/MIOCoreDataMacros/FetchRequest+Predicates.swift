//
//  FetchRequest+Predicates.swift
//
//  Created by MIO Research Labs on 2026.
//

#if canImport(SwiftUI) && canImport(CoreData)

import SwiftUI
import CoreData

@available(macOS 14, iOS 17, tvOS 17, watchOS 10, visionOS 1, *)
extension FetchRequest where Result: NSManagedObject
{
    @MainActor
    public init(
        sortDescriptors: [SortDescriptor<Result>],
        predicates: [Predicate<Result>],
        relationshipKeyPathsForPrefetching: [String],
        animation: Animation?
    )
    {
        let request: NSFetchRequest<Result> = MakeMIOFetchRequest(sortDescriptors: sortDescriptors, predicates: predicates, relationshipKeyPathsForPrefetching: relationshipKeyPathsForPrefetching)

        self.init(fetchRequest: request, animation: animation)
    }
}

// MARK: - Request

@available(macOS 14, iOS 17, tvOS 17, watchOS 10, visionOS 1, *)
func MakeMIOFetchRequest<Result: NSManagedObject>(
    sortDescriptors: [SortDescriptor<Result>],
    predicates: [Predicate<Result>],
    relationshipKeyPathsForPrefetching: [String]
) -> NSFetchRequest<Result>
{
    let request_type = MIOFetchRequestConfiguration.swiftUIRequestType
    let request = unsafeDowncast(request_type.init(entityName: String(describing: Result.self)), to: NSFetchRequest<Result>.self)

    request.sortDescriptors = sortDescriptors.map { NSSortDescriptor($0) }
    request.relationshipKeyPathsForPrefetching = relationshipKeyPathsForPrefetching

    if predicates.isEmpty == false {
        request.predicate = NSCompoundPredicate(type: .and, subpredicates: predicates.map { _ns_predicate(from: $0) })
    }

    return request
}

@available(macOS 14, iOS 17, tvOS 17, watchOS 10, visionOS 1, *)
private func _ns_predicate<Result: NSManagedObject>(from predicate: Predicate<Result>) -> NSPredicate
{
    if let ns_predicate = NSPredicate(predicate) { return ns_predicate }

    assertionFailure("A predicate for \(Result.self) cannot be converted to NSPredicate")
    return NSPredicate(value: false)
}

#endif

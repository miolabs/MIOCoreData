//
//  MIOFetchRequest.swift
//
//  Created by MIO Research Labs on 2026.
//

#if canImport(SwiftUI) && canImport(CoreData)

import SwiftUI
import CoreData

// MARK: - Property macro

/// A SwiftUI fetch request with everything `@FetchRequest` leaves out: `#Predicate` predicates and
/// the relationships to prefetch, written as key paths.
///
///     @MIOFetchRequest<Product>(
///         sortDescriptors: [SortDescriptor(\.name)],
///         predicate: #Predicate { $0.deletedAt == nil },
///         relationships: [\.image, \.defaultProductFormat?.format],
///         animation: .default
///     )
///     var products: FetchedResults<Product>
///
/// `predicate` takes one predicate and `predicates` any number of them, joined with AND.
///
/// `relationships` must be an array literal of key paths. Each one becomes the dotted string that
/// `relationshipKeyPathsForPrefetching` expects, so `\.defaultProductFormat?.format` is sent as
/// `"defaultProductFormat.format"`.
@available(macOS 14, iOS 17, tvOS 17, watchOS 10, visionOS 1, *)
@attached(peer, names: prefixed(_fetched_))
@attached(accessor)
public macro MIOFetchRequest<Result: NSManagedObject>(
    sortDescriptors: [SortDescriptor<Result>] = [],
    predicate: Predicate<Result>? = nil,
    predicates: [Predicate<Result>] = [],
    relationships: [PartialKeyPath<Result>] = [],
    animation: Animation? = nil
) = #externalMacro(module: "MIOCoreDataMacrosPlugin", type: "MIOFetchRequestMacro")

// MARK: - Expression macro

/// Builds the `FetchRequest` as a value, for requests that depend on values only known at run time.
/// The view declares `@FetchRequest var products: FetchedResults<Product>` and receives it.
///
///     let request: FetchRequest<Product> = #MIOFetchRequest(
///         sortDescriptors: [SortDescriptor(\.name)],
///         predicates: predicates,
///         relationships: [\.image]
///     )
@available(macOS 14, iOS 17, tvOS 17, watchOS 10, visionOS 1, *)
@freestanding(expression)
public macro MIOFetchRequest<Result: NSManagedObject>(
    sortDescriptors: [SortDescriptor<Result>] = [],
    predicate: Predicate<Result>? = nil,
    predicates: [Predicate<Result>] = [],
    relationships: [PartialKeyPath<Result>] = [],
    animation: Animation? = nil
) -> FetchRequest<Result> = #externalMacro(module: "MIOCoreDataMacrosPlugin", type: "MIOFetchRequestMacro")

#endif

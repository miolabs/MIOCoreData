//
//  FetchRequestPredicatesTests.swift
//
//  Created by MIO Research Labs on 2026.
//

#if canImport(SwiftUI) && canImport(CoreData)

import CoreData
import XCTest
@testable import MIOCoreDataMacros

@objc(FetchRequestTestProduct)
final class FetchRequestTestProduct: NSManagedObject
{
    @NSManaged var name: String
    @NSManaged var deletedAt: Date?
}

final class FetchRequestTestRequest: NSFetchRequest<NSManagedObject>
{
}

@available(macOS 14, iOS 17, tvOS 17, watchOS 10, visionOS 1, *)
final class FetchRequestPredicatesTests: XCTestCase
{
    override func tearDown()
    {
        MIOFetchRequestConfiguration.swiftUIRequestType = NSFetchRequest<NSManagedObject>.self
        super.tearDown()
    }

    func testRequestIsForTheEntityNamedAsTheClass()
    {
        let request: NSFetchRequest<FetchRequestTestProduct> = MakeMIOFetchRequest(sortDescriptors: [], predicates: [], relationshipKeyPathsForPrefetching: [])

        XCTAssertEqual(request.entityName, "FetchRequestTestProduct")
    }

    func testSortDescriptorsAreConverted()
    {
        let request: NSFetchRequest<FetchRequestTestProduct> = MakeMIOFetchRequest(
            sortDescriptors: [SortDescriptor(\.name), SortDescriptor(\.deletedAt, order: .reverse)],
            predicates: [],
            relationshipKeyPathsForPrefetching: []
        )

        XCTAssertEqual(request.sortDescriptors?.map(\.key), ["name", "deletedAt"])
        XCTAssertEqual(request.sortDescriptors?.map(\.ascending), [true, false])
    }

    func testRelationshipsArePassedAsGiven()
    {
        let request: NSFetchRequest<FetchRequestTestProduct> = MakeMIOFetchRequest(sortDescriptors: [], predicates: [], relationshipKeyPathsForPrefetching: ["image", "defaultProductFormat.format"])

        XCTAssertEqual(request.relationshipKeyPathsForPrefetching, ["image", "defaultProductFormat.format"])
    }

    func testNoPredicatesLeavesThePredicateEmpty()
    {
        let request: NSFetchRequest<FetchRequestTestProduct> = MakeMIOFetchRequest(sortDescriptors: [], predicates: [], relationshipKeyPathsForPrefetching: [])

        XCTAssertNil(request.predicate)
    }

    func testPredicatesAreJoinedWithAnd() throws
    {
        let request: NSFetchRequest<FetchRequestTestProduct> = MakeMIOFetchRequest(
            sortDescriptors: [],
            predicates: [#Predicate { $0.deletedAt == nil }, #Predicate { $0.name == "DAIKIRI" }],
            relationshipKeyPathsForPrefetching: []
        )

        let compound = try XCTUnwrap(request.predicate as? NSCompoundPredicate)

        XCTAssertEqual(compound.compoundPredicateType, .and)
        XCTAssertEqual(compound.subpredicates.count, 2)
        XCTAssertTrue(compound.predicateFormat.contains("deletedAt == nil"), compound.predicateFormat)
        XCTAssertTrue(compound.predicateFormat.contains("name == \"DAIKIRI\""), compound.predicateFormat)
    }

    func testRequestIsOfTheConfiguredType()
    {
        MIOFetchRequestConfiguration.swiftUIRequestType = FetchRequestTestRequest.self

        let request: NSFetchRequest<FetchRequestTestProduct> = MakeMIOFetchRequest(sortDescriptors: [], predicates: [], relationshipKeyPathsForPrefetching: [])

        XCTAssertTrue((request as AnyObject) is FetchRequestTestRequest)
    }

    func testRequestIsPlainByDefault()
    {
        let request: NSFetchRequest<FetchRequestTestProduct> = MakeMIOFetchRequest(sortDescriptors: [], predicates: [], relationshipKeyPathsForPrefetching: [])

        XCTAssertFalse((request as AnyObject) is FetchRequestTestRequest)
    }
}

#endif

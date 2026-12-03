//
//  MIOFetchRequestMacroTests.swift
//
//  Created by MIO Research Labs on 2026.
//

import SwiftSyntaxMacros
import SwiftSyntaxMacrosTestSupport
import XCTest

#if canImport(MIOCoreDataMacrosPlugin)
import MIOCoreDataMacrosPlugin

let fetchRequestMacros: [String: Macro.Type] = [
    "MIOFetchRequest": MIOFetchRequestMacro.self,
]

final class MIOFetchRequestMacroTests: XCTestCase
{
    func testAttachedWithEveryArgument()
    {
        assertMacroExpansion(
            """
            struct ProductsView {
                @MIOFetchRequest<Product>(sortDescriptors: [SortDescriptor(\\.name)], predicate: active, relationships: [\\.image, \\.defaultProductFormat?.format], animation: .default)
                var products: FetchedResults<Product>
            }
            """,
            expandedSource: """
            struct ProductsView {
                var products: FetchedResults<Product> {
                    get {
                        _fetched_products.wrappedValue
                    }
                }

                private var _fetched_products = SwiftUI.FetchRequest<Product>(sortDescriptors: [SortDescriptor(\\.name)], predicates: [active], relationshipKeyPathsForPrefetching: ["image", "defaultProductFormat.format"], animation: .default)
            }
            """,
            macros: fetchRequestMacros
        )
    }

    func testAttachedWithoutArguments()
    {
        assertMacroExpansion(
            """
            struct ProductsView {
                @MIOFetchRequest
                var products: SwiftUI.FetchedResults<Product>
            }
            """,
            expandedSource: """
            struct ProductsView {
                var products: SwiftUI.FetchedResults<Product> {
                    get {
                        _fetched_products.wrappedValue
                    }
                }

                private var _fetched_products = SwiftUI.FetchRequest<Product>(sortDescriptors: [], predicates: [], relationshipKeyPathsForPrefetching: [], animation: nil)
            }
            """,
            macros: fetchRequestMacros
        )
    }

    func testExpressionWithPredicateArray()
    {
        assertMacroExpansion(
            """
            let request: FetchRequest<Product> = #MIOFetchRequest(sortDescriptors: [SortDescriptor(\\.name)], predicates: predicates, relationships: [\\Product.image!.owner])
            """,
            expandedSource: """
            let request: FetchRequest<Product> = SwiftUI.FetchRequest(sortDescriptors: [SortDescriptor(\\.name)], predicates: predicates, relationshipKeyPathsForPrefetching: ["image.owner"], animation: nil)
            """,
            macros: fetchRequestMacros
        )
    }

    func testExpressionKeepsTheGenericArgument()
    {
        assertMacroExpansion(
            """
            let request = #MIOFetchRequest<Product>(predicate: active)
            """,
            expandedSource: """
            let request = SwiftUI.FetchRequest<Product>(sortDescriptors: [], predicates: [active], relationshipKeyPathsForPrefetching: [], animation: nil)
            """,
            macros: fetchRequestMacros
        )
    }

    func testPredicateAndPredicatesAreJoined()
    {
        assertMacroExpansion(
            """
            let request = #MIOFetchRequest<Product>(predicate: active, predicates: others)
            """,
            expandedSource: """
            let request = SwiftUI.FetchRequest<Product>(sortDescriptors: [], predicates: [active] + others, relationshipKeyPathsForPrefetching: [], animation: nil)
            """,
            macros: fetchRequestMacros
        )
    }

    func testRelationshipsMustBeAnArrayLiteral()
    {
        assertMacroExpansion(
            """
            let request = #MIOFetchRequest<Product>(relationships: paths)
            """,
            expandedSource: """
            let request = #MIOFetchRequest<Product>(relationships: paths)
            """,
            diagnostics: [
                DiagnosticSpec(message: "'relationships' must be an array literal of key paths, such as [\\.image, \\.category?.parent]", line: 1, column: 15)
            ],
            macros: fetchRequestMacros
        )
    }

    func testRelationshipWithASubscriptIsRejected()
    {
        assertMacroExpansion(
            """
            let request = #MIOFetchRequest<Product>(relationships: [\\.formats[0]])
            """,
            expandedSource: """
            let request = #MIOFetchRequest<Product>(relationships: [\\.formats[0]])
            """,
            diagnostics: [
                DiagnosticSpec(message: "'\\.formats[0]' is not a key path made only of properties", line: 1, column: 15)
            ],
            macros: fetchRequestMacros
        )
    }

    func testAttachedNeedsFetchedResults()
    {
        assertMacroExpansion(
            """
            struct ProductsView {
                @MIOFetchRequest
                var products: [Product]
            }
            """,
            expandedSource: """
            struct ProductsView {
                var products: [Product] {
                    get {
                        _fetched_products.wrappedValue
                    }
                }
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "@MIOFetchRequest goes on a property typed FetchedResults with no initial value, such as 'var products: FetchedResults<Product>'", line: 2, column: 5)
            ],
            macros: fetchRequestMacros
        )
    }
}
#endif

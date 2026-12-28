//
//  MIOFetchRequestError.swift
//
//  Created by MIO Research Labs on 2026.
//

enum MIOFetchRequestError: Error, CustomStringConvertible
{
    case unknownArgument(String)
    case relationshipsNotAnArrayLiteral
    case relationshipNotAKeyPath(String)
    case notATypedProperty

    var description: String
    {
        switch self {
        case .unknownArgument(let label): "MIOFetchRequest does not take an argument labeled '\(label)'"
        case .relationshipsNotAnArrayLiteral: "'relationships' must be an array literal of key paths, such as [\\.image, \\.category?.parent]"
        case .relationshipNotAKeyPath(let source): "'\(source)' is not a key path made only of properties"
        case .notATypedProperty: "@MIOFetchRequest goes on a property typed FetchedResults with no initial value, such as 'var products: FetchedResults<Product>'"
        }
    }
}

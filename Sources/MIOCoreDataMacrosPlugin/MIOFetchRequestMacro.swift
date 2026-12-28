//
//  MIOFetchRequestMacro.swift
//
//  Created by MIO Research Labs on 2026.
//

import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

public struct MIOFetchRequestMacro
{
    static let peerPrefix = "_fetched_"

    // MARK: - Arguments

    struct Arguments
    {
        var sortDescriptors = "[]"
        var predicate: String?
        var predicates: String?
        var relationships = "[]"
        var animation = "nil"

        var joinedPredicates: String
        {
            switch (predicate, predicates) {
            case (let predicate?, let predicates?): "[\(predicate)] + \(predicates)"
            case (let predicate?, nil): "[\(predicate)]"
            case (nil, let predicates?): predicates
            case (nil, nil): "[]"
            }
        }

        var request: String { "sortDescriptors: \(sortDescriptors), predicates: \(joinedPredicates), relationshipKeyPathsForPrefetching: \(relationships), animation: \(animation)" }
    }

    static func arguments(from list: LabeledExprListSyntax?) throws -> Arguments
    {
        var arguments = Arguments()

        for argument in list ?? []
        {
            let expression = argument.expression.trimmed

            switch argument.label?.text {
            case "sortDescriptors": arguments.sortDescriptors = expression.description
            case "predicate": arguments.predicate = expression.description
            case "predicates": arguments.predicates = expression.description
            case "relationships": arguments.relationships = try _relationship_paths(from: expression)
            case "animation": arguments.animation = expression.description
            default: throw MIOFetchRequestError.unknownArgument(argument.label?.text ?? "_")
            }
        }

        return arguments
    }

    // MARK: - Relationship key paths

    private static func _relationship_paths(from expression: ExprSyntax) throws -> String
    {
        guard let array = expression.as(ArrayExprSyntax.self) else { throw MIOFetchRequestError.relationshipsNotAnArrayLiteral }

        let paths = try array.elements.map { try _relationship_path(from: $0.expression) }

        return "[" + paths.map { "\"\($0)\"" }.joined(separator: ", ") + "]"
    }

    private static func _relationship_path(from expression: ExprSyntax) throws -> String
    {
        guard let key_path = expression.as(KeyPathExprSyntax.self) else { throw MIOFetchRequestError.relationshipNotAKeyPath(expression.trimmedDescription) }

        var names: [String] = []

        for component in key_path.components
        {
            if let property = component.component.as(KeyPathPropertyComponentSyntax.self) {
                names.append(property.declName.baseName.text)
            }
            else if component.component.is(KeyPathOptionalComponentSyntax.self) {
                continue
            }
            else {
                throw MIOFetchRequestError.relationshipNotAKeyPath(expression.trimmedDescription)
            }
        }

        guard names.isEmpty == false else { throw MIOFetchRequestError.relationshipNotAKeyPath(expression.trimmedDescription) }

        return names.joined(separator: ".")
    }
}

// MARK: - Expression macro

extension MIOFetchRequestMacro: ExpressionMacro
{
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in context: some MacroExpansionContext
    ) throws -> ExprSyntax
    {
        let generic_arguments = node.genericArgumentClause?.trimmedDescription ?? ""
        let arguments = try arguments(from: node.argumentList)

        return "SwiftUI.FetchRequest\(raw: generic_arguments)(\(raw: arguments.request))"
    }
}

// MARK: - Property macro, storage

extension MIOFetchRequestMacro: PeerMacro
{
    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax]
    {
        guard let property = _property(of: declaration) else { throw MIOFetchRequestError.notATypedProperty }

        let arguments = try arguments(from: node.arguments?.as(LabeledExprListSyntax.self))

        return ["private var \(raw: peerPrefix)\(raw: property.name) = SwiftUI.FetchRequest<\(property.result)>(\(raw: arguments.request))"]
    }

    private static func _property(of declaration: some DeclSyntaxProtocol) -> (name: String, result: TypeSyntax)?
    {
        guard let variable = declaration.as(VariableDeclSyntax.self), variable.bindings.count == 1 else { return nil }
        guard let binding = variable.bindings.first, binding.initializer == nil, binding.accessorBlock == nil else { return nil }
        guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { return nil }
        guard let result = _fetched_result(of: binding.typeAnnotation?.type) else { return nil }

        return (name, result)
    }

    private static func _fetched_result(of type: TypeSyntax?) -> TypeSyntax?
    {
        let generic_arguments: GenericArgumentClauseSyntax?

        if let identifier = type?.as(IdentifierTypeSyntax.self), identifier.name.text == "FetchedResults" {
            generic_arguments = identifier.genericArgumentClause
        }
        else if let member = type?.as(MemberTypeSyntax.self), member.name.text == "FetchedResults" {
            generic_arguments = member.genericArgumentClause
        }
        else {
            generic_arguments = nil
        }

        guard let arguments = generic_arguments?.arguments, arguments.count == 1 else { return nil }

        return arguments.first?.argument.trimmed
    }
}

// MARK: - Property macro, getter

extension MIOFetchRequestMacro: AccessorMacro
{
    public static func expansion(
        of node: AttributeSyntax,
        providingAccessorsOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [AccessorDeclSyntax]
    {
        guard let variable = declaration.as(VariableDeclSyntax.self) else { return [] }
        guard let name = variable.bindings.first?.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { return [] }

        return ["get { \(raw: peerPrefix)\(raw: name).wrappedValue }"]
    }
}

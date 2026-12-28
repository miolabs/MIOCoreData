//
//  MIOCoreDataMacrosPlugin.swift
//
//  Created by MIO Research Labs on 2026.
//

import SwiftCompilerPlugin
import SwiftSyntaxMacros

@main
struct MIOCoreDataMacrosPlugin: CompilerPlugin
{
    let providingMacros: [Macro.Type] = [
        MIOFetchRequestMacro.self
    ]
}

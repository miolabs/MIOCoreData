//
//  MIOFetchRequestConfiguration.swift
//
//  Created by MIO Research Labs on 2026.
//

#if canImport(SwiftUI) && canImport(CoreData)

import CoreData

public enum MIOFetchRequestConfiguration
{
    nonisolated(unsafe) public static var swiftUIRequestType: NSFetchRequest<NSManagedObject>.Type = NSFetchRequest<NSManagedObject>.self
}

#endif

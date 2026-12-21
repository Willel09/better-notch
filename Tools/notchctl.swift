// Usage: swift Tools/notchctl.swift open:media | collapse | enable:<id> | disable:<id> | settings:<id>
import Foundation
DistributedNotificationCenter.default().postNotificationName(.init("app.betternotch.debug"), object: CommandLine.arguments.dropFirst().first ?? "collapse", deliverImmediately: true)

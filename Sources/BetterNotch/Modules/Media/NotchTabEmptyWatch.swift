import SwiftUI
import Combine

/// Posts `.notchTabContentChanged` whenever a module's computed `preferredHeight` changes.
@MainActor
enum NotchHeightWatch {
    static func make(moduleID: String, height: @escaping @MainActor () -> CGFloat,
                     publishers: [AnyPublisher<Void, Never>]) -> AnyCancellable {
        var last = height()
        return Publishers.MergeMany(publishers)
            .receive(on: DispatchQueue.main)
            .sink { _ in
                MainActor.assumeIsolated {
                    let now = height()
                    guard abs(now - last) > 0.5 else { return }
                    last = now
                    NotificationCenter.default.post(name: .notchTabContentChanged, object: moduleID)
                }
            }
    }
}

/// Posts `.notchTabContentChanged` whenever a module's `tabIsEmpty` flips, so the tab bar can hide/show it.
@MainActor
enum NotchTabEmptyWatch {
    static func make(moduleID: String, isEmpty: @escaping @MainActor () -> Bool,
                     publishers: [AnyPublisher<Void, Never>]) -> AnyCancellable {
        var last = isEmpty()
        NotificationCenter.default.post(name: .notchTabContentChanged, object: moduleID)
        return Publishers.MergeMany(publishers)
            .receive(on: DispatchQueue.main)
            .sink { _ in
                MainActor.assumeIsolated {
                    let now = isEmpty()
                    guard now != last else { return }
                    last = now
                    NotificationCenter.default.post(name: .notchTabContentChanged, object: moduleID)
                }
            }
    }
}

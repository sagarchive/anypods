#if os(macOS)
import Foundation
import Observation
import AnyPodsCore

/// Persists user-saved per-device `HeadphoneScene` presets in `UserDefaults`.
@MainActor
@Observable
final class SceneStore {
    private static let storageKey = "hh.scenes.v1"

    private let defaults: UserDefaults
    private(set) var library: SceneLibrary

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode(SceneLibrary.self, from: data) {
            self.library = decoded
        } else {
            self.library = SceneLibrary()
        }
    }

    func scenes(for deviceKey: String) -> [HeadphoneScene] {
        library.scenes(forDevice: deviceKey)
    }

    func save(_ scene: HeadphoneScene) {
        library = library.saving(scene)
        persist()
    }

    func delete(id: UUID) {
        library = library.deleting(id: id)
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(library) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}
#endif

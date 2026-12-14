import Foundation
import PhontoCore
@testable import PhontoManager

extension AppStore {
    /// Exercise store activation without synthesizing a native mouse gesture.
    func beginReorderDrag(id: String) -> ReorderDragPayload? {
        let payload = ReorderDragPayload(id: id, token: UUID())
        guard activateReorderDrag(payload) else { return nil }
        return payload
    }
}

extension AutomationViewModel {
    func beginLocationEditing() {
        _ = beginLocationEditing(locationFormState.draft)
    }
}

extension AutomationViewModel {
    /// A ready library for tests concerned only with the scheduling lifecycle.
    @discardableResult func setCurrentPreset(_ preset: AutomationPreset) -> Task<Void, Never>? {
        let library = catalogReadyFixture(AppStore())
        library.supportsActivation = true
        library.items = Set(preset.rules.map(\.targetID)).map { id in
            let item: [String: Any] = ["id": id, "name": "Fixture", "resource_state": "ready",
                "video_path": "/synthetic/media.mov", "selection": "not_selected", "can_delete": true]
            return try! JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: item))
        }
        return setCurrentPreset(preset, in: library)
    }
}

import AppIntents

/// Action du bouton du centre de contrôle. Le fichier est compilé dans l'app et dans l'extension :
/// iOS lance l'action dans l'app, après l'avoir ouverte.
@available(iOS 18.0, *)
struct OpenCameraIntent: AppIntent {
    static let title: LocalizedStringResource = "Ouvrir Pellicule"
    static let description = IntentDescription("Ouvre l’appareil photo Pellicule.")
    static let openAppWhenRun = true
    static let isDiscoverable = false

    @MainActor func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .openCamera, object: nil)
        return .result()
    }
}

extension Notification.Name {
    static let openCamera = Notification.Name("openCamera")
}

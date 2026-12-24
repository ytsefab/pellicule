import AppIntents
import SwiftUI
import WidgetKit

@main
struct PelliculeControls: WidgetBundle {
    var body: some Widget { PelliculeControl() }
}

struct PelliculeControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.ytsefab.pellicule.ouvrir") {
            ControlWidgetButton(action: OpenCameraIntent()) {
                Label("Pellicule", systemImage: "camera.aperture")
            }
        }
        .displayName("Pellicule")
        .description("Ouvre l’appareil photo à filtres.")
    }
}

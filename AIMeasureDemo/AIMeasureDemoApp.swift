import SwiftUI

@main
struct AIMeasureDemoApp: App {
    var body: some Scene {
        WindowGroup {
            // Hosted unit tests launch the real app. Keeping its default camera
            // idle lets hardware tests own the single supported capture session.
            ContentView(
                automaticCameraActivation: ProcessInfo.processInfo.environment[
                    "XCTestConfigurationFilePath"
                ] == nil
            )
        }
    }
}

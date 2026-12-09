import SwiftUI

@main
struct BrdlyCamApp: App {
    @StateObject private var cameraManager = CameraManager()
    @StateObject private var streamServer = StreamServer()

    var body: some Scene {
        WindowGroup {
            ContentView(cameraManager: cameraManager, streamServer: streamServer)
                .preferredColorScheme(.dark)
                .onAppear {
                    cameraManager.configure()
                    streamServer.attach(cameraManager: cameraManager)
                    streamServer.start(port: 8765)
                }
        }
    }
}

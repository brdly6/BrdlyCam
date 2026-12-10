import SwiftUI
import AVFoundation
import UIKit

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if let layer = uiView.layer.sublayers?.first as? AVCaptureVideoPreviewLayer {
            layer.frame = uiView.bounds
        }
    }
}

struct ContentView: View {
    @ObservedObject var cameraManager: CameraManager
    @ObservedObject var streamServer: StreamServer

    var body: some View {
        ZStack {
            if cameraManager.isAuthorized {
                CameraPreviewView(session: cameraManager.session)
                    .ignoresSafeArea()
            } else {
                Color.black.ignoresSafeArea()
                Text("Activa el permiso de cámara en Ajustes")
                    .foregroundColor(.white)
            }

            VStack {
                HStack {
                    Label(streamServer.isRunning ? "Listo (Puerto 8765)" : "Iniciando...",
                          systemImage: "antenna.radiowaves.left.and.right")
                        .font(.caption.bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.65))
                        .foregroundColor(.white)
                        .clipShape(Capsule())

                    Spacer()

                    Text("PC: \(streamServer.clientCount)")
                        .font(.caption.bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.65))
                        .foregroundColor(streamServer.clientCount > 0 ? .green : .orange)
                        .clipShape(Capsule())
                }
                .padding()

                Spacer()
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
}

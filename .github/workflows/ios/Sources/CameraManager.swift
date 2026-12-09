import Foundation
import AVFoundation
import UIKit

final class CameraManager: NSObject, ObservableObject {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.brdly.cam.session")
    private let videoOutput = AVCaptureVideoDataOutput()

    @Published var isAuthorized = false
    @Published var lensPosition: String = "1x"
    @Published var resolutionPreset: String = "1080p60"
    @Published var flashLevel: Float = 0.0
    @Published var zoomFactor: CGFloat = 1.0

    var onJPEGFrameReady: ((Data) -> Void)?
    private var currentDevice: AVCaptureDevice?
    private var lastFrameTime: CFTimeInterval = 0
    private let minFrameInterval: CFTimeInterval = 1.0 / 30.0

    func configure() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            DispatchQueue.main.async { self.isAuthorized = true }
            setupSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { self.isAuthorized = granted }
                if granted { self.setupSession() }
            }
        default:
            DispatchQueue.main.async { self.isAuthorized = false }
        }
    }

    private func setupSession() {
        sessionQueue.async {
            self.session.beginConfiguration()
            self.session.sessionPreset = .hd1920x1080

            guard let device = self.bestCameraDevice(for: self.lensPosition),
                  let input = try? AVCaptureDeviceInput(device: device),
                  self.session.canAddInput(input) else {
                self.session.commitConfiguration()
                return
            }

            self.session.inputs.forEach { self.session.removeInput($0) }
            self.session.addInput(input)
            self.currentDevice = device

            self.videoOutput.alwaysDiscardsLateVideoFrames = true
            self.videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
            self.videoOutput.setSampleBufferDelegate(self, queue: self.sessionQueue)

            if self.session.outputs.isEmpty && self.session.canAddOutput(self.videoOutput) {
                self.session.addOutput(self.videoOutput)
            }

            if let connection = self.videoOutput.connection(with: .video) {
                if connection.isVideoStabilizationSupported {
                    connection.preferredVideoStabilizationMode = .cinematicExtended
                }
                connection.videoOrientation = .portrait
            }

            self.applyFrameRate(30)
            self.session.commitConfiguration()

            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    private func bestCameraDevice(for lens: String) -> AVCaptureDevice? {
        if lens == "0.5x",
           let ultraWide = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) {
            return ultraWide
        }
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    private func applyFrameRate(_ fps: Double) {
        guard let device = currentDevice else { return }
        do {
            try device.lockForConfiguration()
            let duration = CMTimeMake(value: 1, timescale: Int32(fps))
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
        } catch {}
    }

    func applyCommand(_ dict: [String: Any]) {
        sessionQueue.async {
            if let lens = dict["lens"] as? String, lens != self.lensPosition {
                DispatchQueue.main.async { self.lensPosition = lens }
                self.setupSession()
            }

            if let res = dict["resolution"] as? String {
                self.session.beginConfiguration()
                switch res {
                case "4k30":
                    if self.session.canSetSessionPreset(.hd4K3840x2160) {
                        self.session.sessionPreset = .hd4K3840x2160
                    }
                    self.applyFrameRate(30)
                case "1080p60":
                    if self.session.canSetSessionPreset(.hd1920x1080) {
                        self.session.sessionPreset = .hd1920x1080
                    }
                    self.applyFrameRate(60)
                default:
                    if self.session.canSetSessionPreset(.hd1920x1080) {
                        self.session.sessionPreset = .hd1920x1080
                    }
                    self.applyFrameRate(30)
                }
                self.session.commitConfiguration()
            }

            guard let device = self.currentDevice else { return }
            do {
                try device.lockForConfiguration()

                if let flashPct = dict["flash"] as? Double {
                    let level = max(0.0, min(1.0, Float(flashPct / 100.0)))
                    if device.hasTorch {
                        if level <= 0.01 {
                            device.torchMode = .off
                        } else {
                            try device.setTorchModeOn(level: level)
                        }
                    }
                    DispatchQueue.main.async { self.flashLevel = level }
                }

                if let zoomVal = dict["zoom"] as? Double {
                    let minZoom = device.minAvailableVideoZoomFactor
                    let maxZoom = min(device.activeFormat.videoMaxZoomFactor, 6.0)
                    let clamped = max(minZoom, min(maxZoom, CGFloat(zoomVal)))
                    device.videoZoomFactor = clamped
                    DispatchQueue.main.async { self.zoomFactor = clamped }
                }

                if let mode = dict["exposureMode"] as? String {
                    if mode == "auto" {
                        if device.isExposureModeSupported(.continuousAutoExposure) {
                            device.exposureMode = .continuousAutoExposure
                        }
                    } else if mode == "manual", device.isExposureModeSupported(.custom) {
                        let isoVal = Float(dict["iso"] as? Double ?? 200.0)
                        let clampedISO = max(device.activeFormat.minISO, min(device.activeFormat.maxISO, isoVal))
                        let shutterSec = dict["shutterSec"] as? Double ?? (1.0 / 30.0)
                        let duration = CMTimeMakeWithSeconds(shutterSec, preferredTimescale: 1_000_000)
                        device.setExposureModeCustom(duration: duration, iso: clampedISO, completionHandler: nil)
                    }
                }

                if let wbMode = dict["wbMode"] as? String {
                    if wbMode == "auto" {
                        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                            device.whiteBalanceMode = .continuousAutoWhiteBalance
                        }
                    } else if wbMode == "manual", device.isWhiteBalanceModeSupported(.locked) {
                        let temp = Float(dict["temperature"] as? Double ?? 5754.0)
                        let tint = Float(dict["tint"] as? Double ?? 20.0)
                        let gains = device.deviceWhiteBalanceGains(for: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: temp, tint: tint))
                        let clampedGains = AVCaptureDevice.WhiteBalanceGains(
                            redGain: max(1.0, min(device.maxWhiteBalanceGain, gains.redGain)),
                            greenGain: max(1.0, min(device.maxWhiteBalanceGain, gains.greenGain)),
                            blueGain: max(1.0, min(device.maxWhiteBalanceGain, gains.blueGain))
                        )
                        device.setWhiteBalanceModeLocked(with: clampedGains, completionHandler: nil)
                    }
                }

                device.unlockForConfiguration()
            } catch {}
        }
    }
}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        if now - lastFrameTime < minFrameInterval { return }
        lastFrameTime = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else { return }
        let uiImage = UIImage(cgImage: cgImage, scale: 1.0, orientation: .right)
        if let jpegData = uiImage.jpegData(compressionQuality: 0.72) {
            onJPEGFrameReady?(jpegData)
        }
    }
}

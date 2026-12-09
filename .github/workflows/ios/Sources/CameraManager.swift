import Foundation
import AVFoundation
import UIKit
import VideoToolbox

final class CameraManager: NSObject, ObservableObject {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.brdly.cam.session")
    private let videoOutput = AVCaptureVideoDataOutput()

    @Published var isAuthorized = false
    @Published var cameraPosition: String = "back"
    @Published var lensPosition: String = "1x"
    @Published var resolutionPreset: String = "1080p60"
    @Published var flashLevel: Float = 0.0
    @Published var zoomFactor: CGFloat = 1.0

    // Mantiene el mismo nombre para compatibilidad, pero ahora envía paquetes H.264 (Annex-B)
    var onJPEGFrameReady: ((Data) -> Void)?

    private var currentDevice: AVCaptureDevice?
    private var compressionSession: VTCompressionSession?
    private var encoderWidth: Int32 = 0
    private var encoderHeight: Int32 = 0
    private var needsKeyFrame = true
    private var targetBitrate: Int = 5_000_000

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

    func requestKeyFrame() {
        sessionQueue.async {
            self.needsKeyFrame = true
        }
    }

    private func setupSession() {
        sessionQueue.async {
            self.invalidateEncoder()
            self.session.beginConfiguration()

            if self.resolutionPreset == "4k30", self.session.canSetSessionPreset(.hd4K3840x2160) {
                self.session.sessionPreset = .hd4K3840x2160
                self.targetBitrate = 10_000_000
            } else {
                self.session.sessionPreset = .hd1920x1080
                self.targetBitrate = 5_000_000
            }

           guard let device = self.bestCameraDevice(for: self.lensPosition, position: self.cameraPosition),
                  let input = try? AVCaptureDeviceInput(device: device) else {
                self.session.commitConfiguration()
                return
            }

            self.session.inputs.forEach { self.session.removeInput($0) }
            if self.session.canAddInput(input) {
                self.session.addInput(input)
            } else {
                self.session.commitConfiguration()
                return
            }

            self.session.inputs.forEach { self.session.removeInput($0) }
            self.session.addInput(input)
            self.currentDevice = device

            self.videoOutput.alwaysDiscardsLateVideoFrames = true
            self.videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            ]
            self.videoOutput.setSampleBufferDelegate(self, queue: self.sessionQueue)

            if self.session.outputs.isEmpty && self.session.canAddOutput(self.videoOutput) {
                self.session.addOutput(self.videoOutput)
            }

            if let connection = self.videoOutput.connection(with: .video) {
                if connection.isVideoStabilizationSupported {
                    connection.preferredVideoStabilizationMode = .standard
                }
                connection.videoOrientation = .portrait
                if connection.isVideoMirroringSupported {
                    connection.isVideoMirrored = (self.cameraPosition == "front")
                }
            }

            self.applyFrameRate(self.resolutionPreset == "1080p60" ? 60 : 30)
            self.session.commitConfiguration()

            if !self.session.isRunning {
                self.session.startRunning()
            }
            self.needsKeyFrame = true
        }
    }

    private func bestCameraDevice(for lens: String, position: String) -> AVCaptureDevice? {
        if position == "front" {
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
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
            let supported = device.activeFormat.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= fps && fps <= $0.maxFrameRate
            }
            if supported {
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
            }
            device.unlockForConfiguration()
        } catch {}
    }

    private func invalidateEncoder() {
        if let comp = compressionSession {
            VTCompressionSessionInvalidate(comp)
            compressionSession = nil
        }
        encoderWidth = 0
        encoderHeight = 0
    }

    private func ensureEncoder(width: Int32, height: Int32) {
        if compressionSession != nil && encoderWidth == width && encoderHeight == height {
            return
        }
        invalidateEncoder()

        var newSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: h264OutputCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &newSession
        )

        guard status == noErr, let comp = newSession else { return }

        VTSessionSetProperty(comp, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(comp, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(comp, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(comp, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 30 as CFNumber)
        VTSessionSetProperty(comp, key: kVTCompressionPropertyKey_AverageBitRate, value: targetBitrate as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(comp)

        self.compressionSession = comp
        self.encoderWidth = width
        self.encoderHeight = height
        self.needsKeyFrame = true
    }

    fileprivate func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        var isKeyFrame = false
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            isKeyFrame = !notSync
        }

        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var annexB = Data()

        if isKeyFrame, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var spsPtr: UnsafePointer<UInt8>?
            var spsSize = 0
            var spsCount = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: &spsPtr,
                parameterSetSizeOut: &spsSize,
                parameterSetCountOut: &spsCount,
                nalUnitHeaderLengthOut: nil
            ) == noErr, let sps = spsPtr {
                annexB.append(contentsOf: startCode)
                annexB.append(sps, count: spsSize)
            }

            var ppsPtr: UnsafePointer<UInt8>?
            var ppsSize = 0
            var ppsCount = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 1,
                parameterSetPointerOut: &ppsPtr,
                parameterSetSizeOut: &ppsSize,
                parameterSetCountOut: &ppsCount,
                nalUnitHeaderLengthOut: nil
            ) == noErr, let pps = ppsPtr {
                annexB.append(contentsOf: startCode)
                annexB.append(pps, count: ppsSize)
            }
        }

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var lengthAtOffset = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        ) == kCMBlockBufferNoErr, let ptr = dataPointer else { return }

        var offset = 0
        let avccHeaderLength = 4
        while offset <= totalLength - avccHeaderLength {
            var naluLength: UInt32 = 0
            memcpy(&naluLength, ptr.advanced(by: offset), avccHeaderLength)
            naluLength = CFSwapInt32BigToHost(naluLength)
            offset += avccHeaderLength
            let len = Int(naluLength)
            if len > 0 && offset + len <= totalLength {
                annexB.append(contentsOf: startCode)
                annexB.append(Data(bytes: ptr.advanced(by: offset), count: len))
            }
            offset += len
        }

        if !annexB.isEmpty {
            onJPEGFrameReady?(annexB)
        }
    }

    func applyCommand(_ dict: [String: Any]) {
        sessionQueue.async {
            var needsReconfigure = false

            if let pos = dict["cameraPosition"] as? String, pos != self.cameraPosition {
                self.cameraPosition = pos
                DispatchQueue.main.async { self.cameraPosition = pos }
                needsReconfigure = true
            }

            if let lens = dict["lens"] as? String, lens != self.lensPosition {
                self.lensPosition = lens
                DispatchQueue.main.async { self.lensPosition = lens }
                needsReconfigure = true
            }

            if let res = dict["resolution"] as? String, res != self.resolutionPreset {
                self.resolutionPreset = res
                DispatchQueue.main.async { self.resolutionPreset = res }
                needsReconfigure = true
            }

            if needsReconfigure {
                self.setupSession()
                return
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

private func h264OutputCallback(
    outputCallbackRefCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTEncodeInfoFlags,
    sampleBuffer: CMSampleBuffer?
) {
    guard status == noErr,
          let refCon = outputCallbackRefCon,
          let sampleBuffer = sampleBuffer else { return }
    let manager = Unmanaged<CameraManager>.fromOpaque(refCon).takeUnretainedValue()
    manager.handleEncodedSampleBuffer(sampleBuffer)
}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let width = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(pixelBuffer))
        ensureEncoder(width: width, height: height)

        guard let comp = compressionSession else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)

        var frameProperties: CFDictionary? = nil
        if needsKeyFrame {
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            needsKeyFrame = false
        }

        VTCompressionSessionEncodeFrame(
            comp,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProperties,
            sourceFrameRefcon: nil,
            infoFlagsOut: nil
        )
    }
}

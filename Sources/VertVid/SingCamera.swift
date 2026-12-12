import AVFoundation
import SwiftUI
import UIKit

/// The camera and mic for Sing. Writes the take itself (instead of AVCaptureMovieFileOutput) because it needs
/// the exact clock time of the first frame, to line the song up with it.
final class SingCamera: NSObject, ObservableObject {
    struct Recording { let url: URL; let firstFrame: Double }

    let session = AVCaptureSession()
    /// Session setup; starting and stopping the camera blocks.
    private let setupQueue = DispatchQueue(label: "sing.setup")
    /// Frames, sound and the writer. Everything under "Writer state" is only touched here.
    private let dataQueue = DispatchQueue(label: "sing.data")
    private let videoOut = AVCaptureVideoDataOutput()
    private let audioOut = AVCaptureAudioDataOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var configured = false

    @Published private(set) var front = true

    // Preview and rotation (main thread).
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationWatch: [NSKeyValueObservation] = []
    private var lockRotation = false

    // Writer state.
    private enum State { case idle, preparing(URL, (Double) -> Void), ready, writing }
    private var state = State.idle
    private var writer: AVAssetWriter?
    private var videoIn: AVAssetWriterInput?
    private var audioIn: AVAssetWriterInput?
    private var firstPTS = CMTime.invalid
    private var firstHost = 0.0
    private var started: ((Double) -> Void)?

    // MARK: Camera

    /// Sets up (the first time) and starts the camera. False if there's no usable camera or mic.
    func start() async -> Bool {
        let wanted: AVCaptureDevice.Position = front ? .front : .back
        let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            setupQueue.async {
                if !self.configured { self.configured = self.configure(wanted) }
                if self.configured, !self.session.isRunning { self.session.startRunning() }
                c.resume(returning: self.configured)
            }
        }
        if ok { await MainActor.run { self.watchRotation() } }
        return ok
    }

    func stop() {
        setupQueue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    func flip() {
        front.toggle()
        let wanted: AVCaptureDevice.Position = front ? .front : .back
        setupQueue.async {
            self.session.beginConfiguration()
            let ok = self.useCamera(wanted)
            self.session.commitConfiguration()
            DispatchQueue.main.async {
                if !ok { self.front.toggle() }
                self.watchRotation()
            }
        }
    }

    private func configure(_ position: AVCaptureDevice.Position) -> Bool {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        // SingModel sets the audio session up, so a song can play (or keep playing) while the mic records.
        session.automaticallyConfiguresApplicationAudioSession = false
        session.sessionPreset = session.canSetSessionPreset(.hd1920x1080) ? .hd1920x1080 : .high
        guard useCamera(position) else { return false }
        guard let mic = AVCaptureDevice.default(for: .audio), let micInput = try? AVCaptureDeviceInput(device: mic),
              session.canAddInput(micInput), session.canAddOutput(videoOut), session.canAddOutput(audioOut) else { return false }
        session.addInput(micInput)
        videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        videoOut.setSampleBufferDelegate(self, queue: dataQueue)
        audioOut.setSampleBufferDelegate(self, queue: dataQueue)
        session.addOutput(videoOut)
        session.addOutput(audioOut)
        return true
    }

    /// Swaps the camera input; puts the old one back if the new one won't work.
    private func useCamera(_ position: AVCaptureDevice.Position) -> Bool {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
              let input = try? AVCaptureDeviceInput(device: device) else { return false }
        let old = videoInput
        if let old { session.removeInput(old) }
        guard session.canAddInput(input) else {
            if let old { session.addInput(old) }
            return false
        }
        session.addInput(input)
        videoInput = input
        return true
    }

    // MARK: Rotation

    @MainActor func attach(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        watchRotation()
    }

    /// Keeps the preview and the recorded frames upright however the phone is held.
    private func watchRotation() {
        rotationWatch = []
        guard let layer = previewLayer else { return }
        setupQueue.async {
            guard let device = self.videoInput?.device else { return }
            DispatchQueue.main.async {
                let r = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
                self.rotation = r
                self.rotationWatch = [
                    r.observe(\.videoRotationAngleForHorizonLevelPreview) { [weak self] _, _ in DispatchQueue.main.async { self?.applyRotation() } },
                    r.observe(\.videoRotationAngleForHorizonLevelCapture) { [weak self] _, _ in DispatchQueue.main.async { self?.applyRotation() } },
                ]
                self.applyRotation()
            }
        }
    }

    private func applyRotation() {
        guard let r = rotation else { return }
        let show = r.videoRotationAngleForHorizonLevelPreview, record = r.videoRotationAngleForHorizonLevelCapture
        if let c = previewLayer?.connection, c.isVideoRotationAngleSupported(show) { c.videoRotationAngle = show }
        // A take can't change shape halfway.
        guard !lockRotation else { return }
        setupQueue.async {
            if let c = self.videoOut.connection(with: .video), c.isVideoRotationAngleSupported(record) { c.videoRotationAngle = record }
        }
    }

    // MARK: Recording

    /// Starts a take. `onStart` gets the host-clock time of its first frame, on the main thread.
    func record(to url: URL, onStart: @escaping (Double) -> Void) {
        lockRotation = true
        dataQueue.async { self.state = .preparing(url, onStart) }
    }

    /// Finishes the take. Nil if nothing was recorded.
    func finish() async -> Recording? {
        let result: Recording? = await withCheckedContinuation { c in
            dataQueue.async {
                let was = self.state
                self.state = .idle
                guard case .writing = was, let w = self.writer, w.status == .writing else {
                    self.writer?.cancelWriting()
                    self.clearWriter()
                    c.resume(returning: nil)
                    return
                }
                self.videoIn?.markAsFinished()
                self.audioIn?.markAsFinished()
                let first = self.firstHost
                w.finishWriting {
                    // Even after a failure the file holds everything up to its last complete fragment.
                    c.resume(returning: Recording(url: w.outputURL, firstFrame: first))
                }
                self.clearWriter()
            }
        }
        await MainActor.run { lockRotation = false; applyRotation() }
        return result
    }

    private func clearWriter() {
        writer = nil; videoIn = nil; audioIn = nil; started = nil
        firstPTS = .invalid
    }

    /// Makes the writer for frames of this shape.
    private func prepare(_ url: URL, like frame: CMSampleBuffer) -> Bool {
        guard let w = try? AVAssetWriter(outputURL: url, fileType: .mov),
              let format = CMSampleBufferGetFormatDescription(frame) else { return false }
        // A crash or a full disk loses seconds, not the whole take.
        w.movieFragmentInterval = CMTime(value: 2, timescale: 1)
        let size = CMVideoFormatDescriptionGetDimensions(format)
        var video = videoOut.recommendedVideoSettings(forVideoCodecType: .hevc, assetWriterOutputFileType: .mov)
            ?? [AVVideoCodecKey: AVVideoCodecType.hevc]
        video[AVVideoWidthKey] = Int(size.width)
        video[AVVideoHeightKey] = Int(size.height)
        let audio = audioOut.recommendedAudioSettingsForAssetWriter(writingTo: .mov)
            ?? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1]
        let v = AVAssetWriterInput(mediaType: .video, outputSettings: video)
        let a = AVAssetWriterInput(mediaType: .audio, outputSettings: audio)
        v.expectsMediaDataInRealTime = true
        a.expectsMediaDataInRealTime = true
        guard w.canAdd(v), w.canAdd(a) else { return false }
        w.add(v)
        w.add(a)
        guard w.startWriting() else { return false }
        writer = w; videoIn = v; audioIn = a
        return true
    }
}

extension SingCamera: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let isVideo = output === videoOut
        switch state {
        case .idle:
            return
        case let .preparing(url, onStart):
            // Getting the encoder going takes a moment, so the take begins with the next frame.
            guard isVideo else { return }
            if prepare(url, like: buffer) { started = onStart; state = .ready } else { state = .idle }
        case .ready:
            guard isVideo, let w = writer else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            let host = CMClockGetHostTimeClock()
            firstPTS = pts
            firstHost = CMSyncConvertTime(pts, from: session.synchronizationClock ?? host, to: host).seconds
            w.startSession(atSourceTime: pts)
            state = .writing
            if videoIn?.isReadyForMoreMediaData == true { videoIn?.append(buffer) }
            let call = started, at = firstHost
            DispatchQueue.main.async { call?(at) }
        case .writing:
            guard let input = isVideo ? videoIn : audioIn, writer?.status == .writing, input.isReadyForMoreMediaData else { return }
            input.append(buffer)
        }
    }
}

/// The live camera picture.
struct CameraPreview: UIViewRepresentable {
    let camera: SingCamera

    func makeUIView(context: Context) -> LayerView {
        let v = LayerView()
        v.backgroundColor = .black
        v.preview.session = camera.session
        v.preview.videoGravity = .resizeAspect
        camera.attach(v.preview)
        return v
    }

    func updateUIView(_ v: LayerView, context: Context) {}

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}

import AVFoundation
import CoreImage

final class CaptureSession: NSObject, Stream, AVCaptureVideoDataOutputSampleBufferDelegate,
                            AVCaptureAudioDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let control = DispatchQueue(label: "capture.configuration")
    private let samples = DispatchQueue(label: "capture.samples", qos: .userInteractive)
    private let video = AVCaptureVideoDataOutput()
    private let audio = AVCaptureAudioDataOutput()
    private var feed: Feed?
    private var observers: [NSObjectProtocol] = []
    private var camera: AVCaptureDevice?
    private var rates: [[String: Double]]?

    func start(selection: Selection, feed: Feed, failed: @escaping (Failure) -> Void) {
        self.feed = feed
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: session, queue: .main) { _ in
                failed(Failure("INTERRUPTED", "Chromatic capture was interrupted."))
            })
        }
        control.async {
            do {
                try self.configure(selection)
                self.session.startRunning()
                guard self.session.isRunning else { throw Failure("START_FAILED", "Video did not start.") }
            } catch {
                let problem = error as? Failure ?? Failure("OPEN_FAILED", "Could not open Chromatic video.")
                DispatchQueue.main.async { failed(problem) }
            }
        }
    }

    private func configure(_ selection: Selection) throws {
        try selection.validate(in: Inventory(DeviceDiscovery().discover()))
        guard let camera = AVCaptureDevice(uniqueID: selection.video.id), camera.isConnected,
            camera.localizedName == selection.video.label else { throw Failure.invalid }
        self.camera = camera
        let input = try AVCaptureDeviceInput(device: camera)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { throw Failure.invalid }
        session.addInput(input)
        video.alwaysDiscardsLateVideoFrames = true
        video.setSampleBufferDelegate(self, queue: samples)
        guard session.canAddOutput(video) else { throw Failure.invalid }
        session.addOutput(video)
        if let microphone = selection.audio {
            guard let mic = AVCaptureDevice(uniqueID: microphone.id), mic.isConnected,
                mic.localizedName == microphone.label, mic.hasMediaType(.audio) else { throw Failure.invalid }
            let input = try AVCaptureDeviceInput(device: mic)
            guard session.canAddInput(input) else { throw Failure.invalid }
            session.addInput(input)
            audio.setSampleBufferDelegate(self, queue: samples)
            guard session.canAddOutput(audio) else { throw Failure.invalid }
            session.addOutput(audio)
        }
        let native = camera.formats.filter { format in
            let size = format.formatDescription.dimensions
            return ChromaticFormat.supports(Int(size.width), Int(size.height))
        }
        guard let fastest = native.max(by: lowerQuality) else {
            throw Failure("VIDEO_FORMAT", "Native Chromatic video is unavailable.")
        }
        try camera.lockForConfiguration()
        camera.activeFormat = fastest
        if let range = fastest.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
            camera.activeVideoMinFrameDuration = range.minFrameDuration
        }
        camera.unlockForConfiguration()
        try selection.validate(in: Inventory(DeviceDiscovery().discover()))
    }

    private func lowerQuality(_ a: AVCaptureDevice.Format, _ b: AVCaptureDevice.Format) -> Bool {
        let left = maximumRate(a).rounded(), right = maximumRate(b).rounded()
        if left != right { return left < right }
        return a.formatDescription.dimensions.width < b.formatDescription.dimensions.width
    }

    private func maximumRate(_ format: AVCaptureDevice.Format) -> Double {
        format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audio {
            feed?.audio(sample)
            return
        }
        let received = uptime()
        let time = sample.presentationTimeStamp
        guard let buffer = sample.imageBuffer, time.isNumeric, time.seconds >= 0,
            ChromaticFormat.supports(CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
        else { feed?.drop(); return }
        if rates == nil {
            rates = camera?.activeFormat.videoSupportedFrameRateRanges.prefix(8).compactMap { range in
                guard range.minFrameRate > 0, range.minFrameRate <= range.maxFrameRate,
                    range.maxFrameRate <= 1000 else { return nil }
                return ["minFps": range.minFrameRate, "maxFps": range.maxFrameRate]
            }
        }
        let observed = rates ?? []
        feed?.video(VideoFrame(image: CIImage(cvPixelBuffer: buffer), time: time, received: received,
                                  subtype: CVPixelBufferGetPixelFormatType(buffer), rates: observed,
                                  minimum: observed.compactMap { $0["maxFps"] }.max().map { 1 / $0 },
                                  maximum: observed.compactMap { $0["minFps"] }.min().map { 1 / $0 }))
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        feed?.drop()
    }

    func stop(_ released: @escaping () -> Void) {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
        control.async {
            self.audio.setSampleBufferDelegate(nil, queue: nil)
            self.video.setSampleBufferDelegate(nil, queue: nil)
            self.session.stopRunning()
            for input in self.session.inputs { self.session.removeInput(input) }
            for output in self.session.outputs { self.session.removeOutput(output) }
            self.samples.async {
                self.feed = nil
                DispatchQueue.main.async { released() }
            }
        }
    }
}

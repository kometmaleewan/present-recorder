import AVFoundation
import ScreenCaptureKit

/// รับภาพจอ ภาพกล้อง และเสียงไมค์ แล้วส่งเข้าตัวรวมภาพ / ตัวบันทึก
/// สถานะภายในทั้งหมดอยู่บน `queue`
final class CaptureEngine: NSObject {
    let queue = DispatchQueue(label: "presentrecorder.engine", qos: .userInteractive)
    private let sessionQueue = DispatchQueue(label: "presentrecorder.session")
    private let session = AVCaptureSession()
    private let compositor = Compositor()

    private var settings = OverlaySettings()
    private var stream: SCStream?
    private var screenFrame: CVPixelBuffer?
    private var cameraFrame: CVPixelBuffer?
    private var cameraEnabled = false
    private var lastCameraArrival = CMTime.zero
    private var recorder: MovieRecorder?
    private var clock = CMClockGetHostTimeClock()
    private var peak: Float = 0
    private var timer: DispatchSourceTimer?

    /// เรียกบน main thread
    var onPreview: ((CVPixelBuffer) -> Void)?
    var onAudioLevel: ((Float) -> Void)?
    var onFailure: ((String) -> Void)?

    override init() {
        super.init()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer

        NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                                               object: session, queue: .main) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.onFailure?("กล้อง/ไมค์มีปัญหา: \(error?.localizedDescription ?? "ไม่ทราบสาเหตุ")")
        }
    }

    func update(_ newSettings: OverlaySettings) {
        queue.async { self.settings = newSettings }
    }

    // MARK: - กล้องและไมค์

    func configureDevices(camera: AVCaptureDevice?, microphone: AVCaptureDevice?,
                          completion: @escaping ([String]) -> Void) {
        queue.async {
            self.cameraEnabled = camera != nil
            self.cameraFrame = nil
        }
        sessionQueue.async {
            var problems: [String] = []
            let session = self.session
            session.beginConfiguration()
            session.inputs.forEach { session.removeInput($0) }
            session.outputs.forEach { session.removeOutput($0) }

            if let camera {
                do {
                    let input = try AVCaptureDeviceInput(device: camera)
                    let output = AVCaptureVideoDataOutput()
                    output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:
                                                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
                    output.alwaysDiscardsLateVideoFrames = true
                    output.setSampleBufferDelegate(self, queue: self.queue)
                    guard session.canAddInput(input), session.canAddOutput(output) else {
                        throw RecorderError(message: "เพิ่มกล้องไม่ได้")
                    }
                    session.addInput(input)
                    session.addOutput(output)
                    if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
                } catch {
                    problems.append("เปิดกล้องไม่ได้: \(error.localizedDescription)")
                }
            }

            if let microphone {
                do {
                    let input = try AVCaptureDeviceInput(device: microphone)
                    let output = AVCaptureAudioDataOutput()
                    output.audioSettings = [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: 48_000,
                        AVNumberOfChannelsKey: 1,
                        AVLinearPCMBitDepthKey: 16,
                        AVLinearPCMIsFloatKey: false,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false,
                    ]
                    output.setSampleBufferDelegate(self, queue: self.queue)
                    guard session.canAddInput(input), session.canAddOutput(output) else {
                        throw RecorderError(message: "เพิ่มไมค์ไม่ได้")
                    }
                    session.addInput(input)
                    session.addOutput(output)
                } catch {
                    problems.append("เปิดไมค์ไม่ได้: \(error.localizedDescription)")
                }
            }

            session.commitConfiguration()
            if session.inputs.isEmpty {
                if session.isRunning { session.stopRunning() }
            } else if !session.isRunning {
                session.startRunning()
            }
            DispatchQueue.main.async { completion(problems) }
        }
    }

    func shutdown() {
        sessionQueue.sync { if session.isRunning { session.stopRunning() } }
    }

    // MARK: - หน้าจอ

    func startScreen(displayID: CGDirectDisplayID) async throws {
        await stopScreen()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == displayID })
                ?? content.displays.first else {
            throw RecorderError(message: "ไม่พบหน้าจอ")
        }
        // ตัดหน้าต่างของโปรแกรมนี้ออกจากภาพ จะได้ไม่เห็นตัวอย่างซ้อนกันไม่รู้จบ
        let ownApps = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])

        let configuration = SCStreamConfiguration()
        configuration.width = Int(Compositor.canvas.width)
        configuration.height = Int((Compositor.canvas.width * CGFloat(display.height)
                                    / CGFloat(display.width) / 2).rounded()) * 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.showsCursor = true
        configuration.queueDepth = 5

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        queue.sync { self.stream = stream }
    }

    func stopScreen() async {
        let old: SCStream? = queue.sync {
            let old = self.stream
            self.stream = nil
            self.screenFrame = nil
            return old
        }
        try? await old?.stopCapture()
    }

    // MARK: - บันทึก

    var hasScreenFrame: Bool { queue.sync { screenFrame != nil } }
    var hasCameraFrame: Bool { queue.sync { cameraFrame != nil } }

    func startRecording(to url: URL, includeAudio: Bool) throws {
        let sessionClock = session.synchronizationClock
        try queue.sync {
            let recorder = try MovieRecorder(outputURL: url, includeAudio: includeAudio)
            // เวลาของเฟรมกล้องและเสียงอ้างอิงนาฬิกาของ capture session จึงใช้เรือนเดียวกันเพื่อให้ปากตรงเสียง
            self.clock = sessionClock ?? CMClockGetHostTimeClock()
            self.peak = 0
            self.recorder = recorder
        }
    }

    /// completion คืนผลการบันทึก และระดับเสียงสูงสุด (0...1) ที่ได้ยินตลอดคลิป
    func stopRecording(completion: @escaping (Result<RecordingResult, Error>, Float) -> Void) {
        queue.async {
            guard let recorder = self.recorder else { return }
            self.recorder = nil
            let peak = self.peak
            recorder.finish { result in
                DispatchQueue.main.async { completion(result, peak) }
            }
        }
    }

    private func tick() {
        // ปกติเฟรมกล้องเป็นตัวกำหนดจังหวะ ตัวจับเวลานี้ทำงานแทนเมื่อไม่มีกล้องหรือกล้องหยุดส่งภาพ
        let sinceCamera = (CMClockGetTime(CMClockGetHostTimeClock()) - lastCameraArrival).seconds
        if cameraEnabled && sinceCamera < 0.15 { return }
        emit(at: CMClockGetTime(clock))
    }

    private func emit(at time: CMTime) {
        guard let frame = compositor.compose(screen: screenFrame, camera: cameraFrame, settings: settings) else { return }
        if let recorder {
            recorder.appendVideo(frame, at: time)
            if let error = recorder.failure {
                let message = "บันทึกไฟล์ล้มเหลว: \(error.localizedDescription)"
                DispatchQueue.main.async { self.onFailure?(message) }
            }
        }
        DispatchQueue.main.async { self.onPreview?(frame) }
    }

    private func level(of sample: CMSampleBuffer) -> Float {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return 0 }
        var data = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(block) / 2)
        let status = data.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else { return 0 }
        return data.reduce(Float(0)) { max($0, abs(Float($1)) / 32768) }
    }
}

extension CaptureEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput {
            guard cameraEnabled, let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            cameraFrame = image
            lastCameraArrival = CMClockGetTime(CMClockGetHostTimeClock())
            emit(at: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        } else {
            recorder?.appendAudio(sampleBuffer)
            let value = level(of: sampleBuffer)
            if recorder != nil { peak = max(peak, value) }
            DispatchQueue.main.async { self.onAudioLevel?(value) }
        }
    }
}

extension CaptureEngine: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        screenFrame = image
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async {
            guard stream === self.stream else { return }
            self.stream = nil
            self.screenFrame = nil
            DispatchQueue.main.async {
                self.onFailure?("การจับภาพหน้าจอหยุด: \(error.localizedDescription)")
            }
        }
    }
}

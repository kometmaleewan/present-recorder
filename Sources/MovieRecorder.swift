import AVFoundation

struct RecorderError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct RecordingResult {
    let url: URL
    let seconds: Double
    let videoFrames: Int
    let audioBuffers: Int
}

/// เขียนวิดีโอ H.264 + เสียง AAC
/// ระหว่างอัดเขียนเป็น .mov แบบแบ่งช่วง (ถ้าโปรแกรมดับ ไฟล์ส่วนที่อัดแล้วยังเปิดได้)
/// พอหยุดอัดจึงแปลงเป็น .mp4 โดยไม่เข้ารหัสใหม่
/// ทุกเมธอดต้องเรียกจากคิวเดียวกัน
final class MovieRecorder {
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput?
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let temporaryURL: URL
    private let finalURL: URL

    private var startTime: CMTime?
    private(set) var lastVideoTime = CMTime.invalid
    private(set) var videoFrames = 0
    private(set) var audioBuffers = 0

    var failure: Error? { writer.status == .failed ? writer.error : nil }

    init(outputURL: URL, includeAudio: Bool) throws {
        finalURL = outputURL
        temporaryURL = outputURL.deletingPathExtension().appendingPathExtension("recording.mov")
        writer = try AVAssetWriter(outputURL: temporaryURL, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

        let width = Int(Compositor.canvas.width)
        let height = Int(Compositor.canvas.height)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 8_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ])
        video.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        writer.add(video)

        if includeAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 128_000,
            ])
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            audio = input
        } else {
            audio = nil
        }

        guard writer.startWriting() else {
            throw writer.error ?? RecorderError(message: "เริ่มเขียนไฟล์ไม่ได้")
        }
    }

    func appendVideo(_ buffer: CVPixelBuffer, at time: CMTime) {
        guard writer.status == .writing else { return }
        if startTime == nil {
            writer.startSession(atSourceTime: time)
            startTime = time
        } else if time <= lastVideoTime {
            return
        }
        if video.isReadyForMoreMediaData, adaptor.append(buffer, withPresentationTime: time) {
            lastVideoTime = time
            videoFrames += 1
        }
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        guard writer.status == .writing, let audio, let startTime,
              CMSampleBufferGetPresentationTimeStamp(sample) >= startTime,
              audio.isReadyForMoreMediaData else { return }
        if audio.append(sample) { audioBuffers += 1 }
    }

    func finish(completion: @escaping (Result<RecordingResult, Error>) -> Void) {
        guard let startTime, videoFrames > 0, writer.status == .writing else {
            let error = writer.error ?? RecorderError(message: "ยังไม่มีเฟรมภาพถูกบันทึก")
            if writer.status == .writing { writer.cancelWriting() }
            completion(.failure(error))
            return
        }
        let end = lastVideoTime + CMTime(value: 1, timescale: 30)
        video.markAsFinished()
        audio?.markAsFinished()
        writer.endSession(atSourceTime: end)

        let seconds = (end - startTime).seconds
        let frames = videoFrames, buffers = audioBuffers
        let source = temporaryURL, target = finalURL
        writer.finishWriting { [writer] in
            guard writer.status == .completed else {
                completion(.failure(writer.error ?? RecorderError(message: "ปิดไฟล์ไม่สำเร็จ: \(source.path)")))
                return
            }
            Task {
                var saved = target
                do {
                    guard let export = AVAssetExportSession(asset: AVURLAsset(url: source),
                                                            presetName: AVAssetExportPresetPassthrough) else {
                        throw RecorderError(message: "แปลงเป็น mp4 ไม่ได้")
                    }
                    export.shouldOptimizeForNetworkUse = true
                    try await export.export(to: target, as: .mp4)
                    try? FileManager.default.removeItem(at: source)
                } catch {
                    // เก็บไฟล์ .mov ไว้ ยังเล่นได้ตามปกติ
                    Log.write("remux failed: \(error)")
                    saved = source
                }
                completion(.success(RecordingResult(url: saved, seconds: seconds,
                                                    videoFrames: frames, audioBuffers: buffers)))
            }
        }
    }
}

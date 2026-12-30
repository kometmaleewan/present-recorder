import AVFoundation

/// `PresentRecorder --selftest ไฟล์.mp4`
/// ทดสอบการรวมภาพและการเขียนไฟล์ด้วยภาพ/เสียงจำลอง ไม่ใช้กล้อง ไมค์ หรือหน้าจอจริง
enum SelfTest {
    static func run(outputPath: String) -> Never {
        let url = URL(fileURLWithPath: outputPath)
        let compositor = Compositor()
        let screen = solid(width: 1920, height: 1248, blue: 150, green: 90, red: 30)
        let camera = solid(width: 1280, height: 720, blue: 60, green: 170, red: 240)

        do {
            let recorder = try MovieRecorder(outputURL: url, includeAudio: true)
            let start = CMClockGetTime(CMClockGetHostTimeClock())
            // ป้อนข้อมูลตามเวลาจริง 3 วินาที
            for index in 0..<90 {
                var settings = OverlaySettings()
                // ครึ่งหลังเปลี่ยนเป็นสี่เหลี่ยมมุมซ้ายบน
                if index >= 45 {
                    settings.shape = .rounded
                    settings.center = CGPoint(x: 0, y: 1)
                    settings.screenFit = .fill
                }
                let time = start + CMTime(value: CMTimeValue(index), timescale: 30)
                guard let frame = compositor.compose(screen: screen, camera: camera, settings: settings) else {
                    fail("compose failed")
                }
                recorder.appendVideo(frame, at: time)
                recorder.appendAudio(tone(startingAt: time, firstSample: index * 1600, count: 1600))
                Thread.sleep(forTimeInterval: 1.0 / 30)
            }
            let done = DispatchSemaphore(value: 0)
            var outcome: Result<RecordingResult, Error>?
            recorder.finish { outcome = $0; done.signal() }
            guard done.wait(timeout: .now() + 30) == .success, let outcome else { fail("finish timed out") }
            let result = try outcome.get()
            print("OK \(result.url.path) seconds=\(result.seconds) video=\(result.videoFrames) audio=\(result.audioBuffers)")
            exit(result.videoFrames >= 85 && result.audioBuffers >= 85 && result.url == url ? 0 : 1)
        } catch {
            fail("\(error)")
        }
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("FAIL \(message)\n".utf8))
        exit(1)
    }

    private static func solid(width: Int, height: Int, blue: UInt8, green: UInt8, red: UInt8) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer)
        let result = buffer!
        CVPixelBufferLockBaseAddress(result, [])
        let base = CVPixelBufferGetBaseAddress(result)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(result)
        for y in 0..<height {
            for x in 0..<width {
                // แถบขาวด้านบนและซ้าย ใช้ตรวจการครอปและการกลับภาพ
                let marker = y < 60 || x < 40
                let pixel = base + y * stride + x * 4
                pixel[0] = marker ? 255 : blue
                pixel[1] = marker ? 255 : green
                pixel[2] = marker ? 255 : red
                pixel[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(result, [])
        return result
    }

    private static func tone(startingAt time: CMTime, firstSample: Int, count: Int) -> CMSampleBuffer {
        var format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var description: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                       formatDescriptionOut: &description)
        let samples = (0..<count).map {
            Int16(sin(Double(firstSample + $0) * 2 * .pi * 440 / 48_000) * 8000)
        }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: count * 2,
                                           blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                           dataLength: count * 2, flags: kCMBlockBufferAssureMemoryNowFlag,
                                           blockBufferOut: &block)
        samples.withUnsafeBytes {
            _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!,
                                              offsetIntoDestination: 0, dataLength: $0.count)
        }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block!, formatDescription: description!, sampleCount: count,
            presentationTimeStamp: time, packetDescriptions: nil, sampleBufferOut: &sample)
        return sample!
    }
}

import AVFoundation

enum Tone {
    // One 1 kHz mono PCM packet per video frame, sharing its exact time base.
    static func packet(_ index: Int) throws -> CMSampleBuffer {
        let count = 48000 / 60
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1),
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
            let samples = pcm.floatChannelData?[0]
        else { throw Failure.encoding }
        pcm.frameLength = pcm.frameCapacity
        for i in 0..<count {
            samples[i] = Float(0.5 * sin(Double(index * count + i) * .pi / 24))
        }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000),
                                        presentationTimeStamp: CMTime(value: Int64(index), timescale: 60), decodeTimeStamp: .invalid)
        guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
            sampleCount: count, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr,
            let sample,
            CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil,
                blockBufferMemoryAllocator: nil, flags: 0, bufferList: pcm.audioBufferList) == noErr,
            CMSampleBufferSetDataReady(sample) == noErr
        else { throw Failure.encoding }
        return sample
    }
}

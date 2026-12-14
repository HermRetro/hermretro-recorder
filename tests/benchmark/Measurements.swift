import AVFoundation

func percentiles(_ samples: [Double]) -> Message {
    let sorted = samples.sorted()
    func at(_ rank: Int) -> Double { sorted[(rank * sorted.count - 1) / 100] }
    return ["count": samples.count, "p50": at(50), "p95": at(95), "p99": at(99)]
}

// The renderer sees a frame only after admission by the recording queue.
final class TimedRenderer: MovieRenderer {
    let base: MovieRenderer
    var rec709: Bool { base.rec709 }
    var queue: [Double] = [], render: [Double] = []

    init(_ base: MovieRenderer) { self.base = base }

    func render(_ frame: VideoFrame, into output: CVPixelBuffer) throws {
        let start = uptime()
        try base.render(frame, into: output)
        queue.append(start - frame.received)
        render.append(uptime() - start)
    }
}

struct Usage {
    private let start = uptime()
    private let cpu = clock()
    private let gpu = gpuCounter()

    // Report the Darwin counter delta only where supported. This is not device-wide utilization.
    static func gpuCounter() -> UInt64? {
        var info = task_power_info_v2_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_POWER_INFO_V2), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.gpu_energy.task_gpu_utilisation : nil
    }

    func report() -> Message {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        var result: Message = ["wallMs": uptime() - start, "peakRSSBytes": usage.ru_maxrss,
                               "cpuMs": Double(clock() - cpu) * 1000 / Double(CLOCKS_PER_SEC)]
        if let gpu, let end = Self.gpuCounter(), end > gpu { result["gpuCounterDelta"] = end - gpu }
        return result
    }
}

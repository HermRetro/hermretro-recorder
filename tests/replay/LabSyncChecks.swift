import Foundation

func checkLabSync() throws {
    var sync = LabSync()
    func frame(_ time: Double, _ light: UInt8, marker: UInt8 = 0xf0) {
        sync.observe(at: time) { x, y in
            if y >= 8 { return light }
            let row: UInt8 = y == 0 ? 150 : (y == 7 ? 105 : marker)
            return row & (128 >> x) == 0 ? 235 : 16
        }
    }
    frame(0, 235) // entry
    frame(0.1, 16)
    frame(0.2, 235) // gap
    frame(0.3, 16)
    frame(0.316, 235, marker: 0xf2) // mixed marker
    guard sync.report == nil else { throw Failure.encoding }
    for i in 1...7 {
        frame(Double(i) - 1.0/60, 16)
        frame(Double(i), 120)
        frame(Double(i) + 1.0/60, 235)
    }

    // Packet timestamps include the initial MP4 edit and gaps between test windows.
    // Sample indices alone cannot recover the offsets. Split each tone across packets.
    func burst(_ start: Double, hz: Double = 1024, side: Int = 0,
               leading: Bool = true, gap: Bool = false, end: Int = 4096) {
        let rate = 44100.0
        if leading {
            sync.audio([Int16](repeating: 0, count: 1024), at: start - 512/rate, rate: rate)
        }
        var pcm = [Int16](repeating: 0, count: 2*end)
        for i in 0..<3700 { pcm[2*i+side] = sin(Double(i) * 2 * .pi * hz / rate) >= 0 ? 800 : -800 }
        sync.audio(Array(pcm.prefix(200)), at: start, rate: rate)
        let resume = gap ? 600 : 100
        sync.audio(Array(pcm.dropFirst(resume*2)), at: start + Double(resume)/rate, rate: rate)
    }
    burst(1, leading: false) // already active at track start
    burst(2, hz: 512)
    burst(2.970)
    burst(3.995, gap: true) // 70 ms remaining, but the onset was lost
    burst(5.250)
    burst(6, end: 3700) // clipped during the pulse
    guard let clipped = sync.report?["audioMinusVideoMs"] as? [Double?],
          clipped.count == 7, clipped[5] == nil else { throw Failure.encoding }
    burst(7.020, side: 1) // final packet has only 9 ms of silence
    guard let report = sync.report, JSONSerialization.isValidJSONObject(report),
          let offsets = report["audioMinusVideoMs"] as? [Double?], offsets.count == 7,
          let early = offsets[2], abs(early + 30) < 0.001,
          let late = offsets[6], abs(late - 20) < 0.001,
          offsets.compactMap({ $0 }).count == 2,
          let median = report["medianMs"] as? Double, abs(median + 5) < 0.001
    else { throw Failure.encoding }
}

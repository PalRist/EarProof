import Foundation
import AVFoundation
import Accelerate

/// Live analysis of what is actually coming out of the engine (post fade/level-match).
/// Runs on the audio thread from a mixer tap; only does work while `enabled`.
final class SpectrumAnalyzer: @unchecked Sendable {
    struct Snapshot {
        var bands: [Float]        // dBFS per log-spaced band
        var peakDB: Float
        var rmsDB: Float
        var bandwidthHz: Double   // highest frequency with energy above -80 dBFS
    }

    static let n = 2048
    static let bandCount = 48
    static let floorDB: Float = -100

    private let lock = NSLock()
    private var _enabled = false
    private var _rate: Double = 48_000
    private var snap = Snapshot(bands: Array(repeating: floorDB, count: bandCount), peakDB: -120, rmsDB: -120, bandwidthHz: 0)
    private var avgPower = [Float](repeating: 0, count: n / 2)
    private var window = [Float](repeating: 0, count: n)
    private let setup: FFTSetup

    init() {
        setup = vDSP_create_fftsetup(11, FFTRadix(kFFTRadix2))!
        vDSP_hann_window(&window, vDSP_Length(Self.n), Int32(vDSP_HANN_NORM))
    }
    deinit { vDSP_destroy_fftsetup(setup) }

    var enabled: Bool {
        get { lock.withLock { _enabled } }
        set { lock.withLock { _enabled = newValue; if !newValue { avgPower = [Float](repeating: 0, count: Self.n / 2) } } }
    }
    var rate: Double {
        get { lock.withLock { _rate } }
        set { lock.withLock { _rate = newValue } }
    }
    var snapshot: Snapshot { lock.withLock { snap } }

    func process(_ buf: AVAudioPCMBuffer) {
        guard enabled, let ch = buf.floatChannelData else { return }
        let n = Self.n
        let frames = Int(buf.frameLength)
        guard frames >= n else { return }
        let chans = Int(buf.format.channelCount)

        var x = [Float](repeating: 0, count: n)
        var peak: Float = 0
        for c in 0..<chans {
            var p: Float = 0
            vDSP_maxmgv(ch[c], 1, &p, vDSP_Length(n))
            peak = max(peak, p)
            vDSP.add(x, UnsafeBufferPointer(start: ch[c], count: n), result: &x)
        }
        if chans > 1 { vDSP.multiply(1 / Float(chans), x, result: &x) }
        var rms: Float = 0
        vDSP_rmsqv(x, 1, &rms, vDSP_Length(n))

        vDSP.multiply(x, window, result: &x)
        var re = [Float](repeating: 0, count: n / 2), im = [Float](repeating: 0, count: n / 2)
        var power = [Float](repeating: 0, count: n / 2)
        re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
            var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
            x.withUnsafeBufferPointer { p in
                p.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
            }
            vDSP_fft_zrip(setup, &split, 1, 11, FFTDirection(kFFTDirection_Forward))
            vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(n / 2))
        } }
        var norm = 1 / (Float(n) * Float(n) / 4)
        vDSP_vsmul(power, 1, &norm, &power, 1, vDSP_Length(n / 2))

        lock.lock(); defer { lock.unlock() }
        for i in 0..<(n / 2) { avgPower[i] = 0.7 * avgPower[i] + 0.3 * power[i] }
        let rate = _rate
        let binHz = rate / Double(n)
        let top = min(22_000, rate / 2)
        let lo = 40.0
        var bands = [Float](repeating: Self.floorDB, count: Self.bandCount)
        for b in 0..<Self.bandCount {
            let f0 = lo * pow(top / lo, Double(b) / Double(Self.bandCount))
            let f1 = lo * pow(top / lo, Double(b + 1) / Double(Self.bandCount))
            let i0 = max(1, Int(f0 / binHz)), i1 = max(i0 + 1, min(n / 2, Int(f1 / binHz)))
            let m = avgPower[i0..<i1].max() ?? 0
            bands[b] = max(Self.floorDB, 10 * log10(max(m, 1e-12)))
        }
        var bw = 0.0
        for i in stride(from: n / 2 - 1, through: 1, by: -1) where 10 * log10(max(avgPower[i], 1e-12)) > -80 {
            bw = Double(i) * binHz; break
        }
        snap = Snapshot(bands: bands,
                        peakDB: 20 * log10(max(peak, 1e-6)),
                        rmsDB: 20 * log10(max(rms, 1e-6)),
                        bandwidthHz: bw)
    }
}

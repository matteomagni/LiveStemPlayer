import SwiftUI

/// Una banda dell'EQ di canale, con i valori che servono per disegnarla.
struct EQCurveBand {
    enum Kind {
        case lowShelf
        case highShelf
        case bell
    }

    let kind: Kind
    let frequency: Double
    let gainDB: Double
    let q: Double
}

/// Curva di risposta dell'EQ (20 Hz - 20 kHz, scala logaritmica). E' calcolata
/// con le formule biquad standard: indica la forma, non misura AVAudioUnitEQ.
struct EQCurveShape: Shape {
    let bands: [EQCurveBand]
    let pointCount: Int

    static let maxDB: Double = 18.0
    private static let sampleRate: Double = 44100.0

    init(channel: AudioChannelStrip, pointCount: Int) {
        // Le bande a campana di LF e HF usano banda fissa 1.2 (vedi configureSSL4000EQBands).
        let shelfBellQ = AudioChannelStrip.qFactor(fromBandwidth: 1.2)
        let all = [
            EQCurveBand(kind: channel.isLFBell ? .bell : .lowShelf,
                        frequency: channel.lfFreqHz, gainDB: channel.lfGainDB, q: shelfBellQ),
            EQCurveBand(kind: .bell, frequency: channel.lmfFreqHz, gainDB: channel.lmfGainDB, q: channel.lmfQ),
            EQCurveBand(kind: .bell, frequency: channel.hmfFreqHz, gainDB: channel.hmfGainDB, q: channel.hmfQ),
            EQCurveBand(kind: channel.isHFBell ? .bell : .highShelf,
                        frequency: channel.hfFreqHz, gainDB: channel.hfGainDB, q: shelfBellQ)
        ]
        self.bands = channel.isEQEnabled ? all.filter { abs($0.gainDB) >= 0.01 } : []
        self.pointCount = pointCount
    }

    /// Posizione orizzontale (0-1) di una frequenza.
    static func position(ofFrequency hz: Double) -> Double {
        log10(hz / 20.0) / 3.0
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !bands.isEmpty else {
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            return path
        }

        let filters = bands.map { Self.coefficients(for: $0) }
        let last = max(2, pointCount) - 1
        for i in 0...last {
            let x = Double(i) / Double(last)
            let hz = 20.0 * pow(10.0, 3.0 * x)
            let w = 2.0 * Double.pi * hz / Self.sampleRate
            var db = 0.0
            for filter in filters {
                db += filter.gainDB(at: w)
            }
            let clamped = max(-Self.maxDB, min(Self.maxDB, db))
            let point = CGPoint(
                x: rect.minX + CGFloat(x) * rect.width,
                y: rect.midY - CGFloat(clamped / Self.maxDB) * rect.height / 2.0
            )
            if i == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        return path
    }

    struct Biquad {
        let b0: Double, b1: Double, b2: Double
        let a0: Double, a1: Double, a2: Double

        func gainDB(at w: Double) -> Double {
            let numerator = Self.squaredMagnitude(b0, b1, b2, w)
            let denominator = Self.squaredMagnitude(a0, a1, a2, w)
            return 10.0 * log10(max(1e-12, numerator) / max(1e-12, denominator))
        }

        private static func squaredMagnitude(_ c0: Double, _ c1: Double, _ c2: Double, _ w: Double) -> Double {
            let re = c0 + c1 * cos(w) + c2 * cos(2.0 * w)
            let im = c1 * sin(w) + c2 * sin(2.0 * w)
            return re * re + im * im
        }
    }

    static func coefficients(for band: EQCurveBand) -> Biquad {
        let a = pow(10.0, band.gainDB / 40.0)
        let w0 = 2.0 * Double.pi * band.frequency / sampleRate
        let cosW = cos(w0)

        if band.kind == .bell {
            let alpha = sin(w0) / (2.0 * max(0.1, band.q))
            return Biquad(
                b0: 1.0 + alpha * a, b1: -2.0 * cosW, b2: 1.0 - alpha * a,
                a0: 1.0 + alpha / a, a1: -2.0 * cosW, a2: 1.0 - alpha / a
            )
        }

        let alpha = sin(w0) / 2.0 * 2.0.squareRoot()
        let beta = 2.0 * a.squareRoot() * alpha
        // Low e high shelf hanno le stesse formule con il segno del coseno opposto.
        let s = band.kind == .lowShelf ? 1.0 : -1.0
        let up = a + 1.0
        let down = a - 1.0
        return Biquad(
            b0: a * (up - s * down * cosW + beta),
            b1: s * 2.0 * a * (down - s * up * cosW),
            b2: a * (up - s * down * cosW - beta),
            a0: up + s * down * cosW + beta,
            a1: s * -2.0 * (down + s * up * cosW),
            a2: up + s * down * cosW - beta
        )
    }
}

/// Griglia dietro la curva grande: linee a 100 Hz, 1 kHz, 10 kHz e ogni 6 dB.
struct EQGridShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for hz in [100.0, 1000.0, 10000.0] {
            let x = rect.minX + CGFloat(EQCurveShape.position(ofFrequency: hz)) * rect.width
            path.move(to: CGPoint(x: x, y: rect.minY))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))
        }
        for db in stride(from: -12.0, through: 12.0, by: 6.0) {
            let y = rect.midY - CGFloat(db / EQCurveShape.maxDB) * rect.height / 2.0
            path.move(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}

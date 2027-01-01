import SwiftUI

// MARK: - Colori

/// Palette unica dell'interfaccia. Il colore indica solo uno stato: verde = si
/// sente, ambra = effetto acceso / Live-Set, blu = selezione, rosso = errore/REC.
enum Theme {
    static let background = Color(red: 0.063, green: 0.071, blue: 0.082)
    static let panel = Color(red: 0.098, green: 0.110, blue: 0.125)
    static let control = Color(red: 0.137, green: 0.153, blue: 0.176)
    static let controlLit = Color(red: 0.27, green: 0.30, blue: 0.345)
    static let line = Color(red: 0.176, green: 0.196, blue: 0.224)
    static let well = Color(red: 0.05, green: 0.057, blue: 0.066)

    static let text = Color(red: 0.925, green: 0.933, blue: 0.945)
    static let dim = Color(red: 0.64, green: 0.67, blue: 0.71)

    static let green = Color(red: 0.243, green: 0.812, blue: 0.478)
    static let onGreen = Color(red: 0.024, green: 0.13, blue: 0.06)
    static let amber = Color(red: 1.0, green: 0.69, blue: 0.29)
    static let onAmber = Color(red: 0.106, green: 0.07, blue: 0.016)
    static let blue = Color(red: 0.416, green: 0.659, blue: 1.0)
    static let blueFill = Color(red: 0.16, green: 0.286, blue: 0.435)
    static let modeBlue = Color(red: 0.184, green: 0.435, blue: 0.84)
    static let red = Color(red: 1.0, green: 0.42, blue: 0.38)
    static let violet = Color(red: 0.718, green: 0.608, blue: 1.0)

    static let knobCap = Color(red: 0.188, green: 0.212, blue: 0.243)
    static let knobTrack = Color(red: 0.227, green: 0.255, blue: 0.29)
    static let knobNeutral = Color(red: 0.765, green: 0.792, blue: 0.827)
    static let faderCap = Color(red: 0.835, green: 0.855, blue: 0.878)
}

enum KnobFormat {
    static func signed(_ v: Double) -> String {
        if abs(v) < 0.05 { return "0.0" }
        return v > 0 ? String(format: "+%.1f", v) : String(format: "%.1f", v)
    }

    /// Pan -100..100: "S 30", "C", "D 30".
    static func pan(_ v: Double) -> String {
        let amount = Int(abs(v).rounded())
        if amount == 0 { return "C" }
        return (v < 0 ? "S " : "D ") + "\(amount)"
    }
}

// MARK: - Pulsanti

/// Pulsante piatto usato in tutta l'interfaccia.
struct FlatButton: View {
    let title: String
    var height: CGFloat = 28.0
    var horizontalPadding: CGFloat = 10.0
    var fontSize: CGFloat = 12.0
    var fill: Color = Theme.control
    var textColor: Color = Theme.text
    var expands: Bool = false
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundColor(textColor)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, horizontalPadding)
                .frame(maxWidth: expands ? .infinity : nil)
                .frame(height: height)
                .background(fill)
                .cornerRadius(6)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1.0)
    }
}

/// Pulsante con un'icona disegnata (gli SF Symbols non esistono su macOS 10.15).
struct GlyphButton<Glyph: Shape>: View {
    let glyph: Glyph
    let label: String
    var width: CGFloat = 32.0
    var height: CGFloat = 28.0
    var glyphSize: CGFloat = 14.0
    var fill: Color = Theme.control
    var glyphColor: Color = Theme.text
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            glyph
                .fill(glyphColor)
                .frame(width: glyphSize, height: glyphSize)
                .frame(width: width, height: height)
                .background(fill)
                .cornerRadius(6)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .accessibility(label: Text(label))
    }
}

struct PlayPauseGlyph: Shape {
    let showsPause: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if showsPause {
            let bar = rect.width * 0.28
            path.addRect(CGRect(x: rect.minX + rect.width * 0.12, y: rect.minY, width: bar, height: rect.height))
            path.addRect(CGRect(x: rect.maxX - rect.width * 0.12 - bar, y: rect.minY, width: bar, height: rect.height))
        } else {
            path.move(to: CGPoint(x: rect.minX + rect.width * 0.12, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.12, y: rect.maxY))
            path.closeSubpath()
        }
        return path
    }
}

struct RestartGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(CGRect(x: rect.minX + 1, y: rect.minY + 1, width: 2, height: rect.height - 2))
        path.move(to: CGPoint(x: rect.maxX - 1, y: rect.minY + 1))
        path.addLine(to: CGPoint(x: rect.minX + 4, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX - 1, y: rect.maxY - 1))
        path.closeSubpath()
        return path
    }
}

/// Due cursori: icona dei Settings.
struct SlidersGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let upper = rect.minY + rect.height * 0.28
        let lower = rect.minY + rect.height * 0.72
        path.addRect(CGRect(x: rect.minX, y: upper - 0.75, width: rect.width, height: 1.5))
        path.addRect(CGRect(x: rect.minX, y: lower - 0.75, width: rect.width, height: 1.5))
        path.addRect(CGRect(x: rect.minX + rect.width * 0.62, y: upper - 3, width: 3, height: 6))
        path.addRect(CGRect(x: rect.minX + rect.width * 0.20, y: lower - 3, width: 3, height: 6))
        return path
    }
}

// MARK: - Knob

struct KnobFace: View {
    let norm: Double
    let color: Color
    let diameter: CGFloat
    /// true: l'arco parte dal centro (gain, filtro).
    var isBipolar: Bool = false

    var body: some View {
        let clamped = max(0.0, min(1.0, norm))
        let origin = isBipolar ? 0.5 : 0.0
        // L'arco completo copre 270 gradi, cioe' 0.75 del cerchio.
        let from = CGFloat(min(origin, clamped) * 0.75)
        let to = CGFloat(max(origin, clamped) * 0.75)
        let lineWidth = max(2.0, diameter * 0.085)
        let ring = diameter - lineWidth
        let stroke = StrokeStyle(lineWidth: lineWidth, lineCap: .round)
        let pointer = diameter * 0.26

        return ZStack {
            Circle()
                .fill(Theme.knobCap)
                .frame(width: diameter * 0.66, height: diameter * 0.66)

            Circle()
                .trim(from: 0.0, to: 0.75)
                .stroke(Theme.knobTrack, style: stroke)
                .frame(width: ring, height: ring)
                .rotationEffect(.degrees(135))

            Circle()
                .trim(from: from, to: to)
                .stroke(color, style: stroke)
                .frame(width: ring, height: ring)
                .rotationEffect(.degrees(135))
                .opacity(to - from > 0.004 ? 1.0 : 0.0)

            Rectangle()
                .fill(Theme.text)
                .frame(width: 2, height: pointer)
                .offset(y: -pointer / 2.0)
                .rotationEffect(.degrees(-135.0 + clamped * 270.0))
        }
        .frame(width: diameter, height: diameter)
    }
}

/// Knob con etichetta e valore. `isHorizontal` mette i testi a destra (Live-Set).
struct KnobView: View {
    let label: String
    @Binding var normValue: Double
    let valueText: String
    var color: Color = Theme.knobNeutral
    var diameter: CGFloat = 30.0
    var isBipolar: Bool = false
    var isHorizontal: Bool = false
    var isDisabled: Bool = false
    let onReset: () -> Void

    var body: some View {
        content
            .contentShape(Rectangle())
            .opacity(isDisabled ? 0.5 : 1.0)
            .overlay(
                KnobInputOverlay(
                    range: 0.0...1.0,
                    isDisabled: isDisabled,
                    getValue: { self.normValue },
                    setValue: { self.normValue = $0 },
                    onReset: onReset
                )
            )
    }

    private var face: some View {
        KnobFace(norm: normValue, color: color, diameter: diameter, isBipolar: isBipolar)
    }

    @ViewBuilder
    private var content: some View {
        if isHorizontal {
            HStack(spacing: 8) {
                face
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim)
                    Text(valueText)
                        .font(Font.system(size: 15, weight: .semibold).monospacedDigit())
                        .foregroundColor(Theme.text)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(height: diameter + 2.0)
        } else {
            VStack(spacing: 1) {
                Text(label)
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dim)
                    .lineLimit(1)
                    .frame(height: 12)
                face
                Text(valueText)
                    .font(Font.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                    .frame(height: 13)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Knob dei canali

/// I knob live di un canale, uguali in Prepare e in Live-Set. Il pan sta solo
/// nel pannello del canale.
enum ChannelKnob {
    case gain
    case pan
    case aux2
    case aux1
    case filter

    func view(for channel: AudioChannelStrip, diameter: CGFloat, isHorizontal: Bool = false) -> KnobView {
        // Il CH8 comanda feedback e tempo del delay (J37) al posto delle mandate.
        let isDelayReturn = channel.index == 7

        switch self {
        case .gain:
            return Self.make(
                label: "Gain",
                get: { channel.gainValue },
                set: { channel.gainValue = $0 },
                range: -12.0...12.0,
                defaultValue: 0.0,
                text: KnobFormat.signed(channel.gainValue) + (isHorizontal ? " dB" : ""),
                color: Theme.knobNeutral,
                diameter: diameter,
                isBipolar: true,
                isHorizontal: isHorizontal
            )
        case .pan:
            return Self.make(
                label: "Pan",
                get: { channel.panValue },
                set: { channel.panValue = $0 },
                range: -100.0...100.0,
                defaultValue: 0.0,
                text: KnobFormat.pan(channel.panValue),
                color: Theme.knobNeutral,
                diameter: diameter,
                isBipolar: true,
                isHorizontal: isHorizontal
            )
        case .aux2:
            return Self.make(
                label: isDelayReturn ? "Fbk" : "Aux 2",
                get: { channel.aux2Value },
                set: { channel.aux2Value = $0 },
                range: 0.0...100.0,
                defaultValue: 0.0,
                text: String(format: "%.0f", channel.aux2Value),
                color: Theme.violet,
                diameter: diameter,
                isBipolar: false,
                isHorizontal: isHorizontal
            )
        case .aux1:
            return Self.make(
                label: isDelayReturn ? "Tempo" : "Aux 1",
                get: { channel.aux1Value },
                set: { channel.aux1Value = $0 },
                range: isDelayReturn ? 0.0...1000.0 : 0.0...100.0,
                defaultValue: isDelayReturn ? 254.0 : 0.0,
                text: String(format: "%.0f", channel.aux1Value),
                color: Theme.violet,
                diameter: diameter,
                isBipolar: false,
                isHorizontal: isHorizontal
            )
        case .filter:
            return Self.make(
                label: "Filtro",
                get: { channel.filterValue },
                set: { channel.filterValue = $0 },
                range: 0.0...100.0,
                defaultValue: 50.0,
                text: String(format: "%.0f", channel.filterValue),
                color: Theme.violet,
                diameter: diameter,
                isBipolar: true,
                isHorizontal: isHorizontal
            )
        }
    }

    private static func make(
        label: String,
        get: @escaping () -> Double,
        set: @escaping (Double) -> Void,
        range: ClosedRange<Double>,
        defaultValue: Double,
        text: String,
        color: Color,
        diameter: CGFloat,
        isBipolar: Bool,
        isHorizontal: Bool
    ) -> KnobView {
        let span = max(1e-9, range.upperBound - range.lowerBound)
        let norm = Binding<Double>(
            get: { (get() - range.lowerBound) / span },
            set: { set(range.lowerBound + max(0.0, min(1.0, $0)) * span) }
        )
        return KnobView(
            label: label,
            normValue: norm,
            valueText: text,
            color: color,
            diameter: diameter,
            isBipolar: isBipolar,
            isHorizontal: isHorizontal,
            onReset: { set(defaultValue) }
        )
    }
}

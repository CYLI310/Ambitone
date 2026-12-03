import Foundation

/// Reads and writes the Equalizer APO text format, which is what AutoEQ, Squiglink, REW and
/// most headphone-measurement tools export ("ParametricEQ.txt" and "GraphicEQ.txt").
public enum EqualizerAPO {
    public struct Document {
        public var preamp: Double?
        public var bands: [EQBand] = []
        public var graphicCurve: [(Double, Double)] = []
        public var isEmpty: Bool { bands.isEmpty && graphicCurve.isEmpty }
    }

    public enum ParseError: LocalizedError {
        case nothingFound
        public var errorDescription: String? { "No Equalizer APO / AutoEQ filters were found in this text." }
    }

    public static func parse(_ text: String) throws -> Document {
        var doc = Document()
        var channel: ChannelTarget = .both
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if let hash = line.firstIndex(of: "#") { line = String(line[..<hash]).trimmingCharacters(in: .whitespaces) }
            if line.isEmpty { continue }
            let lower = line.lowercased()

            if lower.hasPrefix("preamp:") {
                if let v = firstNumber(in: String(line.dropFirst(7))) { doc.preamp = (doc.preamp ?? 0) + v }
                continue
            }
            if lower.hasPrefix("channel:") {
                let v = lower.dropFirst(8).trimmingCharacters(in: .whitespaces)
                if v == "l" || v == "1" { channel = .left }
                else if v == "r" || v == "2" { channel = .right }
                else { channel = .both }
                continue
            }
            if lower.hasPrefix("graphiceq:") {
                let body = line.dropFirst(10)
                for pair in body.split(separator: ";") {
                    let nums = pair.split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { Double($0) }
                    if nums.count >= 2 { doc.graphicCurve.append((nums[0], nums[1])) }
                }
                continue
            }
            if lower.hasPrefix("filter") {
                guard let colon = line.firstIndex(of: ":") else { continue }
                if let band = parseFilter(String(line[line.index(after: colon)...]), channel: channel) { doc.bands.append(band) }
            }
        }
        if doc.isEmpty { throw ParseError.nothingFound }
        return doc
    }

    static func firstNumber(in s: String) -> Double? {
        let scanner = Scanner(string: s.replacingOccurrences(of: ",", with: "."))
        scanner.charactersToBeSkipped = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ":"))
        return scanner.scanDouble()
    }

    static func parseFilter(_ body: String, channel: ChannelTarget) -> EQBand? {
        let tokens = body.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard tokens.count >= 2 else { return nil }
        var i = 0
        var enabled = true
        if tokens[i].uppercased() == "ON" { i += 1 } else if tokens[i].uppercased() == "OFF" { enabled = false; i += 1 }
        guard i < tokens.count else { return nil }
        let typeToken = tokens[i].uppercased(); i += 1

        var band = EQBand()
        band.enabled = enabled
        band.channel = channel
        var slopeDB: Double?
        // Optional slope like "LS 6dB" / "HS 12dB"
        if i < tokens.count, tokens[i].lowercased().hasSuffix("db"), let s = Double(tokens[i].dropLast(2)) { slopeDB = s; i += 1 }

        switch typeToken {
        case "PK", "PEQ", "MODAL": band.type = .peak
        case "LS", "LSC", "LSQ": band.type = .lowShelf
        case "HS", "HSC", "HSQ": band.type = .highShelf
        case "LP", "LPQ": band.type = .lowPass
        case "HP", "HPQ": band.type = .highPass
        case "BP": band.type = .bandPass
        case "NO", "NOTCH": band.type = .notch
        case "AP": band.type = .allPass
        default:
            if typeToken.hasPrefix("LS") { band.type = .lowShelf }
            else if typeToken.hasPrefix("HS") { band.type = .highShelf }
            else { return nil }
        }
        band.q = (band.type == .lowShelf || band.type == .highShelf) ? 0.7071 : (band.type == .peak ? 1.0 : 0.7071)
        if typeToken == "LP" || typeToken == "HP" { band.order = 2; band.q = 0.7071 }
        if let slopeDB, band.type == .lowShelf || band.type == .highShelf {
            band.q = slopeDB <= 6 ? 0.5 : 0.7071
        }

        while i < tokens.count {
            let key = tokens[i].lowercased()
            func num(_ at: Int) -> Double? { at < tokens.count ? Double(tokens[at].replacingOccurrences(of: ",", with: ".")) : nil }
            switch key {
            case "fc":
                if let v = num(i + 1) { band.frequency = v }
                i += 2
                if i < tokens.count, tokens[i].lowercased() == "hz" { i += 1 }
            case "gain":
                if let v = num(i + 1) { band.gain = v }
                i += 2
                if i < tokens.count, tokens[i].lowercased() == "db" { i += 1 }
            case "q":
                if let v = num(i + 1), v > 0 { band.q = v }
                i += 2
            case "bw":
                // "BW Oct 1.0"
                var j = i + 1
                if j < tokens.count, tokens[j].lowercased() == "oct" { j += 1 }
                if let bw = num(j), bw > 0 { let p = pow(2, bw); band.q = sqrt(p) / (p - 1) }
                i = j + 1
            default:
                i += 1
            }
        }
        guard band.frequency > 0 else { return nil }
        return band
    }

    /// Exports the effective filters (works for every EQ mode).
    public static func export(bands: [EQBand], preamp: Double) -> String {
        var lines = [String(format: "Preamp: %.1f dB", preamp)]
        var n = 1
        var currentChannel: ChannelTarget = .both
        for band in bands {
            if band.channel != currentChannel {
                lines.append("Channel: " + (band.channel == .left ? "L" : band.channel == .right ? "R" : "all"))
                currentChannel = band.channel
            }
            let state = band.enabled ? "ON" : "OFF"
            let f = abs(band.frequency - band.frequency.rounded()) < 0.05
                ? String(format: "%.0f", band.frequency) : String(format: "%.1f", band.frequency)
            let q = String(format: "%.3f", band.q)
            let g = String(format: "%.1f", band.gain)
            switch band.type {
            case .peak: lines.append("Filter \(n): \(state) PK Fc \(f) Hz Gain \(g) dB Q \(q)")
            case .lowShelf: lines.append("Filter \(n): \(state) LSC Fc \(f) Hz Gain \(g) dB Q \(q)")
            case .highShelf: lines.append("Filter \(n): \(state) HSC Fc \(f) Hz Gain \(g) dB Q \(q)")
            case .lowPass, .highPass:
                let t = band.type == .lowPass ? "LP" : "HP"
                if band.order == 2 { lines.append("Filter \(n): \(state) \(t)Q Fc \(f) Hz Q \(q)") }
                else {
                    // APO has no higher-order type: emit the equivalent Butterworth cascade.
                    for (k, sectionQ) in butterworthQs(order: band.order).enumerated() {
                        if sectionQ == 0 { lines.append("Filter \(n): \(state) \(t) Fc \(f) Hz") } // 1st order ≈ closest APO form
                        else { lines.append("Filter \(n): \(state) \(t)Q Fc \(f) Hz Q \(String(format: "%.4f", sectionQ))") }
                        if k < butterworthQs(order: band.order).count - 1 { n += 1 }
                    }
                }
            case .bandPass: lines.append("Filter \(n): \(state) BP Fc \(f) Hz Q \(q)")
            case .notch: lines.append("Filter \(n): \(state) NO Fc \(f) Hz Q \(q)")
            case .allPass: lines.append("Filter \(n): \(state) AP Fc \(f) Hz Q \(q)")
            }
            n += 1
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func butterworthQs(order: Int) -> [Double] {
        var qs: [Double] = order % 2 == 1 ? [0] : []
        for j in 0..<(order / 2) {
            let phi = order % 2 == 0 ? (2 * Double(j) + 1) * .pi / (2 * Double(order)) : (Double(j) + 1) * .pi / Double(order)
            qs.append(1 / (2 * cos(phi)))
        }
        return qs
    }
}

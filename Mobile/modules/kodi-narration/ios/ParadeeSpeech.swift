import Foundation

enum ParadeeSpeech {
    // The CocoaPods build omits NeMo. FluidAudio's fallback deliberately leaves
    // grouped numbers untouched, so the phonemizer reads "3,000" as "X, X".
    private static let grouped = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\d])(?<![0-9][.,])[0-9]{1,3}(?:,[0-9]{3})+(?:\.[0-9]+)?(?![\p{L}\d]|[.,]\d)"#
    )

    static func spokenText(_ text: String) -> String {
        var result = text
        // Expand units before numbers so e.g. "3,000Wh/kg" has a word boundary.
        if result.contains("Wh") {
            for (unit, name) in [("kWh", "kilowatt hours"), ("MWh", "megawatt hours"), ("Wh", "watt hours")] {
                let pattern = #"(?<!\p{L})"# + unit + #"\b"#
                result = result.replacingOccurrences(
                    of: pattern + #"\s*/\s*kg\b"#, with: " " + name + " per kilogram", options: .regularExpression)
                result = result.replacingOccurrences(of: pattern, with: " " + name, options: .regularExpression)
            }
            result = result.replacingOccurrences(of: #" +"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }
        guard result.contains(",") else { return result }
        let matches = grouped.matches(in: result, range: NSRange(result.startIndex..., in: result))
        guard !matches.isEmpty else { return result }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .spellOut
        let output = NSMutableString(string: result)
        for match in matches.reversed() {
            let digits = output.substring(with: match.range).replacingOccurrences(of: ",", with: "")
            let parts = digits.split(separator: ".")
            guard let value = Int64(parts[0]), var words = formatter.string(from: NSNumber(value: value)) else {
                output.replaceCharacters(in: match.range, with: digits)
                continue
            }
            if parts.count == 2 {
                let names = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
                words += " point " + parts[1].map { digit in
                    digit.wholeNumberValue.map { names[$0] } ?? String(digit)
                }.joined(separator: " ")
            }
            output.replaceCharacters(in: match.range, with: words.replacingOccurrences(of: "-", with: " "))
        }
        return output as String
    }

    // Count after G2P. Numbers and abbreviations can expand a short passage
    // beyond the model's 510 scalars. Prefer clauses and avoid a tiny last chunk.
    static func groups(_ phonemes: String) -> [String] {
        var result: [String] = []
        var words = phonemes.split(whereSeparator: { $0.isWhitespace })[...]
        while !words.isEmpty {
            var length = 0
            var count = 0
            var clause = 0
            for word in words {
                let size = word.unicodeScalars.count
                if count > 0 && length + size > 210 {
                    // Without a clause, carry three words to the next group so
                    // the final word doesn't have to be spoken in isolation.
                    if clause >= count / 3 && clause > 0 { count = clause }
                    else if count > 6 { count -= 3 }
                    break
                }
                count += 1
                length += size + 1
                if let last = word.last {
                    if ".!?…".contains(last) { break }
                    if ",;:—".contains(last) { clause = count }
                }
            }
            result.append(words.prefix(count).joined(separator: " "))
            words = words.dropFirst(count)
        }
        return result
    }

    // Each inference normally adds ~300 ms at the front and ~450 ms at the
    // back. Remove only excess edge silence. Preserve quiet consonants and
    // leave a playback guard even for output ending on the very last sample.
    static func append(_ audio: [Float], to output: inout [Float], sampleRate: Int, sentenceEnd: Bool) {
        let audible: (Float) -> Bool = { abs($0) >= 0.001 }
        guard let first = audio.firstIndex(where: audible), let last = audio.lastIndex(where: audible) else {
            output += audio
            return
        }
        let lead = sampleRate * 65 / 1000
        let tail = sampleRate * (sentenceEnd ? 230 : 115) / 1000
        let start = max(0, first - lead)
        let end = last + 1 + tail
        output.append(contentsOf: audio[start..<min(end, audio.count)])
        if end > audio.count { output.append(contentsOf: repeatElement(0, count: end - audio.count)) }
    }
}

// Which text to blur: only text that gives away where you are or whose car it is. Owner: Aryan.
//
// In plain words: the phone reads every line of text in the frame (Apple's text recognizer,
// part of Vision). This file decides, line by line, whether it's one of the three kinds the
// Text button hides:
//   - license plates    a short code mixing capital letters and digits, like "ABC 1234" or
//                       "7XYZ123" (US plates).
//   - street signs      a street name with a street word ("MAIN ST", "Baltimore Ave",
//                       "14th Street") or a route/exit ("I-95", "US 1", "EXIT 27").
//   - building names    a name with a building word ("McKeldin Library", "Iribe Center",
//                       "Van Munching Hall"), or a local place from `localPlaces`.
// Everything else (shirts, menus, prices, phone screens, "OPEN") is left clear.
//
// These are hand-written rules, a first version. The next step is a trained model: label text
// boxes in Record-only clips as plate / street sign / building name / other, then train on the
// words plus where and how big the box is. The rules below give that model a baseline to beat.

import CoreGraphics
import Foundation

enum TextKind: String {
    case plate = "plate"
    case streetSign = "street sign"
    case buildingName = "building name"
    case seenBefore = "same spot as a sensitive line"   // set by the blur, not by the rules
    case other = "other"
    var hide: Bool { self != .other }
}

enum SensitiveText {
    /// One line of read text and where it is (any coordinates, as long as all lines use the same).
    struct Line {
        let text: String
        let box: CGRect
    }

    /// The kind of each line. A line that isn't sensitive on its own is also tried joined with its
    /// neighbour on the same row: the reader often splits a sign into words ("Lake" + "Ave",
    /// "McKeldin" + "Library", "ABC" + "1234"). If the pair is sensitive, both are.
    static func classify(lines: [Line]) -> [TextKind] {
        var kinds = lines.map { classify($0.text) }
        for i in lines.indices where !kinds[i].hide {
            for j in lines.indices where j != i && sameRow(lines[i].box, lines[j].box) {
                let (left, right) = lines[i].box.minX <= lines[j].box.minX ? (i, j) : (j, i)
                let joined = classify(lines[left].text + " " + lines[right].text)
                guard joined.hide else { continue }
                kinds[i] = joined
                if !kinds[j].hide { kinds[j] = joined }
            }
        }
        return kinds
    }

    /// Building names and the rest of their sign, for the careful reader's second opinion (with the
    /// trained sign model, only building names are taken from reading). A building-name line also
    /// pulls in the plain word lines stacked right above or below it on the same sign, because the
    /// name is often on the line without the building word: "JOHN FRENCH VC" over "MEMORIAL
    /// LIBRARY". Lines with digits, dots, colons or slashes (hours, phone numbers, web addresses)
    /// are never pulled in, so an hours board under a name stays clear.
    static func buildingNameLines(_ lines: [Line]) -> [Int] {
        let kinds = classify(lines: lines)
        func plain(_ text: String) -> Bool { !text.contains { $0.isNumber || ".:/@".contains($0) } }
        var chosen = Set(lines.indices.filter { kinds[$0] == .buildingName })
        var toVisit = chosen.filter { plain(lines[$0].text) }
        while let i = toVisit.popFirst() {
            for j in lines.indices where !chosen.contains(j) && plain(lines[j].text) && stacked(lines[i].box, lines[j].box) {
                chosen.insert(j)
                toVisit.insert(j)
            }
        }
        return chosen.sorted()
    }

    /// Two lines of one sign, one above the other: similar height, lined up, a small gap.
    static func stacked(_ a: CGRect, _ b: CGRect) -> Bool {
        let small = min(a.height, b.height), big = max(a.height, b.height)
        guard small > 0, big <= small * 1.8 else { return false }
        let sharedWidth = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        let gap = max(a.minY, b.minY) - min(a.maxY, b.maxY)
        return sharedWidth >= min(a.width, b.width) * 0.5 && gap <= big
    }

    /// Two boxes on the same row of a sign: similar height, side by side, a small gap.
    static func sameRow(_ a: CGRect, _ b: CGRect) -> Bool {
        let small = min(a.height, b.height), big = max(a.height, b.height)
        guard small > 0, big <= small * 1.8 else { return false }
        let sharedHeight = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        let gap = max(a.minX, b.minX) - min(a.maxX, b.maxX)
        return sharedHeight >= small * 0.5 && gap <= big * 1.5
    }

    /// Street words (whole words, any case). Short forms are what signs usually use.
    static let streetWords: Set<String> = [
        "ST", "STREET", "AVE", "AV", "AVENUE", "RD", "ROAD", "BLVD", "BOULEVARD", "DR", "DRIVE",
        "LN", "LANE", "WAY", "CT", "COURT", "PL", "PLACE", "PKWY", "PARKWAY", "HWY", "HIGHWAY",
        "TER", "TERRACE", "CIR", "CIRCLE", "SQ", "SQUARE", "ALY", "ALLEY", "TPKE", "TURNPIKE",
        "PIKE", "FWY", "FREEWAY", "EXPY", "EXPRESSWAY", "TRL", "TRAIL", "XING", "CROSSING",
        "PI", "5T",   // how the fast reader often sees "PL" and "ST"
    ]
    /// Route and exit markers: "I-95", "US 1", "RT 1", "ROUTE 29", "EXIT 27", "MD 193".
    static let routeWords: Set<String> = ["I", "US", "RT", "RTE", "ROUTE", "SR", "EXIT", "HWY", "MD", "VA"]
    /// Words that make a line a building's name.
    static let buildingWords: Set<String> = [
        "HALL", "LIBRARY", "BUILDING", "BLDG", "CENTER", "CENTRE", "TOWER", "TOWERS", "HOUSE",
        "COLLEGE", "UNIVERSITY", "SCHOOL", "ACADEMY", "INSTITUTE", "HOSPITAL", "CLINIC", "CHURCH",
        "CATHEDRAL", "CHAPEL", "TEMPLE", "MOSQUE", "SYNAGOGUE", "STATION", "PLAZA", "ARENA",
        "STADIUM", "MUSEUM", "GALLERY", "APARTMENTS", "APTS", "LOFTS", "RESIDENCES", "RESIDENCE",
        "COMMONS", "PAVILION", "GYMNASIUM", "FIELDHOUSE", "THEATER", "THEATRE", "AUDITORIUM",
        "ANNEX", "LABORATORY", "LABORATORIES", "HOTEL", "INN", "MALL", "COURTHOUSE", "CAPITOL",
        "COMPLEX", "UNION",
    ]
    /// Local landmarks without a building word, matched as whole words. Add your own places here.
    static let localPlaces: Set<String> = ["MCKELDIN", "HORNBAKE", "IRIBE", "EPPLEY", "TESTUDO"]
    /// Lines that look like a street or plate but are ordinary signs everywhere.
    static let everywhereSigns: Set<String> = ["ONE WAY", "WRONG WAY", "NO WAY", "THIS WAY", "THAT WAY", "STOP",
                                                "EXIT ONLY", "DO NOT ENTER", "SCHOOL BUS"]

    /// The kind of one line of recognized text.
    static func classify(_ line: String) -> TextKind {
        let upper = line.uppercased()
        let words = upper.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        guard !words.isEmpty, !everywhereSigns.contains(words.joined(separator: " ")) else { return .other }
        // Interstates: "I-95". The fast reader often sees the I as 1, l or |, so accept those too.
        if upper.trimmingCharacters(in: .whitespaces).range(of: #"^[I1L|]\s?-\s?\d{1,3}$"#, options: .regularExpression) != nil {
            return .streetSign
        }
        if isStreet(words) { return .streetSign }   // before plates: "MD 193" is a route, not a plate
        if isPlate(line, words: words) { return .plate }
        if isBuilding(words) { return .buildingName }
        if containsPlate(line) { return .plate }
        return .other
    }

    /// "ABC 1234", "7XYZ123", "1AB-2345": 1 or 2 groups, 5-8 characters in all, capital letters
    /// and digits mixed. Allows for the fast reader's usual slips: a stray mark ("&BC1234",
    /// "FWTRPL_8") or a letter or two read in lowercase ("IbC1234").
    static func isPlate(_ line: String, words _: [String]) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        // Prices, sizes, times, links: punctuation that plates never have.
        guard trimmed.rangeOfCharacter(from: CharacterSet(charactersIn: ".,$%:/€£@#+=?!()")) == nil else { return false }
        let cleaned = trimmed.filter { !"&_'*•·|\"`~^".contains($0) }
        let groups = cleaned.components(separatedBy: CharacterSet(charactersIn: " -")).filter { !$0.isEmpty }
        guard (1...2).contains(groups.count), groups.allSatisfy({ $0.allSatisfy { $0.isLetter || $0.isNumber } }) else { return false }
        // Plates are printed in capitals: at most 2 letters (and at most half) misread as lowercase.
        // "iPhone15" or "Room 12b" aren't plates.
        let letters = cleaned.filter(\.isLetter)
        let lower = letters.filter(\.isLowercase).count
        guard lower <= 2, lower * 2 <= letters.count else { return false }
        let code = groups.joined().uppercased()
        guard (5...8).contains(code.count),
              code.contains(where: \.isNumber), code.contains(where: \.isLetter) else { return false }
        // Not a plate: ordinals and times ("21ST", "10PM"), or a word plus a number ("ROOM 12", "TERPS 2026").
        if code.range(of: #"^\d+(ST|ND|RD|TH|AM|PM)$"#, options: .regularExpression) != nil { return false }
        if groups.count == 2, groups[0].allSatisfy(\.isLetter), groups[0].count >= 4 { return false }
        // Picture sizes: "1300x899" (often read with O for 0).
        if code.range(of: #"^[0-9OIL]{2,4}X[0-9OIL]{2,4}$"#, options: .regularExpression) != nil { return false }
        return true
    }

    /// A plate inside a longer line: the reader often runs neighbouring plates, or a plate and
    /// its state name, into one line ("HYi 9 TB JNKYio 1506 MK"). Tries each word and each pair
    /// of neighbouring words; if one is a plate, the line is blurred.
    static func containsPlate(_ line: String) -> Bool {
        let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.count >= 3 else { return false }   // 1-2 words: isPlate already judged the whole line
        for i in tokens.indices {
            if isPlate(tokens[i], words: []) { return true }
            if i + 1 < tokens.count, isPlate(tokens[i] + " " + tokens[i + 1], words: []) { return true }
        }
        return false
    }

    /// A street word plus at least one other word ("MAIN ST", "14TH STREET"), or a route marker
    /// followed by a number ("I 95", "US 1", "EXIT 27").
    static func isStreet(_ words: [String]) -> Bool {
        if words.count >= 2, words.contains(where: streetWords.contains),
           words.contains(where: { !streetWords.contains($0) && !["N", "S", "E", "W", "NE", "NW", "SE", "SW"].contains($0) }) {
            return true
        }
        for (i, w) in words.enumerated() where routeWords.contains(w) && i + 1 < words.count {
            // A lone "I" is too common in garbled text ("IRII I 3 4"): only short lines like "I 95".
            if w == "I", words.count > 2 { continue }
            if words[i + 1].allSatisfy(\.isNumber) || words[i + 1].range(of: #"^\d+[A-Z]?$"#, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    /// A building word plus a name ("MCKELDIN LIBRARY", "VAN MUNCHING HALL"), or a local place.
    static func isBuilding(_ words: [String]) -> Bool {
        if words.contains(where: localPlaces.contains) { return true }
        return words.count >= 2 && words.contains(where: buildingWords.contains)
            && words.contains(where: { !buildingWords.contains($0) && $0.count >= 2 })
    }
}

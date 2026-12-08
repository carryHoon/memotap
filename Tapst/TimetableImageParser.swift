//
//  TimetableImageParser.swift
//  Tapst (MemoTap)
//
//  Reads a weekly timetable screenshot (e.g. 에브리타임) and turns it into
//  timetable entries: weekday + start time + "수업명·강의실번호".
//
//  How it works (all on-device):
//  1. OCR the whole image to find the weekday header (월 화 수 목 금 …) → column x-positions.
//  2. OCR the time column (9, 10, 11, 12, 1, 2 …) and detect the horizontal grid
//     lines next to it → a y-position ↔ time-of-day mapping.
//  3. Scan each weekday column for colored blocks (the classes) → exact top edge = start time.
//  4. OCR each block on its own crop: the larger leading line(s) are the class name,
//     the rest is the location, from which the room number is extracted.
//

import Foundation
import CoreGraphics
import ImageIO
import Vision

/// One class recognized from a timetable image.
nonisolated struct ImportedClass: Identifiable, Hashable {
    let id = UUID()
    var weekday: Int // 1=Sun ... 7=Sat
    var hour: Int
    var minute: Int
    /// Text stored in the timetable: "수업명·강의실번호" (just the name if no room).
    /// Editable in the import preview.
    var text: String

    init(weekday: Int, hour: Int, minute: Int, title: String, room: String) {
        self.weekday = weekday
        self.hour = hour
        self.minute = minute
        self.text = room.isEmpty ? title : "\(title)·\(room)"
    }

    var minutesOfDay: Int { hour * 60 + minute }
}

nonisolated enum TimetableImportError: Error {
    case unreadableImage
    case noWeekdayHeader
    case noTimeLabels
    case noClasses
}

nonisolated enum TimetableImageParser {

    /// Parses timetable image data. Heavy (OCR + pixel scan) — call off the main thread.
    static func parse(imageData: Data) throws -> [ImportedClass] {
        guard let image = loadImage(imageData), let bitmap = Bitmap(image) else {
            throw TimetableImportError.unreadableImage
        }
        let width = CGFloat(bitmap.width), height = CGFloat(bitmap.height)

        // 1) Weekday columns from the header.
        let fullText = try recognize(image)
        let headers = weekdayHeaders(in: fullText)
        guard headers.count >= 2 else { throw TimetableImportError.noWeekdayHeader }
        let centers = headers.map(\.centerX)
        let spacing = zip(centers, centers.dropFirst()).map { $1 - $0 }.min() ?? 0
        guard spacing > 10 else { throw TimetableImportError.noWeekdayHeader }
        let headerBottom = headers.map(\.bottom).max() ?? 0
        let firstColumnLeft = centers[0] - spacing / 2

        // 2) Time axis: labels in the time column, anchored to the grid lines beside them.
        let stripRect = CGRect(x: 0, y: headerBottom, width: max(firstColumnLeft, 1),
                               height: height - headerBottom)
        let timeLabels = try hourLabels(in: image, strip: stripRect)
        let gridLines = horizontalLines(in: bitmap,
                                        xRange: max(0, firstColumnLeft - spacing * 0.25)..<max(1, firstColumnLeft - 2),
                                        yFrom: Int(headerBottom) - 4)
        guard let axis = TimeAxis(labels: timeLabels, gridLines: gridLines) else {
            throw TimetableImportError.noTimeLabels
        }

        // 3) + 4) Colored blocks per column → start time + OCR'd text.
        var result: [ImportedClass] = []
        for header in headers {
            let left = max(0, header.centerX - spacing / 2 + 3)
            let right = min(width, header.centerX + spacing / 2 - 3)
            let runs = coloredRuns(in: bitmap, xFrom: Int(header.centerX - spacing * 0.42),
                                   xTo: Int(header.centerX + spacing * 0.42),
                                   yFrom: Int(headerBottom) + 2,
                                   minHeight: Int(axis.pointsPerHour * 0.2))
            for run in runs {
                let rect = CGRect(x: left, y: CGFloat(run.lowerBound),
                                  width: right - left, height: CGFloat(run.count))
                guard let crop = image.cropping(to: rect) else { continue }
                let (title, room) = try classText(in: crop)
                guard !title.isEmpty else { continue }
                let minutes = axis.minutes(atY: CGFloat(run.lowerBound))
                guard (0..<(24 * 60)).contains(minutes) else { continue }
                result.append(ImportedClass(weekday: header.weekday, hour: minutes / 60,
                                            minute: minutes % 60, title: title, room: room))
            }
        }
        guard !result.isEmpty else { throw TimetableImportError.noClasses }
        return result.sorted { ($0.weekday, $0.minutesOfDay) < ($1.weekday, $1.minutesOfDay) }
    }

    // MARK: Image loading

    /// Decodes with EXIF orientation applied, capped to a sane size for OCR/pixel work.
    private static func loadImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2400,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    // MARK: OCR

    private struct TextLine {
        let text: String
        let rect: CGRect // pixel coordinates, top-left origin
        let candidate: VNRecognizedText
        let imageSize: CGSize

        /// Pixel rect of a substring (falls back to the whole line).
        func rect(of range: Range<String.Index>) -> CGRect {
            guard let box = try? candidate.boundingBox(for: range)?.boundingBox else { return rect }
            return pixelRect(box, imageSize)
        }

        /// Average width of the Hangul syllables in this line (nil if none).
        var hangulWidth: CGFloat? {
            let widths = text.indices
                .filter { text[$0].unicodeScalars.first.map { (0xAC00...0xD7A3).contains($0.value) } ?? false }
                .map { rect(of: $0..<text.index(after: $0)).width }
            return widths.isEmpty ? nil : widths.reduce(0, +) / CGFloat(widths.count)
        }
    }

    private static func recognize(_ image: CGImage) throws -> [TextLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ko-KR", "en-US"]
        request.usesLanguageCorrection = false // keep class names/room numbers verbatim
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let size = CGSize(width: image.width, height: image.height)
        return (request.results ?? []).compactMap { obs in
            guard let top = obs.topCandidates(1).first else { return nil }
            return TextLine(text: top.string, rect: pixelRect(obs.boundingBox, size),
                            candidate: top, imageSize: size)
        }
    }

    private static func pixelRect(_ normalized: CGRect, _ size: CGSize) -> CGRect {
        CGRect(x: normalized.minX * size.width,
               y: (1 - normalized.maxY) * size.height,
               width: normalized.width * size.width,
               height: normalized.height * size.height)
    }

    // MARK: Weekday header

    private struct WeekdayHeader {
        let weekday: Int
        let centerX: CGFloat
        let bottom: CGFloat
    }

    private static let koreanWeekdays: [Character: Int] = ["일": 1, "월": 2, "화": 3, "수": 4, "목": 5, "금": 6, "토": 7]
    private static let englishWeekdays: [String: Int] = ["sun": 1, "mon": 2, "tue": 3, "wed": 4, "thu": 5, "fri": 6, "sat": 7]

    /// Finds the weekday labels. Only lines made up purely of weekday names count,
    /// so a class like "수학" can't be mistaken for the 수 column.
    private static func weekdayHeaders(in lines: [TextLine]) -> [WeekdayHeader] {
        var found: [Int: (rect: CGRect, weekday: Int)] = [:]
        func add(_ weekday: Int, _ rect: CGRect) {
            // Keep the topmost occurrence per weekday.
            if let existing = found[weekday], existing.rect.minY <= rect.minY { return }
            found[weekday] = (rect, weekday)
        }
        for line in lines {
            let text = line.text
            let stripped = text.filter { !$0.isWhitespace }
            if !stripped.isEmpty, stripped.allSatisfy({ koreanWeekdays[$0] != nil }) {
                for idx in text.indices where koreanWeekdays[text[idx]] != nil {
                    add(koreanWeekdays[text[idx]]!, line.rect(of: idx..<text.index(after: idx)))
                }
                continue
            }
            let words = text.split(whereSeparator: \.isWhitespace)
            let codes = words.map { String($0.prefix(3)).lowercased() }
            if !words.isEmpty, codes.allSatisfy({ englishWeekdays[$0] != nil }) {
                for (word, code) in zip(words, codes) {
                    add(englishWeekdays[code]!, line.rect(of: word.startIndex..<word.endIndex))
                }
            }
        }
        return found.values
            .map { WeekdayHeader(weekday: $0.weekday, centerX: $0.rect.midX, bottom: $0.rect.maxY) }
            .sorted { $0.centerX < $1.centerX }
    }

    // MARK: Time axis

    private struct HourLabel {
        let hour24: Int
        let rect: CGRect
    }

    /// OCRs the time column on its own (small single digits are found far more
    /// reliably on a crop) and converts 12-hour labels to a running 24-hour clock.
    private static func hourLabels(in image: CGImage, strip: CGRect) throws -> [HourLabel] {
        guard let crop = image.cropping(to: strip.integral) else { return [] }
        let lines = try recognize(crop)
        let parsed: [(Int, CGRect)] = lines.compactMap { line in
            let digits = line.text.filter(\.isNumber)
            guard !digits.isEmpty, digits.count <= 2, line.text.count <= 4,
                  let value = Int(digits), (0...24).contains(value) else { return nil }
            let rect = line.rect.offsetBy(dx: strip.minX, dy: strip.minY)
            return (value, rect)
        }
        .sorted { $0.1.midY < $1.1.midY }

        var labels: [HourLabel] = []
        var previous = -1
        for (value, rect) in parsed {
            var hour = value
            while hour <= previous { hour += 12 } // 11, 12, 1 → 11, 12, 13
            guard hour <= 24 else { break }
            labels.append(HourLabel(hour24: hour, rect: rect))
            previous = hour
        }
        return labels
    }

    /// Maps a y-position to minutes since midnight: y = intercept + pointsPerHour * hour.
    private struct TimeAxis {
        let intercept: CGFloat
        let pointsPerHour: CGFloat

        init?(labels: [HourLabel], gridLines: [Int]) {
            // Each hour row starts at the grid line just above its label.
            let anchors: [(h: CGFloat, y: CGFloat)] = labels.map { label in
                let line = gridLines.last { CGFloat($0) <= label.rect.midY && label.rect.midY - CGFloat($0) < label.rect.height * 4 }
                return (CGFloat(label.hour24), line.map { CGFloat($0) } ?? label.rect.minY - 4)
            }
            let hours = Set(anchors.map(\.h))
            if hours.count >= 2 {
                // Least-squares fit through all anchors.
                let n = CGFloat(anchors.count)
                let mh = anchors.map(\.h).reduce(0, +) / n
                let my = anchors.map(\.y).reduce(0, +) / n
                let cov = anchors.map { ($0.h - mh) * ($0.y - my) }.reduce(0, +)
                let varH = anchors.map { ($0.h - mh) * ($0.h - mh) }.reduce(0, +)
                guard varH > 0 else { return nil }
                pointsPerHour = cov / varH
                intercept = my - pointsPerHour * mh
            } else if let anchor = anchors.first, gridLines.count >= 2 {
                let gaps = zip(gridLines, gridLines.dropFirst()).map { CGFloat($1 - $0) }.sorted()
                pointsPerHour = gaps[gaps.count / 2]
                intercept = anchor.y - pointsPerHour * anchor.h
            } else {
                return nil
            }
            guard pointsPerHour > 5 else { return nil }
        }

        /// Minutes since midnight, rounded to the nearest 5 minutes.
        func minutes(atY y: CGFloat) -> Int {
            let raw = (y - intercept) / pointsPerHour * 60
            return Int((raw / 5).rounded()) * 5
        }
    }

    /// Rows inside `xRange` that are almost entirely a different shade than the
    /// background — the hour grid lines. Returns the first y of each line.
    private static func horizontalLines(in bitmap: Bitmap, xRange: Range<CGFloat>, yFrom: Int) -> [Int] {
        let xs = Array(Int(xRange.lowerBound)..<Int(xRange.upperBound))
        guard xs.count >= 4 else { return [] }
        let ys = max(0, yFrom)..<bitmap.height
        // Background = median luminance of the strip.
        var samples: [Double] = []
        for y in stride(from: ys.lowerBound, to: ys.upperBound, by: 4) {
            for x in xs { samples.append(bitmap.luma(x, y)) }
        }
        guard !samples.isEmpty else { return [] }
        samples.sort()
        let background = samples[samples.count / 2]

        var lines: [Int] = []
        var inLine = false
        for y in ys {
            let hits = xs.filter { abs(bitmap.luma($0, y) - background) > 10 }.count
            let isLine = Double(hits) >= Double(xs.count) * 0.85
            if isLine && !inLine { lines.append(y) }
            inLine = isLine
        }
        return lines
    }

    // MARK: Class blocks

    /// Vertical runs of colored (class block) rows within a column. Runs split
    /// on any gap or a clear change of block color.
    private static func coloredRuns(in bitmap: Bitmap, xFrom: Int, xTo: Int, yFrom: Int, minHeight: Int) -> [Range<Int>] {
        let xs = Array(stride(from: max(0, xFrom), to: min(bitmap.width, xTo), by: 2))
        guard !xs.isEmpty else { return [] }

        var runs: [Range<Int>] = []
        var start: Int?
        var runColor: (r: Double, g: Double, b: Double)?
        var colorChangeStart: Int?
        var gap = 0

        func close(at end: Int) {
            if let s = start, end - s >= max(minHeight, 8) { runs.append(s..<end) }
            start = nil
            runColor = nil
            colorChangeStart = nil
        }

        for y in max(0, yFrom)..<bitmap.height {
            var count = 0, nonWhite = 0
            var sum = (r: 0, g: 0, b: 0)
            for x in xs {
                let p = bitmap.rgb(x, y)
                if !Bitmap.isWhitish(p) { nonWhite += 1 }
                if Bitmap.isColored(p) {
                    count += 1
                    sum.r += p.r; sum.g += p.g; sum.b += p.b
                }
            }
            // White text over a block hides part of the color, so judge the row by
            // its non-white pixels only (a white background row has almost none).
            let colored = Double(nonWhite) >= Double(xs.count) * 0.15
                && Double(count) >= Double(nonWhite) * 0.6
            if colored {
                if start == nil { start = y }
                // Compare block colors only on text-free rows — antialiased text skews the
                // average — and only split once the new color holds for a few rows.
                if count == xs.count {
                    let c = (r: Double(sum.r) / Double(count), g: Double(sum.g) / Double(count), b: Double(sum.b) / Double(count))
                    if let rc = runColor {
                        let distance = abs(c.r - rc.r) + abs(c.g - rc.g) + abs(c.b - rc.b)
                        if distance > 45 { // back-to-back blocks of different colors?
                            if colorChangeStart == nil { colorChangeStart = y }
                            if let change = colorChangeStart, y - change >= 4 {
                                close(at: change)
                                start = change
                                runColor = c
                                colorChangeStart = nil
                            }
                        } else {
                            colorChangeStart = nil
                        }
                    } else {
                        runColor = c
                    }
                } else {
                    colorChangeStart = nil
                }
                gap = 0
            } else if start != nil {
                gap += 1
                if gap > 2 { close(at: y - gap + 1); gap = 0 }
            }
        }
        if start != nil { close(at: bitmap.height - gap) }
        return runs
    }

    /// Reads one block: the leading line(s) set in the larger title font are the class
    /// name; the rest is the location, reduced to its room number
    /// ("정보과학관 21202 (이준호강의실)" → "21202").
    private static func classText(in crop: CGImage) throws -> (title: String, room: String) {
        let lines = try recognize(crop).sorted { $0.rect.minY < $1.rect.minY }
        guard let first = lines.first else { return ("", "") }

        // Hangul glyphs are fixed-width, so their width tells the title font (bold,
        // larger) from the location font far more reliably than OCR line heights.
        let refWidth = lines.lazy.compactMap(\.hangulWidth).first
        let titleCount = max(1, lines.prefix { line in
            if let ref = refWidth, let w = line.hangulWidth { return w >= ref * 0.87 }
            return line.rect.height >= first.rect.height * 0.85 // no Hangul: compare heights
        }.count)

        let title = lines.prefix(titleCount).map { $0.text.trimmingCharacters(in: .whitespaces) }.joined()
        let location = lines.dropFirst(titleCount).map { $0.text.trimmingCharacters(in: .whitespaces) }.joined()
        return (title, roomNumber(from: location))
    }

    /// Last number-like token of the location, ignoring parenthesized notes.
    static func roomNumber(from location: String) -> String {
        let withoutNotes = location.replacingOccurrences(of: #"\([^)]*\)?"#, with: " ", options: .regularExpression)
        let pattern = try? NSRegularExpression(pattern: #"[A-Za-z]*\d[\dA-Za-z\-]*"#)
        let ns = withoutNotes as NSString
        let matches = pattern?.matches(in: withoutNotes, range: NSRange(location: 0, length: ns.length)) ?? []
        if let last = matches.last { return ns.substring(with: last.range) }
        return withoutNotes.trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Bitmap

/// RGBA8 copy of an image for pixel sampling (row 0 = top).
nonisolated private struct Bitmap {
    let width: Int
    let height: Int
    private let pixels: [UInt8]

    init?(_ image: CGImage) {
        let width = image.width, height = image.height
        self.width = width
        self.height = height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        pixels = buffer
    }

    func rgb(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
        let i = (y * width + x) * 4
        return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
    }

    func luma(_ x: Int, _ y: Int) -> Double {
        let p = rgb(x, y)
        return 0.299 * Double(p.r) + 0.587 * Double(p.g) + 0.114 * Double(p.b)
    }

    /// Saturated enough to be a class block (gray grid/background and white text are not).
    static func isColored(_ p: (r: Int, g: Int, b: Int)) -> Bool {
        let hi = max(p.r, p.g, p.b), lo = min(p.r, p.g, p.b)
        return hi - lo >= 35 && hi >= 70
    }

    /// White/near-white (block text or a light background).
    static func isWhitish(_ p: (r: Int, g: Int, b: Int)) -> Bool {
        min(p.r, p.g, p.b) >= 215
    }
}

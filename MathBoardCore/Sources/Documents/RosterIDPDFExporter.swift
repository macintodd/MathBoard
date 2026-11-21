//
//  RosterIDPDFExporter.swift
//  MathBoardCore — Documents module
//
//  Generates PDF exports for classroom rosters and student Alternate IDs.
//  Two formats:
//    .list   — Single-spaced list; class name header, then Name + Alternate ID columns.
//    .idTags — 2 × 10 grid of cut-out tickets; dashed inner dividers, name + ID per cell.
//

#if canImport(UIKit)
import UIKit
import Foundation

public enum RosterIDExportFormat: Sendable {
    case list
    case idTags
}

enum RosterIDPDFExporter {

    // MARK: - Page / grid constants

    private static let pageWidth:  CGFloat = 612   // US Letter portrait @ 72 dpi
    private static let pageHeight: CGFloat = 792
    private static let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792)

    private static let listMarginH: CGFloat = 48
    private static let listMarginV: CGFloat = 48

    private static let tagColumns   = 2
    private static let tagRows      = 10
    private static let tagMarginH:  CGFloat = 18
    private static let tagMarginV:  CGFloat = 18
    private static let tagWidth:    CGFloat = (612 - 36) / 2   // 288 pt = 4 in
    private static let tagHeight:   CGFloat = (792 - 36) / 10  // 75.6 pt ≈ 1.05 in

    // MARK: - Public API

    /// Generate and write to a temporary file; caller owns the file until it deletes it.
    static func saveToTemporaryFile(
        for classrooms: [Classroom],
        format: RosterIDExportFormat
    ) throws -> URL {
        let data = generatePDF(for: classrooms, format: format)
        let name = exportFileName(for: classrooms, format: format)
        let url  = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        try data.write(to: url)
        return url
    }

    static func generatePDF(for classrooms: [Classroom], format: RosterIDExportFormat) -> Data {
        switch format {
        case .list:   return generateListPDF(for: classrooms)
        case .idTags: return generateIDTagsPDF(for: classrooms)
        }
    }

    // MARK: - Helpers

    private static func exportFileName(for classrooms: [Classroom], format: RosterIDExportFormat) -> String {
        let suffix = format == .list ? "ID-List" : "ID-Tags"
        let base: String
        if classrooms.count == 1 {
            base = sanitize(classrooms[0].name)
        } else {
            base = "Student-IDs"
        }
        return "\(base)-\(suffix).pdf"
    }

    private static func sanitize(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
    }

    // MARK: - List PDF

    private struct ListState {
        var y: CGFloat = 48
    }

    private static func generateListPDF(for classrooms: [Classroom]) -> Data {
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)
        return renderer.pdfData { ctx in
            var s = ListState()

            for classroom in classrooms {
                let sorted = classroom.students.sorted {
                    ($0.lastName, $0.firstName) < ($1.lastName, $1.firstName)
                }

                // Each class always starts on a fresh page.
                ctx.beginPage()
                s.y = listMarginV

                drawListClassHeader(classroom.name, studentCount: sorted.count, s: &s)
                drawListColumnHeaders(s: &s)

                for student in sorted {
                    if s.y + 18 > pageHeight - listMarginV {
                        ctx.beginPage()
                        s.y = listMarginV
                        drawListContinuationHeader(classroom.name, s: &s)
                        drawListColumnHeaders(s: &s)
                    }
                    drawListStudentRow(student, s: &s)
                }
            }
        }
    }

    // MARK: List drawing helpers

    private static func drawListClassHeader(_ name: String, studentCount: Int, s: inout ListState) {
        let left  = listMarginH
        let right = pageWidth - listMarginH

        // Class name
        let titleAttr: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 18, weight: .bold),
            .foregroundColor: UIColor.black
        ]
        name.draw(at: CGPoint(x: left, y: s.y), withAttributes: titleAttr)

        // Student count badge to the right
        let countSimple = "\(studentCount) \(studentCount == 1 ? "student" : "students")"
        let countAttr: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: UIColor(white: 0, alpha: 0.45)
        ]
        let countSize = (countSimple as NSString).size(withAttributes: countAttr)
        countSimple.draw(
            at: CGPoint(x: right - countSize.width, y: s.y + 4),
            withAttributes: countAttr
        )

        s.y += 24

        // Horizontal rule
        rule(from: CGPoint(x: left, y: s.y),
             to:   CGPoint(x: right, y: s.y),
             alpha: 0.30, lineWidth: 0.75)
        s.y += 8
    }

    private static func drawListContinuationHeader(_ name: String, s: inout ListState) {
        let left  = listMarginH

        let attr: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: UIColor(white: 0, alpha: 0.60)
        ]
        "\(name) (continued)".draw(at: CGPoint(x: left, y: s.y), withAttributes: attr)
        s.y += 20
    }

    private static func drawListColumnHeaders(s: inout ListState) {
        let left         = listMarginH
        let right        = pageWidth - listMarginH
        let usable       = right - left
        let nameColWidth = usable * 0.65
        let idColX       = left + nameColWidth

        let attr: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: UIColor.systemGray
        ]
        "NAME".draw(at: CGPoint(x: left, y: s.y), withAttributes: attr)
        "ALTERNATE ID".draw(at: CGPoint(x: idColX, y: s.y), withAttributes: attr)
        s.y += 15

        rule(from: CGPoint(x: left, y: s.y),
             to:   CGPoint(x: right, y: s.y),
             alpha: 0.15, lineWidth: 0.5)
        s.y += 5
    }

    private static func drawListStudentRow(_ student: RosterStudent, s: inout ListState) {
        let left         = listMarginH
        let right        = pageWidth - listMarginH
        let usable       = right - left
        let nameColWidth = usable * 0.65
        let idColX       = left + nameColWidth

        // Truncation paragraph style
        let ps = NSMutableParagraphStyle()
        ps.lineBreakMode = .byTruncatingTail

        let nameAttr: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 12, weight: .regular),
            .foregroundColor: UIColor.black,
            .paragraphStyle: ps
        ]
        let idAttr: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: UIColor.black
        ]

        let lastName  = student.lastName.trimmingCharacters(in: .whitespaces)
        let firstName = student.firstName.trimmingCharacters(in: .whitespaces)
        let fullName: String = {
            if lastName.isEmpty && firstName.isEmpty { return "(unnamed)" }
            if lastName.isEmpty  { return firstName }
            if firstName.isEmpty { return lastName }
            return "\(lastName), \(firstName)"
        }()

        let nameRect = CGRect(x: left, y: s.y, width: nameColWidth - 12, height: 16)
        NSAttributedString(string: fullName, attributes: nameAttr).draw(in: nameRect)

        let idText = student.alternateStudentID.isEmpty ? "—" : student.alternateStudentID
        idText.draw(at: CGPoint(x: idColX, y: s.y), withAttributes: idAttr)

        s.y += 18
    }

    // MARK: - ID Tags PDF

    private static func generateIDTagsPDF(for classrooms: [Classroom]) -> Data {
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)
        return renderer.pdfData { ctx in
            var drewAnyPage = false

            for classroom in classrooms {
                let entries: [(name: String, id: String)] = classroom.students
                    .filter { !$0.alternateStudentID.isEmpty }
                    .sorted { ($0.lastName, $0.firstName) < ($1.lastName, $1.firstName) }
                    .map { student in
                        let first = student.firstName.trimmingCharacters(in: .whitespaces)
                        let last  = student.lastName.trimmingCharacters(in: .whitespaces)
                        let name: String = {
                            if first.isEmpty && last.isEmpty { return "(unnamed)" }
                            if last.isEmpty  { return first }
                            if first.isEmpty { return last }
                            return "\(first) \(last)"
                        }()
                        return (name: name, id: student.alternateStudentID)
                    }

                if entries.isEmpty { continue }

                // Each class starts on a fresh page.
                var idx = 0
                while idx < entries.count {
                    ctx.beginPage()
                    drawIDTagsPage(entries: entries, startAt: idx, className: classroom.name)
                    idx += tagColumns * tagRows
                    drewAnyPage = true
                }
            }

            if !drewAnyPage { ctx.beginPage() }
        }
    }

    // MARK: ID tag page drawing

    private static func drawIDTagsPage(
        entries: [(name: String, id: String)],
        startAt start: Int,
        className: String
    ) {
        let onThisPage = min(tagColumns * tagRows, entries.count - start)
        let fullRows   = Int(ceil(Double(onThisPage) / Double(tagColumns)))

        // Draw dashed cut lines (inner dividers only; no outer border to keep it clean)
        let dashPattern: [CGFloat] = [5, 4]
        let cutColor = UIColor(white: 0, alpha: 0.30)

        // Inner vertical divider (between column 0 and column 1)
        for col in 1..<tagColumns {
            let x     = tagMarginH + CGFloat(col) * tagWidth
            let topY  = tagMarginV
            let botY  = tagMarginV + CGFloat(fullRows) * tagHeight
            dashedLine(from: CGPoint(x: x, y: topY), to: CGPoint(x: x, y: botY),
                       color: cutColor, dash: dashPattern)
        }

        // Inner horizontal dividers (between rows)
        for row in 1..<fullRows {
            let y     = tagMarginV + CGFloat(row) * tagHeight
            let leftX = tagMarginH
            let rightX = tagMarginH + CGFloat(tagColumns) * tagWidth
            dashedLine(from: CGPoint(x: leftX, y: y), to: CGPoint(x: rightX, y: y),
                       color: cutColor, dash: dashPattern)
        }

        // Outer border (solid, light) so the grid boundary is visible for cutting
        let borderPath = UIBezierPath(rect: CGRect(
            x: tagMarginH, y: tagMarginV,
            width: CGFloat(tagColumns) * tagWidth,
            height: CGFloat(fullRows) * tagHeight
        ))
        cutColor.setStroke()
        borderPath.lineWidth = 0.5
        borderPath.stroke()

        // Fill each cell
        for slot in 0..<onThisPage {
            let entry  = entries[start + slot]
            let col    = slot % tagColumns
            let row    = slot / tagColumns
            let tagRect = CGRect(
                x: tagMarginH + CGFloat(col) * tagWidth,
                y: tagMarginV + CGFloat(row) * tagHeight,
                width: tagWidth,
                height: tagHeight
            )
            drawIDTagCell(name: entry.name, id: entry.id, className: className, in: tagRect)
        }
    }

    private static func drawIDTagCell(name: String, id: String, className: String, in rect: CGRect) {
        let inset: CGFloat = 10
        let maxW = rect.width - inset * 2

        let nameAttr: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 14, weight: .semibold),
            .foregroundColor: UIColor.black
        ]
        let idAttr: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: UIColor(white: 0, alpha: 0.65)
        ]

        let nameNS = name as NSString
        let idNS   = id   as NSString
        let nameH  = nameNS.boundingRect(with: CGSize(width: maxW, height: 20),
                                          options: .usesLineFragmentOrigin,
                                          attributes: nameAttr, context: nil).height.rounded(.up)
        let idH    = idNS.boundingRect(with: CGSize(width: maxW, height: 16),
                                        options: .usesLineFragmentOrigin,
                                        attributes: idAttr, context: nil).height.rounded(.up)
        let nameW  = min(nameNS.size(withAttributes: nameAttr).width, maxW)
        let idW    = min(idNS.size(withAttributes: idAttr).width, maxW)
        let gap: CGFloat = 4
        let totalH = nameH + gap + idH

        let startY  = rect.minY + (rect.height - totalH) / 2
        let nameX   = rect.minX + (rect.width - nameW) / 2
        let idX     = rect.minX + (rect.width - idW)   / 2

        let ps = NSMutableParagraphStyle()
        ps.lineBreakMode = .byTruncatingTail

        name.draw(
            in: CGRect(x: nameX, y: startY, width: nameW, height: nameH + 2),
            withAttributes: nameAttr.merging([.paragraphStyle: ps]) { _, new in new }
        )
        id.draw(
            in: CGRect(x: idX, y: startY + nameH + gap, width: idW, height: idH + 2),
            withAttributes: idAttr.merging([.paragraphStyle: ps]) { _, new in new }
        )

        // Class name — small label in the bottom-right corner of the cell
        let classAttr: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 7, weight: .regular),
            .foregroundColor: UIColor(white: 0, alpha: 0.35)
        ]
        let classSize = (className as NSString).size(withAttributes: classAttr)
        className.draw(
            at: CGPoint(x: rect.maxX - classSize.width - 6, y: rect.maxY - classSize.height - 5),
            withAttributes: classAttr
        )
    }

    // MARK: - Drawing primitives

    private static func rule(from: CGPoint, to: CGPoint, alpha: CGFloat, lineWidth: CGFloat) {
        let path = UIBezierPath()
        path.move(to: from)
        path.addLine(to: to)
        UIColor(white: 0, alpha: alpha).setStroke()
        path.lineWidth = lineWidth
        path.stroke()
    }

    private static func dashedLine(
        from: CGPoint, to: CGPoint,
        color: UIColor, dash: [CGFloat]
    ) {
        let path = UIBezierPath()
        path.move(to: from)
        path.addLine(to: to)
        color.setStroke()
        path.lineWidth = 0.5
        path.setLineDash(dash, count: dash.count, phase: 0)
        path.stroke()
    }
}

#endif

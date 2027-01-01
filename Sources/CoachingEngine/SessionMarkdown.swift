import Foundation
import Store

/// Renders a session (transcript + debrief) as a standalone markdown document, and derives
/// a deterministic filename for it. A pure projection of the DB — no IO — so it is trivially
/// testable and re-exportable. Lives in CoachingEngine because it decodes the feedback JSON
/// columns using Highlight, which Store cannot import.
public enum SessionMarkdown {
    public static func render(_ detail: SessionDetail) -> String {
        beforeTranscript(detail) + transcript(detail)
    }

    /// Everything down to and including the transcript's heading.
    static func beforeTranscript(_ detail: SessionDetail) -> String {
        let s = detail.session
        var out = "# \(detail.company.name) — \(s.roundType.displayName)\n\n"

        out += dateLine(s)
        out += "- Duration: \(s.durationSeconds / 60) min\n"
        if !s.contextNotes.isEmpty { out += "- Notes: \(s.contextNotes)\n" }
        if !s.customInstructions.isEmpty { out += "- Custom criteria: \(s.customInstructions)\n" }
        out += "\n"

        if let f = detail.feedback {
            if let adv = f.advancementValue {
                out += "## Verdict: \(adv.displayName)\n\n"
                if !f.advancementRationale.isEmpty { out += "\(f.advancementRationale)\n\n" }
            }
            if !f.proseDebrief.isEmpty { out += "## Debrief\n\n\(f.proseDebrief)\n\n" }

            let dec = JSONDecoder()
            if let scores = try? dec.decode([String: Int].self, from: Data(f.scoresJSON.utf8)), !scores.isEmpty {
                out += "## Scores (1–5)\n\n- Overall: \(String(format: "%.1f", f.overallScore))\n"
                for key in scores.keys.sorted() { out += "- \(key): \(scores[key]!)\n" }
                out += "\n"
            }
            if let highs = try? dec.decode([Highlight].self, from: Data(f.highlightsJSON.utf8)), !highs.isEmpty {
                out += "## Highlights\n\n"
                for h in highs { out += "- [\(h.t)] \(h.note)\n" }
                out += "\n"
            }
            if let items = try? dec.decode([String].self, from: Data(f.actionItemsJSON.utf8)), !items.isEmpty {
                out += "## Action items\n\n"
                for i in items { out += "- \(i)\n" }
                out += "\n"
            }
            if let notes = try? dec.decode([Highlight].self, from: Data(f.processNotesJSON.utf8)), !notes.isEmpty {
                out += "## Process notes\n\n"
                for n in notes { out += "- [\(n.t)] \(n.note)\n" }
                out += "\n"
            }
            if !detail.tags.isEmpty {
                out += "## Weakness tags\n\n" + detail.tags.map { "`\($0)`" }.joined(separator: " ") + "\n\n"
            }
        }

        return out + "## Transcript\n\n"
    }

    static func transcript(_ detail: SessionDetail) -> String {
        detail.segments.map { "[\(formatTimestamp($0.tStart))] \($0.speaker.rawValue): \($0.text)\n" }.joined()
    }

    private static func utc(_ date: Date, _ format: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = format
        return f.string(from: date)
    }

    /// The header's date line. Also how `CoachingService.deleteExports` recognises our own file.
    static func dateLine(_ s: InterviewSession) -> String {
        "- Date: \(utc(s.date, "yyyy-MM-dd HH:mm"))\n"
    }

    /// Whether `name` is an export of this session under any company or round name it has had.
    static func isExportFilename(_ name: String, of s: InterviewSession) -> Bool {
        guard let id = s.id else { return false }
        return name.hasPrefix(utc(s.date, "yyyy-MM-dd") + "-") && name.hasSuffix("-\(id).md")
    }

    public static func filename(for detail: SessionDetail) -> String {
        let date = utc(detail.session.date, "yyyy-MM-dd")
        let company = slug(detail.company.name)
        let round = detail.session.roundType.rawValue
        let id = detail.session.id ?? 0
        return "\(date)-\(company)-\(round)-\(id).md"
    }

    /// "Acme Corp!" -> "acme-corp". Lowercase, non-alphanumerics collapse to single hyphens.
    static func slug(_ s: String) -> String {
        let mapped = s.lowercased().map { ($0.isLetter || $0.isNumber) ? $0 : "-" }
        let collapsed = String(mapped).split(separator: "-").joined(separator: "-")
        return collapsed.isEmpty ? "session" : collapsed
    }
}

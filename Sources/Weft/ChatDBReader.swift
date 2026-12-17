import Foundation
import SQLite3

// MARK: - AttributedBodyParser

/// `message.attributedBody` holds the message as an archived
/// NSAttributedString. `message.text` is NULL for rich-text messages (and
/// for tapbacks/reactions), so we need this to recover their content.
///
/// Messages writes the old NSArchiver "typedstream" format, not a keyed
/// archive, so that is read first, byte by byte. A keyed archive is also
/// accepted (fixtures, future versions), and a lossy text scan is the last
/// resort.
enum AttributedBodyParser {
    static func string(from data: Data) -> String? {
        // 1) The format Messages actually writes.
        if let s = typedStreamString(in: data) { return s }
        // 2) A keyed archive of an (mutable) attributed string.
        do {
            let classes: [AnyClass] = [
                NSAttributedString.self,
                NSMutableAttributedString.self,
                NSString.self,
                NSMutableString.self,
            ]
            if let attr = try NSKeyedUnarchiver.unarchivedObject(ofClasses: classes, from: data) as? NSAttributedString {
                let s = attr.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { return s }
            }
        } catch {
            // Fall through to the heuristic below.
        }
        // 3) Heuristic fallback: the archive usually embeds the raw string,
        //    so a lossy UTF-8 decode plus "longest printable run" recovers it.
        return longestPrintableRun(in: data)
    }

    /// The string inside an NSArchiver typedstream of an attributed string.
    ///
    /// Layout: a `streamtyped` header, the class chain
    /// (NSMutableAttributedString → NSAttributedString → NSObject), then the
    /// backing NSMutableString/NSString, whose value is written as the type
    /// tag `+` (0x2B, a C string) followed by a length and the UTF-8 bytes.
    /// Lengths are one byte, or 0x81 + UInt16 LE, or 0x82 + UInt32 LE.
    /// Everything after that (attribute runs, dictionaries) is ignored.
    /// Visible for unit tests.
    static func typedStreamString(in data: Data) -> String? {
        let bytes = [UInt8](data)
        guard bytes.count > 24, firstIndex(of: Array("streamtyped".utf8), in: bytes, from: 0, limit: 24) != nil else { return nil }
        // The backing string's class: NSMutableString as a rule, NSString
        // now and then. (NSAttributedString contains neither name.)
        let classes = ["NSMutableString", "NSString"].map { Array($0.utf8) }
        guard let found = classes
            .compactMap({ name in firstIndex(of: name, in: bytes, from: 0, limit: bytes.count).map { (at: $0, name: name) } })
            .min(by: { $0.at < $1.at }) else { return nil }
        // The value tag follows the class name within a few bytes
        // ("NSMutableString\0 \x01 \x94 \x84 \x01 +").
        let start = found.at + found.name.count
        guard let tagAt = firstIndex(of: [0x01, 0x2B], in: bytes, from: start, limit: min(bytes.count, start + 24)) else { return nil }
        var i = tagAt + 2
        guard i < bytes.count else { return nil }
        let length: Int
        switch bytes[i] {
        case 0x81:
            guard i + 2 < bytes.count else { return nil }
            length = Int(bytes[i + 1]) | (Int(bytes[i + 2]) << 8)
            i += 3
        case 0x82:
            guard i + 4 < bytes.count else { return nil }
            length = Int(bytes[i + 1]) | (Int(bytes[i + 2]) << 8) | (Int(bytes[i + 3]) << 16) | (Int(bytes[i + 4]) << 24)
            i += 5
        default:
            length = Int(bytes[i])
            i += 1
        }
        guard length > 0, i + length <= bytes.count,
              let text = String(bytes: bytes[i..<(i + length)], encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Index of the first occurrence of `needle` in `haystack` at or after
    /// `from`, looking no further than `limit`.
    private static func firstIndex(of needle: [UInt8], in haystack: [UInt8], from: Int, limit: Int) -> Int? {
        guard !needle.isEmpty, from >= 0 else { return nil }
        let last = min(limit, haystack.count) - needle.count
        guard last >= from else { return nil }
        var i = from
        while i <= last {
            if haystack[i] == needle[0] {
                var j = 1
                while j < needle.count && haystack[i + j] == needle[j] { j += 1 }
                if j == needle.count { return i }
            }
            i += 1
        }
        return nil
    }

    /// Names that appear in the archive and are never the message.
    private static let archiveNoise = ["streamtyped", "NSMutableAttributedString", "NSAttributedString", "NSMutableString",
                                       "NSString", "NSObject", "NSDictionary", "NSNumber", "NSValue", "NSArray",
                                       "__kIM", "__kNS", "NSFont", "NSColor", "NSParagraphStyle"]

    /// Visible so it can be unit-tested on platforms without NSKeyedUnarchiver data.
    static func longestPrintableRun(in data: Data) -> String? {
        let lossy = String(decoding: data, as: UTF8.self) // invalid bytes -> U+FFFD
        var best: String?
        for piece in lossy.split(separator: "\u{FFFD}") {
            // Length bytes and type tags sit right before the text.
            let cleaned = piece.drop(while: { $0.asciiValue.map { $0 < 0x20 } ?? false })
            let t = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.count > 3, t.rangeOfCharacter(from: .letters) != nil,
                  !archiveNoise.contains(where: { t.hasPrefix($0) }) else { continue }
            if t.count > (best?.count ?? 0) { best = t }
        }
        return best
    }
}

// MARK: - ChatDBReader

/// All SQLite access to ~/Library/Messages/chat.db.
///
/// An actor so the OpaquePointer handle can never be touched from two threads
/// at once (Swift 6 data-race safety). The database is always opened
/// READ-ONLY and closed after each operation — nothing is ever written.
///
/// Requires the user to grant Full Disk Access to the app; without it the
/// open fails with SQLITE_CANTOPEN and we surface a human-readable error.
actor ChatDBReader {
    static let shared = ChatDBReader()

    /// Tests use a small fixture database; the app always reads Messages'.
    private let pathOverride: String?
    init(path: String? = nil, testDelay: TimeInterval = 0, testReactionDelay: TimeInterval = 0) {
        pathOverride = path
        self.testDelay = testDelay
        self.testReactionDelay = testReactionDelay
    }

    /// Tests only: make loading a conversation (or its reactions) slow.
    private let testDelay: TimeInterval
    private let testReactionDelay: TimeInterval

    /// Decoded rich-text bodies (messages whose text is only in
    /// attributedBody), kept for the session so repeat searches are fast.
    private var decodedText: [Int64: (stamp: Int, text: String)] = [:]

    enum ReaderError: Error, LocalizedError {
        case noDatabase
        case accessDenied(String)
        case queryFailed(String)

        var errorDescription: String? {
            switch self {
            case .noDatabase:
                return String(localized: "No Messages database found at ~/Library/Messages/chat.db. Is the Messages app set up and signed in on this Mac?")
            case .accessDenied(let why):
                return String(localized: "Could not read the Messages database (\(why)). Grant Full Disk Access in System Settings > Privacy & Security > Full Disk Access.")
            case .queryFailed(let why):
                return String(localized: "Messages database query failed: \(why)")
            }
        }
    }

    private var dbPath: String {
        pathOverride ?? (NSHomeDirectory() as NSString).appendingPathComponent("Library/Messages/chat.db")
    }

    enum Access: Sendable {
        case ok
        /// macOS is blocking the Messages folder: Full Disk Access not granted.
        case noPermission
        /// Genuinely no Messages history on this Mac.
        case missing
    }

    /// Tells "not allowed to look" apart from "nothing there". Without Full
    /// Disk Access the Messages folder can't even be listed, which would
    /// otherwise look like a missing database.
    func checkAccess() -> Access {
        let folder = (dbPath as NSString).deletingLastPathComponent
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: folder)
        } catch let error as NSError {
            let posix = (error.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
            if error.code == NSFileReadNoPermissionError || posix == Int(EPERM) || posix == Int(EACCES) {
                return .noPermission
            }
            return .missing
        }
        guard databaseExists() else { return .missing }
        do {
            let db = try open()
            sqlite3_close(db)
            return .ok
        } catch {
            return .noPermission
        }
    }

    func databaseExists() -> Bool {
        FileManager.default.fileExists(atPath: dbPath)
    }

    /// True when we can actually open the database — i.e. Full Disk Access
    /// is granted (and the database exists).
    func fullDiskAccessOK() -> Bool {
        guard databaseExists() else { return false }
        do {
            let db = try open()
            sqlite3_close(db)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Public queries

    /// Every non-empty conversation, newest first, for the picker.
    func listChats() throws -> [ChatInfo] {
        let sql = """
            SELECT c.ROWID,
                   COALESCE(GROUP_CONCAT(DISTINCT h.id), ''),
                   COUNT(DISTINCT m.ROWID),
                   MAX(m.date),
                   (SELECT mm.text FROM message mm
                      JOIN chat_message_join j2 ON j2.message_id = mm.ROWID
                     WHERE j2.chat_id = c.ROWID ORDER BY mm.date DESC, mm.ROWID DESC LIMIT 1),
                   (SELECT mm.attributedBody FROM message mm
                      JOIN chat_message_join j2 ON j2.message_id = mm.ROWID
                     WHERE j2.chat_id = c.ROWID ORDER BY mm.date DESC, mm.ROWID DESC LIMIT 1),
                   c.guid,
                   COALESCE(c.service_name, '')
              FROM chat c
            LEFT JOIN chat_handle_join chj ON chj.chat_id = c.ROWID
            LEFT JOIN handle h ON h.ROWID = chj.handle_id
            LEFT JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
            LEFT JOIN message m ON m.ROWID = cmj.message_id
             GROUP BY c.ROWID
            HAVING COUNT(DISTINCT m.ROWID) > 0
             ORDER BY MAX(m.date) DESC
            """
        return try query(sql, bind: { _ in }) { stmt in
            let rowID = columnInt64(stmt, 0)
            let participants = columnString(stmt, 1) ?? ""
            let count = Int(columnInt64(stmt, 2))
            let lastDate: Date? = columnIsNull(stmt, 3) ? nil : ChatMessage.dateFromAppleTimestamp(columnInt64(stmt, 3))
            var snippet = columnString(stmt, 4) ?? ""
            if snippet.isEmpty, let blob = columnBlob(stmt, 5) {
                snippet = AttributedBodyParser.string(from: blob) ?? ""
            }
            return ChatInfo(
                id: rowID,
                participants: participants,
                messageCount: count,
                lastDate: lastDate,
                lastSnippet: snippet,
                guid: columnString(stmt, 6) ?? "",
                service: columnString(stmt, 7) ?? ""
            )
        }
    }

    /// Full transcript of one conversation, oldest first (UI shows oldest at top).
    /// - Parameter after: when set, only messages with ROWID greater than this are returned (polling).
    /// - Parameters:
    ///   - upTo: when set, only messages with ROWID up to and including this.
    ///   - newest: when set, only the newest N matching messages (still returned oldest first).
    ///   - oldest: when set (and `newest` isn't), only the oldest N.
    func fetchMessages(chatRowID: Int64, after: Int64? = nil, upTo: Int64? = nil, newest: Int? = nil, oldest: Int? = nil) throws -> [ChatMessage] {
        var sql = """
            SELECT m.ROWID, m.text, m.attributedBody, m.is_from_me, m.date,
                   COALESCE(h.id, ''), m.cache_has_attachments, m.guid
              FROM message m
              JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            LEFT JOIN handle h ON h.ROWID = m.handle_id
             WHERE cmj.chat_id = ?
               AND m.associated_message_guid IS NULL
            """
        // Skip tapbacks / reactions / threaded-reply metadata rows; they carry
        // associated_message_guid and would pollute the transcript.
        if after != nil { sql += " AND m.ROWID > ?" }
        if upTo != nil { sql += " AND m.ROWID <= ?" }
        if newest != nil {
            sql += " ORDER BY m.date DESC, m.ROWID DESC LIMIT ?"
        } else {
            sql += " ORDER BY m.date ASC, m.ROWID ASC"
            if oldest != nil { sql += " LIMIT ?" }
        }

        if testDelay > 0 { Thread.sleep(forTimeInterval: testDelay) }
        let rows: [ChatMessage] = try query(sql, bind: { stmt in
            var i: Int32 = 1
            sqlite3_bind_int64(stmt, i, chatRowID); i += 1
            if let after { sqlite3_bind_int64(stmt, i, after); i += 1 }
            if let upTo { sqlite3_bind_int64(stmt, i, upTo); i += 1 }
            if let limit = newest ?? oldest { sqlite3_bind_int64(stmt, i, Int64(limit)) }
        }) { stmt in
            let rowID = columnInt64(stmt, 0)
            var text = columnString(stmt, 1)
            if (text ?? "").isEmpty, let blob = columnBlob(stmt, 2) {
                text = AttributedBodyParser.string(from: blob)
            }
            let hasAttachments = columnInt64(stmt, 6) != 0
            let final = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !final.isEmpty || hasAttachments else { return nil } // drop empty/system rows
            let dateValue = columnInt64(stmt, 4)
            return ChatMessage(
                id: rowID,
                text: final.isEmpty ? "[attachment]" : final,
                isFromMe: columnInt64(stmt, 3) != 0,
                date: ChatMessage.dateFromAppleTimestamp(dateValue),
                handleId: columnString(stmt, 5) ?? "",
                guid: columnString(stmt, 7) ?? ""
            )
        }
        return newest != nil ? rows.reversed() : rows
    }

    /// Search several conversations at once, newest first. Plain-text
    /// messages are matched in SQL; messages whose text is stored only as
    /// rich text are decoded first and then matched (the raw stored bytes
    /// can't be searched reliably).
    func search(_ text: String, inChats chats: [Int64], limit: Int = 200) throws -> [(chat: Int64, message: ChatMessage)] {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !chats.isEmpty else { return [] }
        let escaped = q.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        let pattern = "%\(escaped)%"
        let placeholders = Array(repeating: "?", count: chats.count).joined(separator: ",")
        let columns = """
            SELECT m.ROWID, m.text, m.attributedBody, m.is_from_me, m.date,
                   COALESCE(h.id, ''), m.cache_has_attachments, m.guid, cmj.chat_id
              FROM message m
              JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            LEFT JOIN handle h ON h.ROWID = m.handle_id
             WHERE cmj.chat_id IN (\(placeholders))
               AND m.associated_message_guid IS NULL
            """
        func row(_ stmt: OpaquePointer?, body: String) -> (Int64, ChatMessage) {
            (columnInt64(stmt, 8), ChatMessage(
                id: columnInt64(stmt, 0), text: body, isFromMe: columnInt64(stmt, 3) != 0,
                date: ChatMessage.dateFromAppleTimestamp(columnInt64(stmt, 4)),
                handleId: columnString(stmt, 5) ?? "", guid: columnString(stmt, 7) ?? ""
            ))
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        // 1. Plain text: SQL does the matching.
        var hits: [(Int64, ChatMessage)] = try query(columns + " AND m.text LIKE ? ESCAPE '\\' ORDER BY m.date DESC LIMIT ?", bind: { stmt in
            var i: Int32 = 1
            for c in chats { sqlite3_bind_int64(stmt, i, c); i += 1 }
            sqlite3_bind_text(stmt, i, pattern, -1, transient); i += 1
            sqlite3_bind_int64(stmt, i, Int64(limit))
        }) { stmt in
            guard let body = columnString(stmt, 1), body.localizedCaseInsensitiveContains(q) else { return nil }
            return row(stmt, body: body)
        }

        // 2. Rich text only: decode (once per session), then match.
        var cache = decodedText
        let rich: [(Int64, ChatMessage)] = try query(columns + " AND (m.text IS NULL OR m.text = '') AND m.attributedBody IS NOT NULL", bind: { stmt in
            var i: Int32 = 1
            for c in chats { sqlite3_bind_int64(stmt, i, c); i += 1 }
        }) { stmt in
            let id = columnInt64(stmt, 0)
            guard let blob = columnBlob(stmt, 2) else { return nil }
            // Re-decode if the stored body changed (e.g. an edited message).
            let stamp = blob.hashValue
            let body: String
            if let known = cache[id], known.stamp == stamp {
                body = known.text
            } else {
                body = AttributedBodyParser.string(from: blob) ?? ""
                cache[id] = (stamp, body)
            }
            guard body.localizedCaseInsensitiveContains(q) else { return nil }
            return row(stmt, body: body)
        }
        decodedText = cache
        hits.append(contentsOf: rich)
        return Array(hits.sorted { $0.1.date > $1.1.date }.prefix(limit)).map { (chat: $0.0, message: $0.1) }
    }

    /// Attachments in a conversation, by message ROWID. Skips link-preview
    /// data and attachments Messages itself hides.
    func fetchAttachments(chatRowID: Int64, after: Int64 = 0) throws -> [Int64: [Attachment]] {
        let sql = """
            SELECT maj.message_id, a.ROWID, a.filename, COALESCE(a.mime_type, ''),
                   COALESCE(a.transfer_name, ''), COALESCE(a.total_bytes, 0)
              FROM attachment a
              JOIN message_attachment_join maj ON maj.attachment_id = a.ROWID
              JOIN chat_message_join cmj ON cmj.message_id = maj.message_id
             WHERE cmj.chat_id = ? AND maj.message_id > ?
               AND COALESCE(a.hide_attachment, 0) = 0
               AND a.filename IS NOT NULL
               AND a.filename NOT LIKE '%.pluginPayloadAttachment'
            """
        let home = NSHomeDirectory()
        let rows: [(Int64, Attachment)] = try query(sql, bind: { stmt in
            sqlite3_bind_int64(stmt, 1, chatRowID)
            sqlite3_bind_int64(stmt, 2, after)
        }) { stmt in
            guard let raw = columnString(stmt, 2) else { return nil }
            let path = raw.hasPrefix("~") ? home + raw.dropFirst() : raw
            let name = columnString(stmt, 4).flatMap { $0.isEmpty ? nil : $0 } ?? (path as NSString).lastPathComponent
            return (columnInt64(stmt, 0), Attachment(id: columnInt64(stmt, 1), path: path, mime: columnString(stmt, 3) ?? "", name: name, bytes: columnInt64(stmt, 5)))
        }
        return Dictionary(grouping: rows, by: \.0).mapValues { $0.map(\.1) }
    }

    /// Link previews Messages saved for link messages newer than `after`.
    func fetchLinkPreviews(chatRowID: Int64, after: Int64 = 0) throws -> [Int64: LinkPreview] {
        let payloads: [(Int64, Data)] = try query("""
            SELECT m.ROWID, m.payload_data
              FROM message m
              JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
             WHERE cmj.chat_id = ? AND m.ROWID > ?
               AND m.balloon_bundle_id = 'com.apple.messages.URLBalloonProvider'
               AND m.payload_data IS NOT NULL
            """, bind: { stmt in
                sqlite3_bind_int64(stmt, 1, chatRowID)
                sqlite3_bind_int64(stmt, 2, after)
            }) { stmt in columnBlob(stmt, 1).map { (columnInt64(stmt, 0), $0) } }
        guard !payloads.isEmpty else { return [:] }
        // The preview's images are saved as hidden files on the message,
        // in order; the preview refers to them by position.
        let home = NSHomeDirectory()
        let files: [(Int64, String)] = try query("""
            SELECT maj.message_id, a.filename
              FROM attachment a
              JOIN message_attachment_join maj ON maj.attachment_id = a.ROWID
              JOIN chat_message_join cmj ON cmj.message_id = maj.message_id
             WHERE cmj.chat_id = ? AND maj.message_id > ?
               AND a.filename LIKE '%.pluginPayloadAttachment'
             ORDER BY maj.message_id, a.ROWID
            """, bind: { stmt in
                sqlite3_bind_int64(stmt, 1, chatRowID)
                sqlite3_bind_int64(stmt, 2, after)
            }) { stmt in
                columnString(stmt, 1).map { raw in (columnInt64(stmt, 0), raw.hasPrefix("~") ? home + raw.dropFirst() : raw) }
            }
        let filesByMessage = Dictionary(grouping: files, by: \.0).mapValues { $0.map(\.1) }
        var result: [Int64: LinkPreview] = [:]
        for (id, data) in payloads {
            guard let parsed = LinkPreviewParser.parse(data) else { continue }
            let mine = filesByMessage[id] ?? []
            let image = parsed.imageIndex.flatMap { mine.indices.contains($0) ? mine[$0] : nil }
            result[id] = LinkPreview(url: parsed.url, title: parsed.title, site: parsed.site, imagePath: image)
        }
        return result
    }

    /// Newest real message (not a reaction) in a conversation — for the
    /// "new messages" dot on conversations you aren't looking at.
    func latestMessageRowID(chatRowID: Int64) throws -> Int64 {
        let sql = """
            SELECT COALESCE(MAX(m.ROWID), 0)
              FROM message m
              JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
             WHERE cmj.chat_id = ? AND m.associated_message_guid IS NULL
            """
        return try query(sql, bind: { sqlite3_bind_int64($0, 1, chatRowID) }) { columnInt64($0, 0) }.first ?? 0
    }

    /// Messages of yours that Messages itself recorded as failed: it noted an
    /// error, and the message was neither sent nor delivered. "Not marked
    /// delivered" alone means nothing (texts, and a phone that's off), so
    /// that never counts.
    func fetchFailedSends(chatRowID: Int64) throws -> Set<Int64> {
        Set(try query("""
            SELECT m.ROWID
              FROM message m
              JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
             WHERE cmj.chat_id = ? AND m.is_from_me = 1 AND m.associated_message_guid IS NULL
               AND COALESCE(m.error, 0) != 0
               AND COALESCE(m.is_sent, 0) = 0 AND COALESCE(m.is_delivered, 0) = 0
            """, bind: { sqlite3_bind_int64($0, 1, chatRowID) }) { columnInt64($0, 0) })
    }

    /// When each of these conversations last had a message (reactions don't
    /// count). The newest by arrival, which is a quick lookup however long
    /// the conversation is.
    func latestMessageDates(chats: [Int64]) throws -> [Int64: Date] {
        var out: [Int64: Date] = [:]
        for chat in chats {
            let found: [Date] = try query("""
                SELECT m.date
                  FROM chat_message_join cmj
                  JOIN message m ON m.ROWID = cmj.message_id
                 WHERE cmj.chat_id = ? AND m.associated_message_guid IS NULL
                 ORDER BY cmj.message_id DESC LIMIT 1
                """, bind: { sqlite3_bind_int64($0, 1, chat) }) { ChatMessage.dateFromAppleTimestamp(columnInt64($0, 0)) }
            if let date = found.first { out[chat] = date }
        }
        return out
    }

    /// Incoming messages (not yours, not reactions) newer than `after` — the
    /// count shown on a conversation and the Dock badge.
    func countIncoming(chatRowID: Int64, after: Int64) throws -> Int {
        let sql = """
            SELECT COUNT(*)
              FROM message m
              JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
             WHERE cmj.chat_id = ? AND m.ROWID > ?
               AND m.is_from_me = 0 AND m.associated_message_guid IS NULL
               AND COALESCE(m.is_read, 0) = 0   -- read in Messages = not new
            """
        return try query(sql, bind: { stmt in
            sqlite3_bind_int64(stmt, 1, chatRowID)
            sqlite3_bind_int64(stmt, 2, after)
        }) { Int(columnInt64($0, 0)) }.first ?? 0
    }

    /// The last `limit` messages up to and including `upTo`, oldest first —
    /// context for filing new messages in the background.
    func fetchContext(chatRowID: Int64, upTo: Int64, limit: Int) throws -> [ChatMessage] {
        try fetchMessages(chatRowID: chatRowID, upTo: upTo, newest: limit)
    }

    /// Reaction rows (adds and removals) in this conversation, oldest first.
    /// - Parameter after: only rows with ROWID greater than this (polling).
    func fetchReactions(chatRowID: Int64, after: Int64 = 0) throws -> [ReactionEvent] {
        let sql = """
            SELECT m.ROWID, m.associated_message_guid, m.associated_message_type,
                   m.associated_message_emoji, m.is_from_me, COALESCE(h.id, '')
              FROM message m
              JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            LEFT JOIN handle h ON h.ROWID = m.handle_id
             WHERE cmj.chat_id = ?
               AND m.ROWID > ?
               AND m.associated_message_guid IS NOT NULL
               AND ((m.associated_message_type BETWEEN 2000 AND 2007)
                 OR (m.associated_message_type BETWEEN 3000 AND 3007))
             ORDER BY m.date ASC, m.ROWID ASC
            """
        if testReactionDelay > 0 { Thread.sleep(forTimeInterval: testReactionDelay) }
        return try query(sql, bind: { stmt in
            sqlite3_bind_int64(stmt, 1, chatRowID)
            sqlite3_bind_int64(stmt, 2, after)
        }) { stmt in
            let type = columnInt64(stmt, 2)
            guard let associated = columnString(stmt, 1),
                  let emoji = ReactionEvent.emoji(forType: type, custom: columnString(stmt, 3)) else { return nil }
            return ReactionEvent(
                rowID: columnInt64(stmt, 0),
                targetGuid: ReactionEvent.targetGuid(from: associated),
                emoji: emoji,
                isFromMe: columnInt64(stmt, 4) != 0,
                isRemoval: type >= 3000,
                sender: columnInt64(stmt, 4) != 0 ? "" : (columnString(stmt, 5) ?? "")
            )
        }
    }

    // MARK: - Low-level helpers

    private func open() throws -> OpaquePointer {
        guard databaseExists() else { throw ReaderError.noDatabase }
        var db: OpaquePointer?
        let rc = dbPath.withCString { cPath in
            sqlite3_open_v2(cPath, &db, SQLITE_OPEN_READONLY, nil)
        }
        guard rc == SQLITE_OK, let db else {
            let why = (rc == SQLITE_CANTOPEN)
                ? "macOS blocked access — Full Disk Access is not granted"
                : "SQLite open error \(rc)"
            throw ReaderError.accessDenied(why)
        }
        // Messages is writing right now? Wait a moment rather than fail.
        sqlite3_busy_timeout(db, 2_000)
        return db
    }

    private func query<T>(
        _ sql: String,
        bind: (OpaquePointer?) -> Void,
        row: (OpaquePointer?) -> T?
    ) throws -> [T] {
        let db = try open()
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            let msg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown error"
            throw ReaderError.queryFailed(msg)
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        var out: [T] = []
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            if let value = row(stmt) { out.append(value) }
            rc = sqlite3_step(stmt)
        }
        // Stopped early (busy, damaged page, disk error)? A partial list must
        // never pass for the whole conversation.
        guard rc == SQLITE_DONE else {
            throw ReaderError.queryFailed(sqlite3_errmsg(db).map { String(cString: $0) } ?? "SQLite error \(rc)")
        }
        return out
    }

    private func columnIsNull(_ stmt: OpaquePointer?, _ index: Int32) -> Bool {
        sqlite3_column_type(stmt, index) == SQLITE_NULL
    }

    private func columnInt64(_ stmt: OpaquePointer?, _ index: Int32) -> Int64 {
        sqlite3_column_int64(stmt, index)
    }

    private func columnString(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard !columnIsNull(stmt, index), let p = sqlite3_column_text(stmt, index) else { return nil }
        return p.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
    }

    private func columnBlob(_ stmt: OpaquePointer?, _ index: Int32) -> Data? {
        guard !columnIsNull(stmt, index), let p = sqlite3_column_blob(stmt, index) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return nil }
        return Data(bytes: p, count: count)
    }
}

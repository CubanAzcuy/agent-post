import Foundation

// Agents, addresses and messages: the rules of the mailbox. The same rules, texts and file as the Python `post`.

let kinds = ["note", "quick", "deep", "reply", "done", "task", "ready", "result", "change-request"]
let general = "general"     // the project of an inbox that belongs to none: the owner's, for one
let namePattern = "[A-Za-z0-9][A-Za-z0-9._-]{0,39}"
let branchPattern = "[A-Za-z0-9][A-Za-z0-9._/-]{0,79}"

let schema = """
create table if not exists agents(id integer primary key, project text not null default 'general', branch text not null default '',
    name text not null, made integer not null, seen integer not null, unique(project, branch, name));
create table if not exists dicts(id integer primary key, data blob not null);
create table if not exists blobs(h blob primary key, d integer, n integer not null, z blob not null);
create table if not exists msgs(id integer primary key autoincrement, ts integer not null, src integer not null, dst integer not null,
    kind integer not null, re integer, read integer not null default 0, subj text not null, h blob);
create index if not exists unread on msgs(dst) where read = 0;
create index if not exists by_body on msgs(h) where h is not null;
create virtual table if not exists words using fts5(subj, body, content='', contentless_delete=1, detail=none);
create table if not exists roles(agent integer primary key, role text not null);
create table if not exists marks(msg integer primary key, sha text not null, role text not null, outcome text not null);
create table if not exists tasks(msg integer primary key, state text not null default 'open', files text not null default '', disk real not null default 0,
    device text not null default '', build integer not null default 0, sha text not null default '', freed real, ended integer, board text not null default '');
"""

func now() -> Int { Int(Date().timeIntervalSince1970) }
func dbPath() -> String {
    if let p = ProcessInfo.processInfo.environment["POST_DB"], !p.isEmpty { return p }
    return NSHomeDirectory() + "/Documents/ai docs/agent-post/post.db"
}

/// The groups of the first match of `pattern` that covers all of `s`. A group that took no part is nil.
func whole(_ pattern: String, _ s: String) -> [String?]? {
    guard let re = try? NSRegularExpression(pattern: "\\A(?:" + pattern + ")\\z") else { return nil }
    let ns = s as NSString
    guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
    return (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? nil : ns.substring(with: m.range(at: $0)) }
}

func all(_ pattern: String, in s: String, group: Int = 0) -> [String] {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
    let ns = s as NSString
    return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).compactMap { $0.range(at: group).location == NSNotFound ? nil : ns.substring(with: $0.range(at: group)) }
}

/// The text between quotes, the way Python shows it in a message.
func quoted(_ s: String) -> String {
    let q: Character = s.contains("'") && !s.contains("\"") ? "\"" : "'"
    var out = String(q)
    for c in s.unicodeScalars {
        switch c {
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\t": out += "\\t"
        case "\r": out += "\\r"
        case "'" where q == "'": out += "\\'"
        default: out.unicodeScalars.append(c)
        }
    }
    return out + String(q)
}

func tableSql(_ db: Db, _ name: String) throws -> String {
    try db.one("select sql from sqlite_master where type = 'table' and name = ?", [.text(name)])?[0].text.lowercased() ?? ""
}

func connect(_ path: String? = nil) throws -> Db {
    let path = path ?? dbPath()
    let new = !FileManager.default.fileExists(atPath: path)
    if new {
        let folder = (path as NSString).deletingLastPathComponent
        if !folder.isEmpty { try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
    }
    let db = try Db(path)
    if new { try db.run("pragma page_size = 1024") }       // small rows: less empty room in each page
    try db.run("pragma journal_mode = delete")              // no files beside the one
    try db.run("pragma synchronous = normal")
    try db.script(schema)
    if !(try db.run("pragma table_info(agents)").contains { $0[1].text == "project" }) {        // a file from before there were projects
        try db.script("""
            begin immediate;
            alter table agents rename to agents_old;
            create table agents(id integer primary key, project text not null default 'general', branch text not null default '',
                name text not null, made integer not null, seen integer not null, unique(project, branch, name));
            insert into agents(id, name, made, seen) select id, name, made, seen from agents_old;
            drop table agents_old;
            commit;
            """)
    }
    if !(try tableSql(db, "msgs").contains("autoincrement")) {         // a file from when a number could be given out again after `gc`
        try db.writing {
            if try tableSql(db, "msgs").contains("autoincrement") { return }     // somebody did it while this call waited
            try db.run("alter table msgs rename to msgs_old")
            try db.run("drop index if exists unread")
            try db.run("drop index if exists by_body")
            for statement in schema.components(separatedBy: ";") where statement.contains(" msgs(") { try db.run(statement) }
            try db.run("insert into msgs(id, ts, src, dst, kind, re, read, subj, h) select id, ts, src, dst, kind, re, read, subj, h from msgs_old")
            try db.run("drop table msgs_old")
        }
    }
    if try tableSql(db, "blobs").contains("without rowid") {       // bodies are long rows, which a table without rowid stores badly
        try db.writing {
            if !(try tableSql(db, "blobs").contains("without rowid")) { return }
            try db.run("alter table blobs rename to blobs_old")
            try db.run("create table blobs(h blob primary key, d integer, n integer not null, z blob not null)")
            try db.run("insert into blobs(h, d, n, z) select h, d, n, z from blobs_old")
            try db.run("drop table blobs_old")
        }
    }
    if try db.one("select count(*) from dicts")![0].int == 0 { try db.run("insert or ignore into dicts(id, data) values (1, ?)", [.blob(seed)]) }
    return db
}

// ---- text

/// Python's slice of the lines FROM-TO, counted from 1.
func linesOf(_ text: String, _ span: String?) throws -> String {
    guard let span, !span.isEmpty else { return text }
    guard let m = whole("(\\d+)(?:-(\\d+))?", span), let a = Int(m[1] ?? "") else { throw Fail("lines are given as FROM-TO, for example 10-40") }
    let b = m[2].flatMap { Int($0) } ?? a
    let rows = text.components(separatedBy: "\n")
    let from = min(max(a, 1) - 1, rows.count), to = min(max(b, 0), rows.count)
    return from < to ? rows[from..<to].joined(separator: "\n") : ""
}

func runGit(_ words: [String]) -> (code: Int32, out: [UInt8], err: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = ["git", "--no-optional-locks"] + words
    let out = Pipe(), err = Pipe()
    p.standardOutput = out
    p.standardError = err
    p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return (127, [], "git can't be run") }
    var said = Data()
    let reader = Thread { said = err.fileHandleForReading.readDataToEndOfFile() }
    reader.start()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    while !reader.isFinished { usleep(1000) }
    return (p.terminationStatus, Array(data), String(decoding: said, as: UTF8.self))
}

func expanded(_ path: String) -> String { path == "~" || path.hasPrefix("~/") ? NSHomeDirectory() + path.dropFirst() : path }

func readGit(_ ref: String) throws -> String {
    guard let m = whole("git:(.+?)@([0-9A-Za-z_./-]+):([^#]+)(?:#(\\d+(?:-\\d+)?))?", ref), let repo = m[1], let commit = m[2], let path = m[3] else {
        throw Fail("a git key is git:REPO@COMMIT:PATH or git:REPO@COMMIT:PATH#FROM-TO")
    }
    var dir: ObjCBool = false
    if commit.hasPrefix("-") || !FileManager.default.fileExists(atPath: expanded(repo), isDirectory: &dir) || !dir.boolValue { throw Fail("no such repo: " + repo) }
    let r = runGit(["-C", expanded(repo), "show", commit + ":" + path])
    if r.code != 0 { throw Fail(r.err.trimmingCharacters(in: .whitespacesAndNewlines)) }
    return try linesOf(shown(r.out), m[4])
}

// ---- agents

struct Home { var project: String; var branch: String; var name: String? }

/// PROJECT/NAME@BRANCH as its parts; what is left out is nil.
func parse(_ text: String) throws -> (project: String?, name: String, branch: String?) {
    guard let m = whole("(?:(\(namePattern))/)?(\(namePattern))(?:@(\(branchPattern)))?", text.trimmingCharacters(in: .whitespacesAndNewlines)), let name = m[2] else {
        throw Fail("an address is NAME, PROJECT/NAME, NAME@BRANCH or PROJECT/NAME@BRANCH; a name is 1 to 40 letters, digits, dots, dashes or underscores: " + quoted(text))
    }
    return (m[1], name, m[3])
}

func checked(_ what: String, _ text: String?, _ pattern: String) throws -> String? {
    guard let text, !text.isEmpty else { return nil }
    if whole(pattern, text) == nil { throw Fail("not a \(what): \(quoted(text))") }
    return text
}

/// The address as it is shown: without the project where that is the reader's own. `home` nil shows it always.
func full(_ project: String, _ branch: String, _ name: String, _ home: String? = general) -> String {
    (project == home ? "" : project + "/") + name + (branch.isEmpty ? "" : "@" + branch)
}

func findAgent(_ db: Db, _ project: String, _ branch: String, _ name: String) throws -> Int? {
    try db.one("select id from agents where project = ? and branch = ? and name = ?", [.text(project), .text(branch), .text(name)])?[0].int
}

func makeAgent(_ db: Db, _ project: String, _ branch: String, _ name: String) throws -> Int {
    if let id = try findAgent(db, project, branch, name) { return id }
    // Two sessions may make the same inbox at the same moment: the second finds the first's.
    let t = Val.int(Int64(now()))
    try db.run("insert or ignore into agents(project, branch, name, made, seen) values (?, ?, ?, ?, ?)", [.text(project), .text(branch), .text(name), t, t])
    return try findAgent(db, project, branch, name) ?? 0
}

/// The inbox an address names, as seen from `home`. A part that is left out is looked for nearest first:
/// the sender's own branch, then no branch, then the only inbox of that name in the project, then the same outside any project.
func resolve(_ db: Db, _ text: String, _ home: Home, make: Bool = false) throws -> Int {
    let (project, name, branch) = try parse(text)
    let places = project.map { [$0] } ?? [home.project] + (home.project != general ? [general] : [])
    for place in places {
        let tries = branch.map { [$0] } ?? (place == home.project && !home.branch.isEmpty ? [home.branch] : []) + [""]
        for b in tries { if let id = try findAgent(db, place, b, name) { return id } }
        if branch == nil {
            let rows = try db.run("select id from agents where project = ? and name = ?", [.text(place), .text(name)])
            if rows.count == 1 { return rows[0][0].int }
            if rows.count > 1 { break }
        }
    }
    if make { return try makeAgent(db, places[0], branch ?? "", name) }
    let near = try db.run("select project, branch, name from agents where name = ? order by project, branch", [.text(name)]).map { full($0[0].text, $0[1].text, $0[2].text, nil) }
    throw Fail("nobody is called \(text) in \(home.project). " + (near.isEmpty ? "`post who -a` lists every inbox." : "There are: " + near.joined(separator: ", ") + "."))
}

// ---- messages

@discardableResult
func send(_ db: Db, _ src: Int, _ dst: Int, _ kind: String, _ subject: String, _ body: [UInt8]? = nil, _ re: Int? = nil) throws -> Int {
    let subj = subject.unicodeScalars.split { $0.properties.isWhitespace }.map { String(String.UnicodeScalarView($0)) }.joined(separator: " ")
    if subj.isEmpty { throw Fail("a message needs a subject: one line that says what it is about") }
    if subj.unicodeScalars.count > 200 { throw Fail("the subject is one line of at most 200 characters; put the rest in the body") }
    return try db.writing {     // the body, the header and the words, or none of them
        let h = try (body?.isEmpty ?? true) ? nil : putBlob(db, body!)
        try db.run("insert into msgs(ts, src, dst, kind, re, subj, h) values (?, ?, ?, ?, ?, ?, ?)",
                   [.int(Int64(now())), .int(Int64(src)), .int(Int64(dst)), .int(Int64(kinds.firstIndex(of: kind) ?? 0)), re.map { .int(Int64($0)) } ?? .null, .text(subj), h.map { .blob($0) } ?? .null])
        let id = db.lastId
        let text = h == nil ? "" : String(String.UnicodeScalarView(shown(body!).unicodeScalars.prefix(ftsBodyMax)))
        try db.run("insert into words(rowid, subj, body) values (?, ?, ?)", [.int(Int64(id)), .text(subj), .text(text)])
        return id
    }
}

func age(_ ts: Int, _ at: Int? = nil) -> String {
    let s = max(0, (at ?? now()) - ts)
    for (unit, n) in [("d", 86400), ("h", 3600), ("m", 60)] where s >= n { return "\(s / n)\(unit)" }
    return "\(s)s"
}

func size(_ n: Int?) -> String {
    guard let n else { return "-" }
    return n < 1024 ? "\(n)B" : n < 1_048_576 ? String(format: "%.1fK", Double(n) / 1024) : String(format: "%.1fM", Double(n) / 1_048_576)
}

let head = """
    select m.id, m.ts, a.name, b.name, m.kind, m.re, m.read, m.subj, m.h, (select n from blobs where h = m.h),
           a.project, a.branch, b.project, b.branch
    from msgs m join agents a on a.id = m.src join agents b on b.id = m.dst
    """ + " "

func headerLine(_ r: [Val], home: String? = general) -> String {
    let mark = r[6].int != 0 ? " " : "*"
    let reply = r[5].isNull || r[5].int == 0 ? "" : " re#\(r[5].int)"
    let kind = kinds.indices.contains(r[4].int) ? kinds[r[4].int] : "note"
    return "\(mark)#\(r[0].int) \(full(r[10].text, r[11].text, r[2].text, home))>\(full(r[12].text, r[13].text, r[3].text, home)) \(kind)\(reply) \(age(r[1].int)) \(size(r[9].isNull ? nil : r[9].int)) | \(r[7].text)"
}

struct Stats { var file = 0, messages = 0, unread = 0, bodies = 0, sent = 0, raw = 0, stored = 0, dictionaries = 0 }

func stats(_ db: Db, _ path: String? = nil) throws -> Stats {
    let path = path ?? dbPath()
    let b = try db.one("select coalesce(sum(n), 0), coalesce(sum(length(z)), 0), count(*) from blobs")!
    let m = try db.one("select count(*), coalesce(sum(read = 0), 0) from msgs")!
    return Stats(file: ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0, messages: m[0].int, unread: m[1].int, bodies: b[2].int,
                 sent: try db.one("select coalesce(sum(b.n), 0) from msgs m join blobs b on b.h = m.h")![0].int, raw: b[0].int, stored: b[1].int,
                 dictionaries: try db.one("select count(*) from dicts")![0].int)
}

// ---- the dictionary

private func isSpace(_ b: UInt8) -> Bool { b == 32 || (b >= 9 && b <= 13) }
private func stripped(_ p: ArraySlice<UInt8>) -> [UInt8] {
    var s = p
    while let f = s.first, isSpace(f) { s = s.dropFirst() }
    while let l = s.last, isSpace(l) { s = s.dropLast() }
    return Array(s)
}
private func wordStart(_ b: UInt8) -> Bool { (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95 }
private func wordPart(_ b: UInt8) -> Bool { wordStart(b) || (b >= 45 && b <= 58) }       // - . / 0-9 :

/// A new dictionary from the bodies there are: lines and words that come often, the most useful at the end. nil when there is too little.
func train(_ db: Db) throws -> Int? {
    var counts: [[UInt8]: Int] = [:]
    for row in try db.run("select h from blobs") {
        guard let h = row[0].blob else { continue }
        let text = try getBlob(db, h)
        var pieces = text.split(separator: 10, omittingEmptySubsequences: false).map { stripped($0) }
        var i = 0
        while i < text.count {
            if wordStart(text[i]) {
                var j = i + 1
                while j < text.count, wordPart(text[j]) { j += 1 }
                if j - i >= 4 { pieces.append(stripped(text[i..<j])); i = j; continue }
            }
            i += 1
        }
        var seen = Set<[UInt8]>()
        for piece in pieces where piece.count >= 4 && piece.count <= 200 && !seen.contains(piece) {
            seen.insert(piece)
            counts[piece, default: 0] += 1
        }
    }
    let worth = counts.filter { $0.value >= 3 }.map { (score: $0.value * $0.key.count, piece: $0.key) }
        .sorted { $0.score != $1.score ? $0.score > $1.score : $1.piece.lexicographicallyPrecedes($0.piece) }
    var out: [[UInt8]] = [], used = 0
    for w in worth {
        if used + w.piece.count + 1 > dictMax - seed.count { break }
        out.append(w.piece)
        used += w.piece.count + 1
    }
    if out.isEmpty { return nil }
    let data = seed + Array(out.reversed().joined(separator: [10]))
    try db.run("insert into dicts(data) values (?)", [.blob(Array(data.suffix(dictMax)))])
    return db.lastId
}

func repack(_ db: Db) throws -> Int {
    var saved = 0
    for row in try db.run("select h, d, z from blobs") {
        guard let h = row[0].blob else { continue }
        let z = row[2].blob ?? []
        let (nd, nz) = try encode(db, try getBlob(db, h))
        if nz.count < z.count {
            try db.run("update blobs set d = ?, z = ? where h = ?", [nd.map { .int(Int64($0)) } ?? .null, .blob(nz), .blob(h)])
            saved += z.count - nz.count
        }
    }
    try db.run("delete from dicts where id != ? and id not in (select distinct d from blobs where d is not null and d > 0)", [.int(Int64(try newestDict(db).id))])
    return saved
}

/// The bodies that mail still needs: those of the messages there are, and every one that these name as blob:KEY, in a subject or in a body.
func namedBodies(_ db: Db) throws -> Set<[UInt8]> {
    let every = try db.run("select h from blobs").compactMap { $0[0].blob }
    var keep = Set(try db.run("select distinct h from msgs where h is not null").compactMap { $0[0].blob })
    var texts = try db.run("select subj from msgs").map { $0[0].text }
    var look = Array(keep)
    while true {
        // Read byte for byte, so a body that is not text is searched too.
        texts += try look.map { String(decoding: try getBlob(db, $0), as: Unicode.ASCII.self) }
        let keys = Set(texts.flatMap { all("blob:([0-9a-f]{4,\(hashBytes * 2)})", in: $0, group: 1) })
        look = every.filter { h in !keep.contains(h) && keys.contains { hex(h).hasPrefix($0) } }
        if look.isEmpty { return keep }
        keep.formUnion(look)
        texts = []
    }
}

import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#else
import Darwin
#endif

// post: a small, fast mailbox for AI sessions on one machine. The command line.
// The same commands, words and file as the Python `post` it replaces (kept beside it as post.py).

signal(SIGPIPE, SIG_IGN)

/// Writes bytes to standard output. A reader that went away ends the command quietly.
func out(_ bytes: [UInt8]) {
    var sent = 0
    while sent < bytes.count {
        let n = bytes[sent...].withUnsafeBytes { write(1, $0.baseAddress, $0.count) }
        if n <= 0 { if errno == EINTR { continue }; exit(errno == EPIPE ? 0 : 1) }
        sent += n
    }
}
func say(_ line: String) { out(Array((line + "\n").utf8)) }
func complain(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

let usage = """
usage: post [--as NAME] [--project NAME] [--branch NAME] COMMAND ...

A small, fast mailbox for AI sessions on one machine.

commands:
  send TO SUBJECT [BODY] [-f FILE] [-k KIND] [-r ID] [--new]
                      send a message; BODY - reads it from standard input
                      kinds: note quick deep reply done task ready result change-request
  send TO SUBJECT -k ready -c COMMIT
                      from the code role: this commit is ready to be judged
  send TO SUBJECT -k result -c COMMIT -o pass|fail|info
                      from another role: what it found on that commit
  inbox [-a] [-n N]   one line for each new message; -a shows read ones too
  get ID [-l FROM-TO] [--peek]
                      read a message, which marks it read
  thread ID           a message with what it answers and its answers, one line each
  put FILE            keep a file or standard input (-) once, and get its key
  cat KEY [-l FROM-TO]
                      what a key names: blob:KEY, blob:KEY#FROM-TO, git:REPO@COMMIT:PATH#FROM-TO
  find WORD... [-n N] [-a]
                      messages that have all these words; -a looks in every project
  who [-a]            the inboxes of your project; -a of every project
  join ROLE           your inbox holds that role (code, test, review, ...) from now on
  status [COMMIT]     where each required role stands on a commit; ends with 1 until all have passed
  roles [--init] [--hook]
                      the project's roles file; --init writes one, --hook makes git check each commit
  check-commit        what that hook runs: refuses files outside the committing session's role
  check-branch HOOK   what the branch hooks run: a session moves a protected branch only to a commit that passed
  task TO SUBJECT [BODY] [--files A,B] [--disk GB] [--device NAME] [--build] [--board RUN]
                      from the plan role: a task for one session; refused while the project's limits say no
  done ID [--freed GB] [--drop]
                      the task's session: it has deleted its build folders. The planner: closes the task
  plan                the limits as they stand, and every task in flight with what it waits on
  here                the project and branch of the folder you are in
  wait [--timeout S] [--every S]
                      end when there is mail (run it in the background to be woken)
  stats               how much there is and how much room it takes
  train               learn a dictionary from the mail there is, and pack every body again
  gc [--days N] [--blobs]
                      remove read messages older than some days
  serve [--port N]    a page to watch the mail on

options:
  --as NAME           who you are: NAME or PROJECT/NAME@BRANCH (or set POST_ID)
  --project NAME      the project you work in (or set POST_PROJECT); without one: general
  --branch NAME       the branch you work on, if your inbox is for that branch only (or set POST_BRANCH)
"""

func wrong(_ text: String) -> Never {
    complain("usage: post [--as NAME] [--project NAME] [--branch NAME] COMMAND ...\npost: error: " + text)
    exit(2)
}

/// What each command takes: options with a value, options without, and how many words (at least, at most).
let commands: [String: (valued: [String: String], flags: [String: String], words: ClosedRange<Int>)] = [
    "send": (["-f": "file", "--file": "file", "-k": "kind", "--kind": "kind", "-r": "re", "--re": "re", "-c": "commit", "--commit": "commit", "-o": "outcome", "--outcome": "outcome", "--role": "role", "-t": "task", "--task": "task"], ["--new": "new"], 2...3),
    "join": (["--roles": "roles"], [:], 1...1),
    "status": (["--roles": "roles"], [:], 0...1),
    "roles": (["--roles": "roles"], ["--init": "init", "--hook": "hook"], 0...0),
    "check-commit": (["--roles": "roles", "--role": "role"], [:], 0...0),
    "check-branch": (["--roles": "roles", "--role": "role"], [:], 0...3),
    "task": (["-f": "file", "--file": "file", "--files": "files", "--disk": "disk", "--device": "device", "--board": "board", "--need": "need", "--roles": "roles"], ["--build": "build"], 2...3),
    "done": (["--freed": "freed", "--roles": "roles"], ["--drop": "drop"], 1...1),
    "plan": (["--roles": "roles"], [:], 0...0),
    "inbox": (["-n": "n"], ["-a": "all", "--all": "all"], 0...0),
    "get": (["-l": "lines", "--lines": "lines"], ["--peek": "peek"], 1...1),
    "thread": ([:], [:], 1...1),
    "put": ([:], [:], 1...1),
    "cat": (["-l": "lines", "--lines": "lines"], [:], 1...1),
    "find": (["-n": "n"], ["-a": "all", "--all": "all"], 1...10_000),
    "who": ([:], ["-a": "all", "--all": "all"], 0...0),
    "here": ([:], [:], 0...0),
    "wait": (["--timeout": "timeout", "--every": "every"], [:], 0...0),
    "stats": ([:], [:], 0...0),
    "train": ([:], [:], 0...0),
    "gc": (["--days": "days"], ["--blobs": "blobs"], 0...0),
    "serve": (["--port": "port"], [:], 0...0),
]
let everywhere = ["--as": "me", "--project": "project", "--branch": "branch"]

struct Asked {
    var command = ""
    var words: [String] = []
    var options: [String: String] = [:]
    var flags: Set<String> = []
    var home = Home(project: general, branch: "", name: nil)
    func int(_ name: String, _ otherwise: Int) -> Int {
        guard let v = options[name] else { return otherwise }
        guard let n = Int(v.trimmingCharacters(in: .whitespaces)) else { wrong("argument \(name): invalid int value: \(quoted(v))") }
        return n
    }
    func number(_ name: String, _ otherwise: Double) -> Double {
        guard let v = options[name] else { return otherwise }
        guard let n = Double(v.trimmingCharacters(in: .whitespaces)) else { wrong("argument \(name): invalid float value: \(quoted(v))") }
        return n
    }
    func id() -> Int {
        guard let n = Int(words[0]) else { wrong("argument id: invalid int value: \(quoted(words[0]))") }
        return n
    }
}

/// Options may stand anywhere, before or after the command and between its words. After -- everything is a word.
func read(_ argv: [String]) -> Asked {
    var a = Asked()
    var valued = everywhere
    for c in commands.values { valued.merge(c.valued) { old, _ in old } }
    var words: [String] = [], given: [(name: String, value: String?, written: String)] = []
    var i = 0
    while i < argv.count {
        let w = argv[i]
        i += 1
        if w == "--" { words += argv[i...]; break }
        if !w.hasPrefix("-") || w == "-" || whole("-\\d+", w) != nil { words.append(w); continue }
        if w == "-h" || w == "--help" { say(usage); exit(0) }
        var name = w, value: String?
        if w.hasPrefix("--"), let eq = w.firstIndex(of: "=") { name = String(w[..<eq]); value = String(w[w.index(after: eq)...]) }
        else if !w.hasPrefix("--") && w.count > 2 { name = String(w.prefix(2)); value = String(w.dropFirst(2)) }      // -n5
        if valued[name] != nil && value == nil {
            if i >= argv.count { wrong("argument \(name): expected one argument") }
            value = argv[i]
            i += 1
        }
        given.append((name, value, w))
    }
    guard let command = words.first else { wrong("the following arguments are required: COMMAND") }
    guard let takes = commands[command] else { wrong("argument COMMAND: invalid choice: \(quoted(command)) (choose from \(commands.keys.sorted().map(quoted).joined(separator: ", ")))") }
    a.command = command
    a.words = Array(words.dropFirst())
    for g in given {
        if let key = everywhere[g.name] ?? takes.valued[g.name], let value = g.value { a.options[key] = value }
        else if let key = takes.flags[g.name], g.value == nil { a.flags.insert(key) }
        else { wrong("unrecognized arguments: \(g.written)") }
    }
    if a.words.count < takes.words.lowerBound { wrong("\(command): too few arguments") }
    if a.words.count > takes.words.upperBound { wrong("unrecognized arguments: \(a.words[takes.words.upperBound...].joined(separator: " "))") }
    if let k = a.options["kind"], !kinds.contains(k) { wrong("argument -k/--kind: invalid choice: \(quoted(k)) (choose from \(kinds.map(quoted).joined(separator: ", ")))") }
    return a
}

/// The project and branch this call is made from: from the address in --as, else --project and --branch, else the environment.
func homeOf(_ a: Asked) throws -> Home {
    let env = ProcessInfo.processInfo.environment
    func first(_ values: String?...) -> String? { values.compactMap { $0 }.first { !$0.isEmpty } }
    let given = first(a.options["me"], env["POST_ID"]) ?? ""
    let parts = given.isEmpty ? nil : try parse(given)
    let project = try parts?.project ?? checked("project", first(a.options["project"], env["POST_PROJECT"]), namePattern) ?? general
    let branch = try parts?.branch ?? checked("branch", first(a.options["branch"], env["POST_BRANCH"]), branchPattern) ?? ""
    return Home(project: project, branch: branch, name: parts?.name)
}

func me(_ db: Db, _ a: Asked) throws -> Int {
    guard let name = a.home.name else { throw Fail("say who you are: --as NAME, or set POST_ID") }
    let id = try makeAgent(db, a.home.project, a.home.branch, name)
    try db.run("update agents set seen = ? where id = ?", [.int(Int64(now())), .int(Int64(id))])
    return id
}

func readFile(_ path: String) throws -> [UInt8] {
    if path == "-" { return Array(FileHandle.standardInput.readDataToEndOfFile()) }
    let fd = open(path, O_RDONLY)
    if fd < 0 { throw Fail(String(cString: strerror(errno)) + ": " + path) }
    defer { close(fd) }
    var out: [UInt8] = [], chunk = [UInt8](repeating: 0, count: 1 << 16)
    while true {
        let n = Foundation.read(fd, &chunk, chunk.count)
        if n < 0 { throw Fail(String(cString: strerror(errno)) + ": " + path) }
        if n == 0 { return out }
        out.append(contentsOf: chunk[0..<n])
    }
}

func run(_ a: Asked, _ db: Db) throws {
    let home = a.home.project
    switch a.command {
    case "send":
        let src = try me(db, a)
        let dst = try resolve(db, a.words[0], a.home, make: a.flags.contains("new"))
        var body: [UInt8]?
        if let file = a.options["file"], !file.isEmpty { body = try readFile(file) }
        else if a.words.count > 2 { body = a.words[2] == "-" ? try readFile("-") : a.words[2].isEmpty ? nil : Array(a.words[2].utf8) }
        let re = a.options["re"] == nil ? nil : a.int("re", 0)
        let kind = a.options["kind"] ?? ((re ?? 0) != 0 ? "reply" : "note")
        if let re, re != 0 {
            let there = try db.one("select 1 from msgs where id = ?", [.int(Int64(re))])
            if there == nil { throw Fail("there is no message #\(re) to answer") }
        }
        let mark = try markFor(db, src, kind, commit: a.options["commit"], outcome: a.options["outcome"], forRole: a.options["role"])
        let task = try taskForReady(db, src, a.options["task"], kind: kind, home: home)
        let id = try db.writing {
            let id = try send(db, src, dst, kind, a.words[1], body, re)
            if let task, let mark { try db.run("update tasks set sha = ? where msg = ?", [.text(mark.sha), .int(Int64(task))]) }
            if let mark { try db.run("insert into marks(msg, sha, role, outcome) values (?, ?, ?, ?)", [.int(Int64(id)), .text(mark.sha), .text(mark.role), .text(mark.outcome)]) }
            return id
        }
        let to = try db.one("select project, branch, name from agents where id = ?", [.int(Int64(dst))])!
        say("sent #\(id) to \(full(to[0].text, to[1].text, to[2].text, home))")
        if let task, let mark, let key = try db.one("select board from tasks where msg = ?", [.int(Int64(task))])?[0].text, !key.isEmpty { tell(key, ["log": "ready: commit \(mark.sha.prefix(12)), mail #\(id)", "progress": 70]) }
    case "inbox":
        let aid = try me(db, a)
        let everything = a.flags.contains("all")
        let rows = try db.run(head + "where m.dst = ? " + (everything ? "" : "and m.read = 0 ") + "order by m.id desc limit ?", [.int(Int64(aid)), .int(Int64(a.int("n", 30)))])
        if rows.isEmpty { return say(everything ? "nothing" : "nothing new") }
        for r in rows.reversed() { say(headerLine(r, home: home)) }
    case "get":
        let id = a.id()
        let aid = try me(db, a)
        guard let r = try db.one(head + "where m.id = ?", [.int(Int64(id))]) else { throw Fail("no message #\(id)") }
        say(headerLine(r, home: home))
        if let h = r[8].blob { say(try linesOf(shown(try getBlob(db, h)), a.options["lines"])) }
        if !a.flags.contains("peek") {
            try db.run("update msgs set read = ? where id = ? and dst = ? and read = 0", [.int(Int64(now())), .int(Int64(id)), .int(Int64(aid))])
            // A task that is on the board is claimed there the first time its session reads it.
            if db.changes == 1, let key = try db.one("select board from tasks where msg = ? and state = 'open'", [.int(Int64(id))])?[0].text, !key.isEmpty {
                _ = board("POST", "/api/tasks/\(key)/claim", ["agent": full(r[12].text, r[13].text, r[3].text, home)])
            }
        }
    case "thread":
        let id = a.id()
        _ = try me(db, a)
        var top = id
        while true {
            guard let r = try db.one("select re from msgs where id = ?", [.int(Int64(top))]) else { throw Fail("no message #\(id)") }
            // What it answers may have been removed by `gc`: then this is the top of what is left.
            if r[0].isNull || r[0].int == 0 { break }
            let above = try db.one("select 1 from msgs where id = ?", [r[0]])
            if above == nil { break }
            top = r[0].int
        }
        var ids = [top], wave = [top]
        while !wave.isEmpty {
            wave = try db.run("select id from msgs where re in (\(marks(wave.count))) order by id", wave.map { .int(Int64($0)) }).map { $0[0].int }
            ids += wave
        }
        for r in try db.run(head + "where m.id in (\(marks(ids.count))) order by m.id", ids.map { .int(Int64($0)) }) { say(headerLine(r, home: home)) }
    case "put":
        let data = try readFile(a.words[0])
        if data.isEmpty { throw Fail("nothing to keep") }
        say("blob:" + hex(try putBlob(db, data)))
    case "cat":
        var key = a.words[0]
        if key.hasPrefix("git:") { return out(Array(try readGit(key).utf8)) }
        var span = a.options["lines"]
        if let at = key.firstIndex(of: "#") { span = String(key[key.index(after: at)...]); key = String(key[..<at]) }
        if key.hasPrefix("blob:") { key.removeFirst(5) }
        let data = try getBlob(db, try findBlob(db, key))
        // Whole, byte for byte: what was put may not be text.
        if let span, !span.isEmpty { out(Array(try linesOf(shown(data), span).utf8)) } else { out(data) }
    case "find":
        let words = all("[\\p{L}\\p{N}]+", in: a.words.joined(separator: " "))      // the index splits a name like snake_case into its words, so the question must too
        if words.isEmpty { throw Fail("give at least one word to look for") }
        let n = a.int("n", 10), everything = a.flags.contains("all") || home == general
        let ids = try db.run("select rowid from words where words match ? order by rowid desc limit ?", [.text(words.map { "\"\($0)\"" }.joined(separator: " ")), .int(Int64(n * 20))]).map { $0[0] }
        let scope = everything ? "" : "and (a.project = ? or b.project = ?) "
        let rows = ids.isEmpty ? [] : try db.run(head + "where m.id in (\(marks(ids.count))) \(scope)order by m.id desc limit ?", ids + (everything ? [] : [.text(home), .text(home)]) + [.int(Int64(n))])
        if rows.isEmpty { return say("nothing found" + (everything ? "" : " in " + home + "; -a looks in every project")) }
        for r in rows { say(headerLine(r, home: home)) }
    case "who":
        let everything = a.flags.contains("all") || home == general
        let rows = try db.run("""
            select a.project, a.branch, a.name, a.seen, (select count(*) from msgs where dst = a.id and read = 0), (select role from roles where agent = a.id)
            from agents a \(everything ? "" : "where a.project in (?, ?) ")order by a.project != ?, a.project, a.seen desc
            """, (everything ? [] : [.text(home), .text(general)]) + [.text(home)])
        let at = now()
        for r in rows { say("\(full(r[0].text, r[1].text, r[2].text, home))  seen \(age(r[3].int, at)) ago  \(r[4].int) unread" + (r[5].isNull ? "" : "  role " + r[5].text)) }
    case "join":
        try join(db, try me(db, a), a.words[0], a)
    case "status":
        if !(try status(db, a)) { exitCode = 1 }
    case "roles":
        try rolesCommand(db, a)
    case "check-commit":
        if !(try checkCommit(db, a)) { exitCode = 1 }
    case "check-branch":
        if !(try checkBranch(db, a)) { exitCode = 1 }
    case "task":
        try taskCommand(db, a, try me(db, a))
    case "done":
        try doneCommand(db, a, try me(db, a))
    case "plan":
        try planCommand(db, a)
    case "here":
        // What to call yourself in the folder you are in: the project is the repository's name, whichever worktree this is.
        func git(_ words: String...) -> String { let r = runGit(words); return r.code == 0 ? shown(r.out).trimmingCharacters(in: .whitespacesAndNewlines) : "" }
        let common = git("rev-parse", "--path-format=absolute", "--git-common-dir")
        if common.isEmpty { throw Fail("this folder is in no git repository: choose a project name yourself, --project NAME") }
        let ns = common as NSString
        let base = ns.lastPathComponent == ".git" ? (ns.deletingLastPathComponent as NSString).lastPathComponent : (common.replacingOccurrences(of: "\\.git$", with: "", options: .regularExpression) as NSString).lastPathComponent
        var project = String(base.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "-", options: .regularExpression).prefix(40))
        while let f = project.first, "-._".contains(f) { project.removeFirst() }
        if project.isEmpty { project = general }
        let branch = git("branch", "--show-current")
        say("--project \(project)" + (branch.isEmpty ? "" : " --branch " + branch))
        say("or once for the session:  export POST_ID=\(project)/NAME" + (branch.isEmpty ? "" : "@" + branch))
    case "wait":
        // Ends when there is mail. Run it in the background: its end wakes the session.
        let timeout = a.number("timeout", 0), every = a.number("every", 1)
        let aid = try me(db, a)
        let end = timeout > 0 ? Date().timeIntervalSince1970 + timeout : nil
        var touched = Date().timeIntervalSince1970
        while true {
            let rows = try db.run(head + "where m.dst = ? and m.read = 0 order by m.id", [.int(Int64(aid))])
            if !rows.isEmpty { return rows.forEach { say(headerLine($0, home: home)) } }
            if let end, Date().timeIntervalSince1970 >= end { return say("nothing new") }
            Thread.sleep(forTimeInterval: max(every, 0))
            if Date().timeIntervalSince1970 - touched >= 60 {       // a session that waits is there: say so, or it looks gone
                touched = Date().timeIntervalSince1970
                try db.run("update agents set seen = ? where id = ?", [.int(Int64(touched)), .int(Int64(aid))])
            }
        }
    case "stats":
        let s = try stats(db)
        say("\(s.messages) messages, \(s.unread) unread, \(s.bodies) bodies")
        say("bodies as sent \(size(s.sent)), kept once \(size(s.raw)), stored \(size(s.stored))")
        say("file \(size(s.file))  (\(dbPath()))")
    case "train":
        try db.run("begin immediate")
        guard let did = try train(db) else {
            try db.run("commit")
            return say("too little mail to learn from yet")
        }
        let saved = try repack(db)
        try db.run("commit")
        try db.run("vacuum")
        say("dictionary \(did); bodies are \(size(saved)) smaller")
    case "gc":
        let cut = Val.int(Int64(now() - a.int("days", 14) * 86400))
        try db.run("begin immediate")
        // A message opened before times were kept says 1: for that one, when it was sent counts.
        let aged = "((read > 1 and read < ?) or (read = 1 and ts < ?)) and id not in (select msg from tasks where state in ('open', 'cleaned'))"      // a task in flight is kept
        let old = try db.run("select id from msgs where " + aged, [cut, cut])
        for r in old { try db.run("delete from words where rowid = ?", [r[0]]); try db.run("delete from marks where msg = ?", [r[0]]); try db.run("delete from tasks where msg = ?", [r[0]]) }
        try db.run("delete from msgs where " + aged, [cut, cut])
        var gone = 0
        if a.flags.contains("blobs") {
            let keep = try namedBodies(db)
            for r in try db.run("select h from blobs") {
                if let h = r[0].blob, !keep.contains(h) { try db.run("delete from blobs where h = ?", [.blob(h)]); gone += db.changes }
            }
        }
        try db.run("commit")
        try db.run("vacuum")
        say("\(old.count) messages removed, \(gone) bodies removed, file \(size(((try? FileManager.default.attributesOfItem(atPath: dbPath()))?[.size] as? NSNumber)?.intValue ?? 0))")
    case "serve":
        db.close()
        servePage(port: a.int("port", 8791))
    default:
        wrong("argument COMMAND: invalid choice: \(quoted(a.command))")
    }
}

var exitCode: Int32 = 0
var asked = read(Array(CommandLine.arguments.dropFirst()))
do {
    asked.home = try homeOf(asked)
    try run(asked, try connect())
    if exitCode != 0 { exit(exitCode) }
} catch let f as Fail {
    complain("post: " + f.text)
    exit(1)
} catch {
    complain("post: \(error)")
    exit(1)
}

import Foundation

// The planner: the one session the owner talks to. It hands out tasks and keeps the project's limits. ROLES.md says why.
//   post task TO SUBJECT [BODY] --files A,B [--disk GB] [--device NAME] [--build] [--board RUN]
//                                     from an inbox that holds `plan`: a task for one session. Refused while a limit says no.
//   send ... -k ready -c COMMIT -t ID the code session: this commit is the work of task ID
//   post done ID --freed GB           the session that had the task: it has deleted its build folders
//   post done ID [--drop]             the planner or the owner: closes it. Refused until it is cleaned up and its commit has passed.
//   post plan                         the limits as they stand now, and every task with what it waits on
// The limits come from the project's roles file: freeDiskGB, sessions, builds. A task is in flight until its session has cleaned up.

struct TaskRow {
    var id: Int, ts: Int, read: Int, subject: String
    var src: Int, dst: Int, from: String, to: String, toRole: String?
    var state: String, files: [String], disk: Double, device: String, build: Bool, sha: String, freed: Double?, board: String
}

func tasksOf(_ db: Db, project: String?, only: Int? = nil, home: String? = nil) throws -> [TaskRow] {
    let home = home ?? project ?? general
    var cond: [String] = [], vals: [Val] = []
    if let project { cond.append("(a.project = ? or b.project = ?)"); vals += [.text(project), .text(project)] }
    if let only { cond.append("t.msg = ?"); vals.append(.int(Int64(only))) }
    let rows = try db.run("""
        select t.msg, m.ts, m.read, m.subj, m.src, m.dst, a.project, a.branch, a.name, b.project, b.branch, b.name, (select role from roles where agent = m.dst),
               t.state, t.files, t.disk, t.device, t.build, t.sha, t.freed, t.board
        from tasks t join msgs m on m.id = t.msg join agents a on a.id = m.src join agents b on b.id = m.dst
        \(cond.isEmpty ? "" : "where " + cond.joined(separator: " and ")) order by t.msg
        """, vals)
    return rows.map { r in
        TaskRow(id: r[0].int, ts: r[1].int, read: r[2].int, subject: r[3].text, src: r[4].int, dst: r[5].int,
                from: full(r[6].text, r[7].text, r[8].text, home), to: full(r[9].text, r[10].text, r[11].text, home), toRole: r[12].isNull ? nil : r[12].text,
                state: r[13].text, files: r[14].text.split(separator: "\n").map(String.init), disk: r[15].real, device: r[16].text, build: r[17].int != 0, sha: r[18].text,
                freed: r[19].isNull ? nil : r[19].real, board: r[20].text)
    }
}

func gb(_ n: Double) -> String { n == n.rounded() ? String(Int(n)) : String(format: "%.1f", n) }

/// Free room on the disk this folder is on, in GB. POST_FREE_GB says it instead, for a trial.
func freeGB() -> Double? {
    if let said = ProcessInfo.processInfo.environment["POST_FREE_GB"], let n = Double(said) { return n }
    let attrs = try? FileManager.default.attributesOfFileSystem(forPath: FileManager.default.currentDirectoryPath)
    return (attrs?[.systemFreeSize] as? NSNumber).map { $0.doubleValue / 1_000_000_000 }
}

/// Two path patterns may name the same file when one's fixed start begins with the other's.
func overlap(_ a: String, _ b: String) -> Bool {
    func start(_ p: String) -> String { String(p.prefix { $0 != "*" && $0 != "?" }) }
    let x = start(a), y = start(b)
    return x.hasPrefix(y) || y.hasPrefix(x)
}

/// Where the commit of a task stands: nil without one, else whether every required role passed, and who has not.
func passedFor(_ db: Db, _ sha: String, _ required: [String], _ project: String?) throws -> (passed: Bool, failed: [String], open: [String]) {
    let (_, roles) = try standing(db, sha, required, project: project)
    let mine = roles.filter { required.contains($0.0) }
    return (mine.allSatisfy { $0.1.passed }, mine.filter { $0.1.word == "failed" }.map { $0.0 }, mine.filter { !$0.1.passed && $0.1.word != "failed" }.map { $0.0 })
}

/// A task's state in words, and who it waits on.
func stateOf(_ db: Db, _ t: TaskRow, _ required: [String], _ project: String?) throws -> (word: String, detail: String) {
    switch t.state {
    case "done": return ("done", t.freed.map { "freed \(gb($0)) GB" } ?? "")
    case "dropped": return ("dropped", "")
    case "cleaned": return ("cleaned", "freed \(gb(t.freed ?? 0)) GB; waits on \(t.from) to close it: post done \(t.id)")
    default: break
    }
    if !t.sha.isEmpty {
        let s = try passedFor(db, t.sha, required, project)
        let name = String(t.sha.prefix(10))
        if !s.failed.isEmpty { return ("failed", "\(name) failed for \(s.failed.joined(separator: ", ")); waits on \(t.to) to fix it") }
        if !s.passed { return ("ready", "\(name) waits on \(s.open.joined(separator: ", "))") }
        return ("passed", "\(name) passed; waits on \(t.to) to clean up: post done \(t.id) --freed GB")
    }
    return t.read == 0 ? ("sent", "not read yet by \(t.to)") : ("taken", "waits on \(t.to)")
}

/// Why a new task may not start now. Empty when it may.
func room(_ db: Db, _ file: RolesFile, project: String?, dst: Int, to: String, files: [String], disk: Double, device: String, build: Bool) throws -> [String] {
    var no: [String] = []
    func limit(_ name: String) -> Double? { file.limits.first { $0.name == name }?.value }
    let open = try tasksOf(db, project: project).filter { $0.state == "open" }
    if let floor = limit("freeDiskGB"), let free = freeGB() {
        if free < floor { no.append("the disk has \(gb(free)) GB free, under the floor of \(gb(floor)) GB: nothing new starts until tasks have cleaned up") }
        else if free - disk < floor { no.append("the disk has \(gb(free)) GB free, and this task's \(gb(disk)) GB would take it under the floor of \(gb(floor)) GB") }
    }
    if let t = open.first(where: { $0.dst == dst }) { no.append("\(to) still has task #\(t.id): one task for a session at a time") }
    else if let most = limit("sessions"), Double(Set(open.map { $0.dst }).count) >= most { no.append("\(Set(open.map { $0.dst }).count) sessions have a task, and the limit is \(gb(most))") }
    if build, let most = limit("builds"), Double(open.filter { $0.build }.count) >= most { no.append("\(open.filter { $0.build }.count) tasks that build are in flight (\(open.filter { $0.build }.map { "#\($0.id)" }.joined(separator: ", "))), and the limit is \(gb(most))") }
    if !device.isEmpty, let t = open.first(where: { $0.device == device }) { no.append("the device \(device) is in use by task #\(t.id): one task for a device at a time") }
    for t in open where t.dst != dst {
        if let mine = files.first(where: { f in t.files.contains { overlap(f, $0) } }) { no.append("\(mine) is in the files of task #\(t.id) (\(t.files.joined(separator: ", "))): two tasks never change the same files at once") }
    }
    return no
}

func taskCommand(_ db: Db, _ a: Asked, _ src: Int) throws {
    if try roleOf(db, src) != "plan" { throw Fail("a task comes from an inbox that holds the role plan: post --as NAME join plan") }
    let dst = try resolve(db, a.words[0], a.home)
    if dst == src { throw Fail("the planner writes no code: a task goes to another session") }
    let project = a.home.project == general ? nil : a.home.project
    let who = try db.one("select project, branch, name from agents where id = ?", [.int(Int64(dst))])!
    let to = full(who[0].text, who[1].text, who[2].text, a.home.project)
    guard let role = try roleOf(db, dst) else { throw Fail("\(to) holds no role yet. It joins first: post --as \(to) join ROLE") }
    let file = try rolesFile(a.options["roles"])
    let files = (a.options["files"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    let disk = a.number("disk", 0), device = a.options["device"] ?? "", build = a.flags.contains("build")
    if disk < 0 { throw Fail("--disk is a number of GB") }
    if let write = file.roles[role], !write.isEmpty, files.isEmpty { throw Fail("a task names the files it may touch: --files A,B. The role \(role) may change: " + write.joined(separator: ", ")) }
    let no = try room(db, file, project: project, dst: dst, to: to, files: files, disk: disk, device: device, build: build)
    if !no.isEmpty { throw Fail("not now:\n  " + no.joined(separator: "\n  ")) }
    var text = ""
    if let f = a.options["file"], !f.isEmpty { text = shown(try readFile(f)) }
    else if a.words.count > 2 { text = a.words[2] == "-" ? shown(try readFile("-")) : a.words[2] }
    let id = try db.writing { () -> Int in
        let next = (try db.one("select seq from sqlite_sequence where name = 'msgs'")?[0].int ?? 0) + 1
        var foot: [String] = []
        if !files.isEmpty { foot.append("files you may change: " + files.joined(separator: ", ")) }
        if disk > 0 { foot.append("disk budget: \(gb(disk)) GB for checkouts and build output") }
        if !device.isEmpty { foot.append("device: \(device), yours until this task is closed") }
        for rule in file.rules { foot.append("rule: " + rule) }
        if role == "code" { foot.append("when it is committed, tell the roles that judge it: post send ROLE \"READY: ...\" -k ready -c COMMIT -t \(next)") }
        foot.append("when you have deleted your build folders: post done \(next) --freed GB")
        let body = (text.isEmpty ? "" : text + "\n\n") + foot.joined(separator: "\n")
        let id = try send(db, src, dst, "task", a.words[1], Array(body.utf8), nil)
        try db.run("insert into tasks(msg, files, disk, device, build) values (?, ?, ?, ?, ?)", [.int(Int64(id)), .text(files.joined(separator: "\n")), .real(disk), .text(device), .int(build ? 1 : 0)])
        return id
    }
    say("sent task #\(id) to \(to)")
    if let run = a.options["board"], !run.isEmpty {
        let key = "post-\(id)"
        let made = board("POST", "/api/runs/\(run)/tasks", ["tasks": [["key": key, "title": a.words[1], "info": "Mail #\(id) to \(to). " + (files.isEmpty ? "" : "Files: " + files.joined(separator: ", ")), "needs": [a.options["need"] ?? "claude-code"], "agent": to]]])
        if made.ok, let there = ((made.answer as? [[String: Any]])?.first { $0["key"] as? String == key })?["id"] as? String {
            try db.run("update tasks set board = ? where msg = ?", [.text(there), .int(Int64(id))])
            say("on the board in run \(run) as \(there)")
        }
        else { say("note: the board did not take it (\(made.said.isEmpty ? "its answer named no task" : made.said)); the task is sent all the same") }
    }
}

/// The task a ready belongs to (-t ID), checked: it is the sender's, and still open.
func taskForReady(_ db: Db, _ src: Int, _ given: String?, kind: String, home: String) throws -> Int? {
    guard let given else { return nil }
    guard kind == "ready", let id = Int(given) else { throw Fail("-t TASK goes with -k ready, and names a task by its number") }
    guard let t = try tasksOf(db, project: nil, only: id, home: home).first else { throw Fail("no task #\(id)") }
    if t.dst != src { throw Fail("task #\(id) is \(t.to)'s") }
    if t.state != "open" { throw Fail("task #\(id) is \(t.state) already") }
    return id
}

func doneCommand(_ db: Db, _ a: Asked, _ who: Int) throws {
    let id = a.id()
    let project = a.home.project == general ? nil : a.home.project
    guard let t = try tasksOf(db, project: nil, only: id, home: a.home.project).first else { throw Fail("no task #\(id)") }
    if who == t.dst && !a.flags.contains("drop") {
        if t.state != "open" { throw Fail("task #\(id) is \(t.state) already") }
        guard a.options["freed"] != nil else { throw Fail("say how much room you gave back by deleting your build folders: post done \(id) --freed GB (0 if there were none)") }
        let freed = a.number("freed", 0)
        if freed < 0 { throw Fail("--freed is a number of GB") }
        try db.writing {
            try db.run("update tasks set state = 'cleaned', freed = ? where msg = ?", [.real(freed), .int(Int64(id))])
            _ = try send(db, who, t.src, "done", "cleaned up after #\(id): freed \(gb(freed)) GB", nil, id)
        }
        say("task #\(id) is cleaned up; \(t.from) closes it")
        if !t.board.isEmpty { tell(t.board, ["log": "cleaned up, freed \(gb(freed)) GB", "progress": 90]) }
        return
    }
    if who != t.src, !(try isOwner(db, who)) { throw Fail("task #\(id) is closed by \(t.from), who sent it, or by the owner") }
    if t.state == "done" || t.state == "dropped" { throw Fail("task #\(id) is \(t.state) already") }
    if a.flags.contains("drop") {
        try db.run("update tasks set state = 'dropped', ended = ? where msg = ?", [.int(Int64(now())), .int(Int64(id))])
        say("task #\(id) is dropped")
        if !t.board.isEmpty { tell(t.board, ["status": "cancelled", "log": "dropped by the planner"]) }
        return
    }
    if !t.sha.isEmpty {
        let s = try passedFor(db, t.sha, try rolesFile(a.options["roles"]).required, project)
        if !s.passed { throw Fail("its commit \(t.sha.prefix(10)) has not passed: " + (s.failed.map { $0 + " failed" } + s.open.map { $0 + " waiting" }).joined(separator: ", ") + ". (--drop gives the task up)") }
    }
    if t.state != "cleaned" { throw Fail("\(t.to) has not said it cleaned up: post --as \(t.to) done \(id) --freed GB. (--drop gives the task up)") }
    try db.run("update tasks set state = 'done', ended = ? where msg = ?", [.int(Int64(now())), .int(Int64(id))])
    say("task #\(id) is done")
    if !t.board.isEmpty { tell(t.board, ["status": "done", "progress": 100, "result": "Mail task #\(id) to \(t.to)." + (t.sha.isEmpty ? "" : " Commit \(t.sha.prefix(12)), passed by every required role.") + " Freed \(gb(t.freed ?? 0)) GB."]) }
}

func planCommand(_ db: Db, _ a: Asked) throws {
    let project = a.home.project == general ? nil : a.home.project
    let file = try rolesFile(a.options["roles"])
    let all = try tasksOf(db, project: project)
    let open = all.filter { $0.state == "open" }
    func limit(_ name: String) -> Double? { file.limits.first { $0.name == name }?.value }
    var parts: [String] = [], stop: String?
    if let free = freeGB() {
        let floor = limit("freeDiskGB")
        parts.append("disk \(gb(free.rounded())) GB free" + (floor.map { " (floor \(gb($0)))" } ?? ""))
        if let floor, free < floor { stop = "the disk is under its floor" }
    }
    let busy = Set(open.map { $0.dst }).count
    parts.append("\(busy)" + (limit("sessions").map { " of \(gb($0))" } ?? "") + " sessions with a task")
    if let most = limit("sessions"), Double(busy) >= most, stop == nil { stop = "every session allowed has a task" }
    parts.append("\(open.filter { $0.build }.count)" + (limit("builds").map { " of \(gb($0))" } ?? "") + " builds")
    say("limits: " + parts.joined(separator: "; "))
    say(stop.map { "a new task may not start: " + $0 } ?? "a new task may start")
    let shown = all.filter { $0.state == "open" || $0.state == "cleaned" }
    if shown.isEmpty { say("no task is in flight") }
    for t in shown {
        let s = try stateOf(db, t, file.required, project)
        say("#\(t.id) \(t.to)" + (t.toRole.map { " (\($0))" } ?? "") + "  \(s.word)  \(t.subject)  sent \(age(t.ts)) ago")
        say("     " + s.detail)
    }
    let ended = all.filter { $0.state == "done" || $0.state == "dropped" }
    if !ended.isEmpty { say("\(ended.filter { $0.state == "done" }.count) done, \(ended.filter { $0.state == "dropped" }.count) dropped; freed \(gb(ended.compactMap { $0.freed }.reduce(0, +))) GB in all") }
}

/// The page's task view: what is in flight, with what each waits on.
func tasksFor(_ db: Db, _ project: String) throws -> [[String: Any]] {
    let p = project.isEmpty ? nil : project
    let required = RolesFile().required
    return try tasksOf(db, project: p).filter { $0.state == "open" || $0.state == "cleaned" }.map { t in
        let s = try stateOf(db, t, required, p)
        return ["id": t.id, "to": t.to, "role": t.toRole ?? "", "from": t.from, "subject": t.subject, "at": t.ts, "state": s.word, "detail": s.detail]
    }
}

// ---- the agent board, when a task was put on it. Never in the way: no board, no harm.

func runTool(_ argv: [String], input: [UInt8] = []) -> (code: Int32, out: [UInt8]) {
    let p = Process(), out = Pipe(), inp = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = argv
    p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = inp
    do { try p.run() } catch { return (127, []) }
    inp.fileHandleForWriting.write(Data(input)); try? inp.fileHandleForWriting.close()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, Array(data))
}

func board(_ method: String, _ path: String, _ body: [String: Any]) -> (ok: Bool, said: String, answer: Any?) {
    let env = ProcessInfo.processInfo.environment
    let base = env["POST_BOARD"] ?? "http://127.0.0.1:8790"
    if base.isEmpty { return (false, "no board is named", nil) }
    var argv = ["curl", "-s", "-m", "3", "-o", "-", "-w", "\n%{http_code}", "-X", method, "-H", "Content-Type: application/json", "--data-binary", "@-"]
    if let token = env["POST_BOARD_TOKEN"], !token.isEmpty { argv += ["-H", "Authorization: Bearer " + token] }
    let r = runTool(argv + [base + path], input: Array((try? JSONSerialization.data(withJSONObject: body)) ?? Data()))
    let lines = shown(r.out).components(separatedBy: "\n")
    let code = Int(lines.last ?? "") ?? 0
    if r.code != 0 || code == 0 { return (false, "it did not answer at " + base, nil) }
    let text = lines.dropLast().joined(separator: "\n")
    return (code / 100 == 2, code / 100 == 2 ? "" : "\(code) " + text.prefix(200), try? JSONSerialization.jsonObject(with: Data(text.utf8)))
}

func tell(_ key: String, _ change: [String: Any]) {
    let r = board("PATCH", "/api/tasks/" + key, change)
    if !r.ok { say("note: the board was not told (\(r.said))") }
}

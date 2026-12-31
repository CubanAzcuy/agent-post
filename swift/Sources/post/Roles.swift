import Foundation

// Roles: each session does one kind of work, and a change is finished when the other roles have reported on that exact commit.
// ROLES.md says why. What is here:
//   post --as NAME join ROLE          the inbox holds that role from now on
//   send ... -k ready -c COMMIT       from an inbox that holds `code`: this commit is ready to be judged
//   send ... -k result -c COMMIT -o pass|fail|info
//                                     from an inbox that holds another role: what that role found on that commit
//   post status [COMMIT]              one line for each required role: waiting, passed, failed, stale
//   post roles [--init] [--hook]      the project's roles file; --init writes one, --hook makes git ask before each commit
//   post check-commit                 what the hook runs: refuses a commit with files outside the committing session's role
// The mailbox passes messages and keeps count. It stops no session from editing a file: that is the hook's part.

let ownerName = "robert"
let rolesFileName = "post-roles.json"
let outcomes = ["pass", "fail", "info", "waive"]
/// Roles that hand work out or hand it in. They never report a result on a commit.
let unreporting = ["code", "plan"]

struct RolesFile {
    var path: String?
    var required = ["test", "review"]
    var limits: [(name: String, value: Double)] = []
    var protected: [String] = []                // branches a session may move only to a commit every required role has passed
    var rules: [String] = []                    // the owner's standing rules, carried into every task
    var roles: [String: [String]] = [:]         // the paths a role may change; no entry at all: the file does not know the role
}

func gitWord(_ words: String...) -> String {
    let r = runGit(words)
    return r.code == 0 ? shown(r.out).trimmingCharacters(in: .whitespacesAndNewlines) : ""
}

/// The project's roles file: the one named, or post-roles.json at the top of the repository this call is made in.
func rolesFile(_ named: String?) throws -> RolesFile {
    var path = named ?? ProcessInfo.processInfo.environment["POST_ROLES"]
    if path == nil || path!.isEmpty {
        let top = gitWord("rev-parse", "--show-toplevel")
        path = top.isEmpty ? nil : top + "/" + rolesFileName
    }
    guard let path, FileManager.default.fileExists(atPath: path) else {
        if let named { throw Fail("no such roles file: " + named) }
        return RolesFile()
    }
    guard let data = FileManager.default.contents(atPath: path), let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw Fail("the roles file is not a JSON object: " + path) }
    var f = RolesFile(path: path)
    if let r = j["required"] { guard let list = r as? [String] else { throw Fail("\"required\" is a list of role names: " + path) }; f.required = list }
    for key in ["protected", "rules"] where j[key] != nil {
        guard let list = j[key] as? [String] else { throw Fail("\"\(key)\" is a list of texts: " + path) }
        if key == "protected" { f.protected = list } else { f.rules = list }
    }
    for (k, v) in (j["limits"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) { if let n = v as? NSNumber { f.limits.append((k, n.doubleValue)) } }
    for (name, v) in j["roles"] as? [String: Any] ?? [:] {
        guard whole(namePattern, name) != nil, let write = (v as? [String: Any])?["write"] as? [String] else { throw Fail("each role is NAME: {\"write\": [PATHS]}: \(quoted(name)) in " + path) }
        f.roles[name] = write
    }
    for r in f.required where !f.roles.isEmpty && f.roles[r] == nil { throw Fail("\"required\" names \(r), which is not under \"roles\": " + path) }
    return f
}

/// A path pattern as the roles file writes it: ** is any folders, * anything inside one folder, ? one character.
func fits(_ path: String, _ pattern: String) -> Bool {
    var re = ""
    var i = pattern.startIndex
    while i < pattern.endIndex {
        let c = pattern[i]
        if c == "*" {
            let next = pattern.index(after: i)
            if next < pattern.endIndex, pattern[next] == "*" {
                i = next
                let after = pattern.index(after: i)
                if after < pattern.endIndex, pattern[after] == "/" { i = after; re += "(?:.*/)?" } else { re += ".*" }
            } else { re += "[^/]*" }
        } else if c == "?" { re += "[^/]" } else { re += NSRegularExpression.escapedPattern(for: String(c)) }
        i = pattern.index(after: i)
    }
    return whole(re, path) != nil
}

/// A commit's name as it is kept: the full hash when this folder's repository knows it, else the 7 to 40 hex digits given.
func commitName(_ given: String) throws -> String {
    let text = given.trimmingCharacters(in: .whitespaces).lowercased()
    let known = gitWord("rev-parse", "--verify", "--quiet", given + "^{commit}")
    if whole("[0-9a-f]{40}", known) != nil { return known }
    if whole("[0-9a-f]{7,40}", text) == nil { throw Fail("a commit is 7 to 40 hex digits, or a name this folder's repository knows: " + quoted(given)) }
    return text
}

func roleOf(_ db: Db, _ agent: Int) throws -> String? { try db.one("select role from roles where agent = ?", [.int(Int64(agent))])?[0].text }

func isOwner(_ db: Db, _ agent: Int) throws -> Bool {
    try db.one("select 1 from agents where id = ? and project = ? and branch = '' and name = ?", [.int(Int64(agent)), .text(general), .text(ownerName)]) != nil
}

/// What a ready or a result says about a commit, checked against who sends it. nil for every other kind.
func markFor(_ db: Db, _ src: Int, _ kind: String, commit: String?, outcome: String?, forRole: String?) throws -> (sha: String, role: String, outcome: String)? {
    if kind != "ready" && kind != "result" {
        if commit != nil || outcome != nil || forRole != nil { throw Fail("--commit, --outcome and --role go with -k ready or -k result") }
        return nil
    }
    guard let commit else { throw Fail("a \(kind) names its commit: -c COMMIT. A result belongs to one commit, never to a branch") }
    let sha = try commitName(commit)
    let mine = try roleOf(db, src)
    if kind == "ready" {
        if outcome != nil || forRole != nil { throw Fail("a ready has no outcome: the other roles send those, with -k result") }
        if mine != "code" { throw Fail("a ready comes from an inbox that holds the role code" + (mine.map { ", and this one holds \($0)" } ?? ": post --as NAME join code")) }
        return (sha, "code", "ready")
    }
    guard let outcome, outcomes.contains(outcome) else { throw Fail("a result says how it went: -o pass, -o fail or -o info (numbers and notes that decide nothing)") }
    if try isOwner(db, src) {
        guard let forRole, whole(namePattern, forRole) != nil else { throw Fail("the owner's result says which role it stands for: --role ROLE") }
        return (sha, forRole, outcome)
    }
    if forRole != nil { throw Fail("only the owner's inbox (\(ownerName)) speaks for another role") }
    if outcome == "waive" { throw Fail("only the owner's inbox (\(ownerName)) waives a role for a commit") }
    guard let mine else { throw Fail("a result comes from an inbox that holds a role: post --as NAME join ROLE") }
    if unreporting.contains(mine) { throw Fail("an inbox that holds \(mine) does not report results: it would be marking its own work") }
    return (sha, mine, outcome)
}

func join(_ db: Db, _ agent: Int, _ role: String, _ a: Asked) throws {
    if whole(namePattern, role) == nil { throw Fail("not a role: \(quoted(role))") }
    try db.run("insert into roles(agent, role) values (?, ?) on conflict(agent) do update set role = excluded.role", [.int(Int64(agent)), .text(role)])
    let who = try db.one("select project, branch, name from agents where id = ?", [.int(Int64(agent))])!
    say("\(full(who[0].text, who[1].text, who[2].text, nil)) holds the role \(role)")
    if let file = try? rolesFile(a.options["roles"]), file.path != nil {
        if let write = file.roles[role] { say(write.isEmpty ? "it changes no files: it reads and reports" : "it may change: " + write.joined(separator: ", ")) }
        else { say("note: \(rolesFileName) has no role called \(role)") }
    }
    if let brief = briefFile(role) { say("its instructions: " + brief) }
}

/// roles/ROLE.md beside the program or above it: what a session in that role is told.
func briefFile(_ role: String) -> String? {
    var places = [ProcessInfo.processInfo.environment["POST_HOME"] ?? ""].filter { !$0.isEmpty }
    var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
    for _ in 0..<5 { places.append(dir.path); dir = dir.deletingLastPathComponent() }
    return places.map { $0 + "/roles/" + role + ".md" }.first { FileManager.default.fileExists(atPath: $0) }
}

struct RoleState { var word: String; var passed: Bool; var detail: String }

/// Where each role stands on one commit. Two hashes name the same commit when one begins with the other.
func standing(_ db: Db, _ sha: String, _ required: [String], project: String?) throws -> (ready: [Val]?, roles: [(String, RoleState)]) {
    let same = "(k.sha like ? || '%' or ? like k.sha || '%')"
    let scope = project == nil ? "" : " and (a.project = ? or b.project = ?)"
    let place: [Val] = project.map { [.text($0), .text($0)] } ?? []
    let pick = "select k.msg, k.sha, k.role, k.outcome, m.ts, a.project, a.branch, a.name from marks k join msgs m on m.id = k.msg join agents a on a.id = m.src join agents b on b.id = m.dst "
    let here = try db.run(pick + "where \(same)\(scope) order by k.msg", [.text(sha), .text(sha)] + place)
    let ready = here.last { $0[3].text == "ready" }
    var names = required
    for r in here where r[3].text != "ready" && !names.contains(r[2].text) { names.append(r[2].text) }
    var out: [(String, RoleState)] = []
    for role in names {
        let extra = required.contains(role) ? "" : " (not required)"
        func by(_ r: [Val]) -> String { "#\(r[0].int) by \(full(r[5].text, r[6].text, r[7].text, project ?? general)) \(age(r[4].int)) ago" }
        if let r = here.last(where: { $0[2].text == role && $0[3].text != "ready" }) {
            let word = ["pass": "passed", "fail": "failed", "info": "reported", "waive": "waived"][r[3].text] ?? r[3].text
            out.append((role, RoleState(word: word, passed: r[3].text != "fail", detail: by(r) + extra)))
        } else if let r = try db.run(pick + "where k.role = ? and k.outcome != 'ready' and not \(same)\(scope) order by k.msg desc limit 1", [.text(role), .text(sha), .text(sha)] + place).first {
            out.append((role, RoleState(word: "stale", passed: false, detail: "its last result is for \(r[1].text.prefix(10)), another commit: " + by(r))))
        } else {
            let holders = try db.run("select a.project, a.branch, a.name from roles r join agents a on a.id = r.agent where r.role = ?" + (project == nil ? "" : " and a.project = ?") + " order by a.seen desc",
                                     [.text(role)] + (project.map { [.text($0)] } ?? [])).map { full($0[0].text, $0[1].text, $0[2].text, project ?? general) }
            out.append((role, RoleState(word: "waiting", passed: false, detail: holders.isEmpty ? "nobody has joined as \(role)" : "on " + holders.joined(separator: ", "))))
        }
    }
    return (ready, out)
}

/// Prints where a commit stands. True when every required role has passed it.
func status(_ db: Db, _ a: Asked) throws -> Bool {
    let project = a.home.project == general ? nil : a.home.project
    let file = try rolesFile(a.options["roles"])
    var sha: String
    if let given = a.words.first { sha = try commitName(given) } else {
        let scope = project == nil ? "" : "join msgs m on m.id = k.msg join agents s on s.id = m.src join agents d on d.id = m.dst where (s.project = ? or d.project = ?) and "
        let last = try db.one("select k.sha from marks k " + (scope.isEmpty ? "where " : scope) + "k.outcome = 'ready' order by k.msg desc limit 1", project.map { [.text($0), .text($0)] } ?? [])
        guard let last else { throw Fail("no commit has been sent as ready yet: name one, post status COMMIT") }
        sha = last[0].text
    }
    let (ready, roles) = try standing(db, sha, file.required, project: project)
    if let ready, ready[1].text.count > sha.count { sha = ready[1].text }
    say("commit \(sha.prefix(12))  " + (ready.map { "ready #\($0[0].int) by \(full($0[5].text, $0[6].text, $0[7].text, project ?? general)) \(age($0[4].int)) ago" } ?? "never sent as ready"))
    let width = roles.map { $0.0.count }.max() ?? 0
    for (role, s) in roles { say("  " + role.padding(toLength: width, withPad: " ", startingAt: 0) + "  " + s.word.padding(toLength: 8, withPad: " ", startingAt: 0) + " " + s.detail) }
    let open = roles.filter { file.required.contains($0.0) && !$0.1.passed }.map { $0.0 }
    if file.required.isEmpty { say("no role is required") }
    else if open.isEmpty { say("every required role has passed this commit") }
    else { say("not yet: " + open.joined(separator: ", ")) }
    return open.isEmpty
}

let starter = """
{
  "required": ["test", "review"],
  "limits": { "freeDiskGB": 60, "sessions": 4, "builds": 1 },
  "protected": [],
  "rules": [],
  "roles": {
    "plan":        { "write": [] },
    "code":        { "write": ["Sources/**"] },
    "test":        { "write": ["Tests/**", "Fixtures/**"] },
    "review":      { "write": [] },
    "challenge":   { "write": [] },
    "performance": { "write": ["Benchmarks/**", "baselines/**"] }
  }
}

"""

func rolesCommand(_ db: Db, _ a: Asked) throws {
    let top = gitWord("rev-parse", "--show-toplevel")
    if a.flags.contains("init") {
        if top.isEmpty { throw Fail("this folder is in no git repository") }
        let path = top + "/" + rolesFileName
        if FileManager.default.fileExists(atPath: path) { throw Fail("there is one already: " + path) }
        try Data(starter.utf8).write(to: URL(fileURLWithPath: path))
        return say("wrote \(path): change the paths to this project's, then `post roles --hook`")
    }
    if a.flags.contains("hook") {
        if top.isEmpty { throw Fail("this folder is in no git repository") }
        // The repository's own hooks folder, also when git is told to take its hooks from another one (core.hooksPath).
        let hooks = gitWord("rev-parse", "--path-format=absolute", "--git-common-dir") + "/hooks"
        try? FileManager.default.createDirectory(atPath: hooks, withIntermediateDirectories: true)
        // The branch hooks first, when the roles file protects a branch; pre-commit last, since an older one there ends the command.
        var wanted: [(name: String, line: String, why: String)] = []
        if !(try rolesFile(a.options["roles"])).protected.isEmpty {
            for name in ["pre-merge-commit", "pre-push", "reference-transaction"] { wanted.append((name, "check-branch \(name) \"$@\"", "Refuses a session that moves a protected branch to a commit the required roles have not passed")) }
        }
        wanted.append(("pre-commit", "check-commit", "Refuses a commit with files outside the committing session's role"))
        for w in wanted {
            let path = hooks + "/" + w.name
            if let there = FileManager.default.contents(atPath: path) {
                if String(decoding: there, as: UTF8.self).contains(" " + w.line.split(separator: " ")[0]) && w.name != "pre-commit" { say("\(path) is there already"); continue }
                let text = "there is a \(w.name) hook already; add this line to it yourself: \(launcher()) \(w.line) || exit 1    (\(path))"
                if w.name == "pre-commit" { throw Fail(text) }
                say("note: " + text)
                continue
            }
            try Data("#!/bin/sh\n# \(w.why) (\(rolesFileName)). Put there by `post roles --hook`.\nexec \"\(launcher())\" \(w.line)\n".utf8).write(to: URL(fileURLWithPath: path))
            chmod(path, 0o755)
            say("wrote \(path)")
        }
        let elsewhere = gitWord("config", "--get", "core.hooksPath")
        if !elsewhere.isEmpty { say("note: git takes its hooks from \(elsewhere) here, so each of these runs only if the hook of the same name there calls the repository's own") }
        return
    }
    let file = try rolesFile(a.options["roles"])
    let project = a.home.project == general ? nil : a.home.project
    say(file.path.map { "roles file: " + $0 } ?? "no \(rolesFileName) in this repository (`post roles --init` writes one): test and review are required, and no paths are checked")
    say("required: " + (file.required.isEmpty ? "none" : file.required.joined(separator: ", ")))
    if !file.limits.isEmpty { say("limits: " + file.limits.map { "\($0.name) \($0.value == $0.value.rounded() ? String(Int($0.value)) : String($0.value))" }.joined(separator: ", ")) }
    let held = try db.run("select r.role, a.project, a.branch, a.name from roles r join agents a on a.id = r.agent" + (project == nil ? "" : " where a.project = ?") + " order by r.role, a.seen desc", project.map { [.text($0)] } ?? [])
    var names = file.roles.keys.sorted()
    for r in held where !names.contains(r[0].text) { names.append(r[0].text) }
    for role in names {
        let who = held.filter { $0[0].text == role }.map { full($0[1].text, $0[2].text, $0[3].text, project ?? general) }
        let write = file.roles[role].map { $0.isEmpty ? "changes nothing" : "may change " + $0.joined(separator: ", ") } ?? (file.path == nil ? "" : "not in the roles file")
        say("  \(role): " + [write, who.isEmpty ? "held by nobody" : "held by " + who.joined(separator: ", ")].filter { !$0.isEmpty }.joined(separator: "; "))
    }
}

/// The command a hook should call: the `post` launcher above the program when there is one.
func launcher() -> String {
    let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let above = me.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("post").path
    return FileManager.default.isExecutableFile(atPath: above) ? above : me.path
}

/// The hook's question: may the session that commits change these files? True when it may, or when nothing says who it is.
func checkCommit(_ db: Db, _ a: Asked) throws -> Bool {
    let file = try rolesFile(a.options["roles"])
    guard file.path != nil, !file.roles.isEmpty else { return true }
    var role = a.options["role"] ?? ProcessInfo.processInfo.environment["POST_ROLE"]
    if role == nil, let name = a.home.name, let id = try findAgent(db, a.home.project, a.home.branch, name) { role = try roleOf(db, id) }
    if !(try checkBranch(db, a, hook: "pre-commit")) { return false }
    guard let role, !role.isEmpty else { return true }         // a person, or a session with no role: not this check's business
    guard let write = file.roles[role] else { throw Fail("\(rolesFileName) has no role called \(role)") }
    let staged = runGit(["diff", "--cached", "--name-only", "-z"])
    if staged.code != 0 { throw Fail("git could not list what is being committed") }
    let outside = staged.out.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.filter { path in !write.contains { fits(path, $0) } }
    if outside.isEmpty { return true }
    complain("post: the role \(role) may not change: " + outside.prefix(12).joined(separator: ", ") + (outside.count > 12 ? " and \(outside.count - 12) more" : ""))
    complain("post: " + (write.isEmpty ? "it changes no files" : "it may change: " + write.joined(separator: ", ")) + "  (\(file.path!)). Ask the session that owns those files, by mail.")
    return false
}

/// The page's commit view: the newest commits sent as ready, and where each role stands on them.
func commitsFor(_ db: Db, _ project: String) throws -> [[String: Any]] {
    let scope = project.isEmpty ? "" : "join msgs m on m.id = k.msg join agents s on s.id = m.src join agents d on d.id = m.dst where (s.project = ? or d.project = ?) and "
    let rows = try db.run("select k.sha, max(k.msg) from marks k " + (scope.isEmpty ? "where " : scope) + "k.outcome = 'ready' group by k.sha order by 2 desc limit 12", project.isEmpty ? [] : [.text(project), .text(project)])
    let required = RolesFile().required
    return try rows.map { row in
        let (ready, roles) = try standing(db, row[0].text, required, project: project.isEmpty ? nil : project)
        return ["sha": row[0].text, "msg": row[1].int, "at": ready?[4].int ?? 0,
                "from": ready.map { full($0[5].text, $0[6].text, $0[7].text, project.isEmpty ? general : project) } ?? "",
                "roles": roles.map { ["role": $0.0, "state": $0.1.word, "detail": $0.1.detail] }]
    }
}

/// The hooks' other question: may this session move a protected branch there? A person, with no name set, is not asked.
/// A protected branch takes only a commit that every required role has passed, so a session never commits or merges on it:
/// it works on a branch of its own, and the protected one is moved forward to the commit that passed.
func checkBranch(_ db: Db, _ a: Asked, hook given: String? = nil) throws -> Bool {
    let file = try rolesFile(a.options["roles"])
    guard file.path != nil, !file.protected.isEmpty else { return true }
    let env = ProcessInfo.processInfo.environment
    guard a.home.name != nil || !(a.options["role"] ?? env["POST_ROLE"] ?? "").isEmpty else { return true }
    let hook = given ?? a.words.first ?? "pre-commit"
    let project = a.home.project == general ? nil : a.home.project
    func refuse(_ branch: String, _ why: String) -> Bool {
        complain("post: the branch \(branch) is protected (\(file.path!)): " + why)
        complain("post: work on a branch of your own, send the commit as ready, and move \(branch) to it when `post status` says every required role has passed.")
        return false
    }
    func passed(_ sha: String) throws -> String? {
        let s = try passedFor(db, sha, file.required, project)
        return s.passed ? nil : "the commit \(sha.prefix(10)) has not passed: " + (s.failed.map { $0 + " failed" } + s.open.map { $0 + " waiting" }).joined(separator: ", ")
    }
    func lines() -> [[String]] { String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map { $0.split(separator: " ").map(String.init) } }
    func gone(_ sha: String) -> Bool { sha.allSatisfy { $0 == "0" } }
    switch hook {
    case "pre-commit", "pre-merge-commit":
        let branch = gitWord("branch", "--show-current")
        return file.protected.contains(branch) ? refuse(branch, "a session does not commit or merge on it") : true
    case "pre-push":                                    // LOCAL-REF LOCAL-SHA REMOTE-REF REMOTE-SHA
        for l in lines() where l.count == 4 && l[2].hasPrefix("refs/heads/") && file.protected.contains(String(l[2].dropFirst(11))) {
            if gone(l[1]) { return refuse(String(l[2].dropFirst(11)), "a session does not delete it") }
            if let why = try passed(l[1]) { return refuse(String(l[2].dropFirst(11)), why) }
        }
        return true
    case "reference-transaction":                       // OLD NEW REF, asked while the change can still be refused
        guard a.words.count > 1, a.words[1] == "prepared" else { return true }
        for l in lines() where l.count == 3 && l[2].hasPrefix("refs/heads/") && file.protected.contains(String(l[2].dropFirst(11))) && (l[0] != l[1] || gone(l[1])) {
            if gone(l[1]) { return refuse(String(l[2].dropFirst(11)), "a session does not delete it") }
            if let why = try passed(l[1]) { return refuse(String(l[2].dropFirst(11)), why) }
        }
        return true
    default:
        throw Fail("check-branch is asked by a git hook: pre-commit, pre-merge-commit, pre-push or reference-transaction")
    }
}

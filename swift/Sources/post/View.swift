import Foundation
#if canImport(Glibc)
import Glibc
private let streamType = Int32(SOCK_STREAM.rawValue)
#elseif canImport(Musl)
import Musl
private let streamType = Int32(SOCK_STREAM)
#else
import Darwin
private let streamType = SOCK_STREAM
#endif

// The page to watch the mail on: `post serve`. Looking changes nothing. The owner can do two things from it, as the owner's inbox only:
// mark a message to them as read, and answer a message. It listens on this machine only.

typealias J = [String: Any]
private let owner = "robert"
private let boardPort: Int = {
    let url = ProcessInfo.processInfo.environment["BOARD_URL"] ?? "http://127.0.0.1:8790"
    return Int(url.split(separator: "/").dropFirst().first?.split(separator: ":").last ?? "") ?? 8790
}()

// ---- a small HTTP/1.1 server and client on plain sockets: one thread a request, the connection closed after each answer

private struct Request { var method = "", path = "", query: [String: String] = [:], headers: [String: String] = [:], body = Data() }
private struct Response { var code: Int; var kind: String; var body: Data }
private let reasons = [200: "OK", 201: "Created", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 413: "Payload Too Large", 415: "Unsupported Media Type", 500: "Internal Server Error", 501: "Not Implemented"]

private func sendAll(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { raw in
        var sent = 0
        while sent < raw.count {
            let n = send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
            if n <= 0 { return }
            sent += n
        }
    }
}

private func headOf(_ text: String) -> (first: [Substring], headers: [String: String]) {
    let lines = text.components(separatedBy: "\r\n")
    var headers: [String: String] = [:]
    for l in lines.dropFirst() { if let c = l.firstIndex(of: ":") { headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces) } }
    return (lines[0].split(separator: " "), headers)
}

private func readRequest(_ fd: Int32) -> Request? {
    var buffer = Data(), chunk = [UInt8](repeating: 0, count: 65536)
    let end = Data("\r\n\r\n".utf8)
    var headEnd: Range<Data.Index>?
    while headEnd == nil {
        let n = recv(fd, &chunk, chunk.count, 0)
        if n <= 0 { return nil }
        buffer.append(contentsOf: chunk[0..<n])
        headEnd = buffer.range(of: end)
        if headEnd == nil && buffer.count > 64_000 { return nil }
    }
    let (first, headers) = headOf(String(decoding: buffer[..<headEnd!.lowerBound], as: UTF8.self))
    guard first.count == 3 else { return nil }
    var r = Request(method: String(first[0]), headers: headers)
    let length = Int(headers["content-length"] ?? "0") ?? 0
    if length < 0 { return nil }
    if length > 40_000 { r.body = Data(count: 40_001); return finish(&r, String(first[1])) }      // refused in words by the handler, never read
    var body = Data(buffer[headEnd!.upperBound...])
    while body.count < length {
        let n = recv(fd, &chunk, chunk.count, 0)
        if n <= 0 { return nil }
        body.append(contentsOf: chunk[0..<n])
    }
    r.body = body.prefix(length)
    return finish(&r, String(first[1]))
}

private func finish(_ r: inout Request, _ target: String) -> Request {
    let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
    r.path = String(parts[0])
    if parts.count > 1 {
        for pair in parts[1].split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(kv[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
            if r.query[key] == nil && kv.count > 1 && !kv[1].isEmpty { r.query[key] = String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "" }
        }
    }
    return r
}

private func serve(port: Int, handler: @escaping (Request) -> Response) -> Never {
    let fd = socket(AF_INET, streamType, 0)
    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(port).bigEndian
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)        // this machine only
    let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    if bound != 0 || listen(fd, 128) != 0 { complain("post: port \(port) can't be used: \(String(cString: strerror(errno)))"); exit(1) }
    say("post: http://127.0.0.1:\(port)  (Ctrl-C ends it)")
    while true {
        let client = accept(fd, nil, nil)
        if client < 0 { continue }
        Thread.detachNewThread {
            var wait = timeval(tv_sec: 30, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            defer { close(client) }
            guard let request = readRequest(client) else { return }
            let r = handler(request)
            let head = "HTTP/1.1 \(r.code) \(reasons[r.code] ?? "Status")\r\nContent-Type: \(r.kind)\r\nContent-Length: \(r.body.count)\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
            sendAll(client, Data(head.utf8) + (request.method == "HEAD" ? Data() : r.body))
        }
    }
}

/// Asks the agent board on this computer. nil when it does not answer in two seconds or says anything but 200.
private func board(_ path: String) -> Any? {
    let fd = socket(AF_INET, streamType, 0)
    if fd < 0 { return nil }
    defer { close(fd) }
    var wait = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(boardPort).bigEndian
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    if ok != 0 { return nil }
    sendAll(fd, Data("GET \(path) HTTP/1.0\r\nHost: 127.0.0.1:\(boardPort)\r\nConnection: close\r\n\r\n".utf8))
    var all = Data(), chunk = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = recv(fd, &chunk, chunk.count, 0)
        if n < 0 { return nil }
        if n == 0 { break }
        all.append(contentsOf: chunk[0..<n])
        if all.count > 64_000_000 { return nil }
    }
    guard let headEnd = all.range(of: Data("\r\n\r\n".utf8)) else { return nil }
    let (first, headers) = headOf(String(decoding: all[..<headEnd.lowerBound], as: UTF8.self))
    guard first.count >= 2, first[1] == "200", !(headers["transfer-encoding"] ?? "").lowercased().contains("chunked") else { return nil }
    return try? JSONSerialization.jsonObject(with: all[headEnd.upperBound...])
}

// ---- what the board knows, asked at most twice a minute

private let lock = NSLock()
private var runs: [String: (at: Int, tasks: [String: J])] = [:]
private var agentsAt = 0
private var agentsKnown: [String: J] = [:]
private func num(_ v: Any?) -> Int { (v as? NSNumber)?.intValue ?? 0 }
private func orNull(_ v: Any?) -> Any { v ?? NSNull() }

/// What the agent board says about the tasks that subjects name, like r10-copy. Nothing if it is not there.
private func tasksNamed(_ subjects: [String], _ at: Int) -> J {
    lock.lock(); defer { lock.unlock() }
    var found: J = [:]
    for task in Set(subjects.flatMap { all("\\b(r\\d+-[a-z0-9][a-z0-9-]*[a-z0-9])\\b", in: $0, group: 1) }) {
        let run = String(task.split(separator: "-")[0])
        if runs[run] == nil || at - runs[run]!.at > 30 {
            var known: [String: J] = [:]
            for v in ((board("/api/runs/" + run) as? J)?["tasks"] as? [J]) ?? [] {
                guard let t = v["task"] as? J, let id = t["id"] as? String, let title = t["title"], let status = t["status"], let progress = t["progress"], t["updatedAt"] is NSNumber else { break }
                known[id] = ["title": title, "status": status, "progress": progress, "quiet": orNull(v["quietMin"]), "started": num(t["startedAt"]) / 1000,
                             "finished": num(t["finishedAt"]) / 1000, "updated": num(t["updatedAt"]) / 1000, "session": orNull((v["session"] as? J)?["state"])]
            }
            runs[run] = (at, known)
        }
        if let t = runs[run]?.tasks[task] { found[task] = t }
    }
    return found
}

/// The sessions the agent board knows, by the name they send mail under. Nothing if the board is not there.
private func onBoard(_ at: Int) -> [String: J] {
    lock.lock(); defer { lock.unlock() }
    if at - agentsAt > 30 {
        var known: [String: J] = [:]
        for a in (board("/api/agents") as? [J]) ?? [] {
            guard let s = a["session"] as? J, let helper = a["helper"] as? Bool, let state = s["state"], let idle = s["idleMin"], let context = s["contextTokens"], let id = s["id"] as? String else { break }
            if let mail = s["mail"] as? String, !mail.isEmpty, !helper, known[mail] == nil {
                known[mail] = ["state": state, "idle": idle, "context": context, "repo": s["repo"] as? String ?? "", "branch": s["branch"] as? String ?? "",
                               "session": String(id.prefix(8)), "tasks": (a["tasks"] as? [Any])?.count ?? 0]
            }
        }
        agentsAt = at
        agentsKnown = known
    }
    return agentsKnown
}

// ---- the page's answers

/// `project` "" is every project; `who` is an inbox's number, 0 for all.
func state(_ db: Db, _ who: Int, _ project: String) throws -> J {
    let at = now()
    let home = project.isEmpty ? general : project      // an inbox of no project is shown by its bare name
    let projects: [J] = try db.run("""
        select a.project, (select count(*) from msgs m join agents x on x.id = m.dst where x.project = a.project and m.read = 0)
        from agents a group by a.project order by a.project
        """).map { ["name": $0[0].text, "unread": $0[1].int] }
    func n(_ v: Val) -> Any { v.isNull ? NSNull() : v.int }
    var agents: [J] = try db.run("""
        select a.id, a.project, a.branch, a.name, a.seen, (select count(*) from msgs where dst = a.id and read = 0),
               (select count(*) from msgs where dst = a.id or src = a.id), (select min(ts) from msgs where dst = a.id and read = 0),
               (select max(ts) from msgs where dst = a.id and read = 0)
        from agents a \(project.isEmpty ? "" : "where a.project = ?") order by a.project, a.name, a.branch
        """, project.isEmpty ? [] : [.text(project)]).map {
        ["id": $0[0].int, "name": full($0[1].text, $0[2].text, $0[3].text, home), "project": $0[1].text, "branch": $0[2].text, "seen": at - $0[4].int, "seenAt": $0[4].int,
         "unread": $0[5].int, "total": $0[6].int, "oldest": n($0[7]), "newest": n($0[8])]
    }
    // The same agent on the board: found by the name it sends mail under, bare or with its project.
    let known = onBoard(at)
    for i in agents.indices {
        let name = agents[i]["name"] as! String, place = agents[i]["project"] as! String
        let bare = String((name.split(separator: "/").last ?? "").split(separator: "@", omittingEmptySubsequences: false).first ?? "")
        let fits = place.isEmpty || place == general || known[name] != nil || (known[bare]?["repo"] as? String) == place
        agents[i]["board"] = fits ? orNull(known[name] ?? known[bare]) : NSNull()
    }
    var wheres: [String] = [], args: [Val] = []
    if who != 0 { wheres.append("(m.src = ? or m.dst = ?)"); args += [.int(Int64(who)), .int(Int64(who))] }
    if !project.isEmpty { wheres.append("(a.project = ? or b.project = ?)"); args += [.text(project), .text(project)] }
    let msgs: [J] = try db.run(head + (wheres.isEmpty ? "" : "where " + wheres.joined(separator: " and ") + " ") + "order by m.id desc limit 300", args).map { r in
        // A message opened before times were kept says 1: opened, nobody knows when.
        ["id": r[0].int, "age": at - r[1].int, "from": full(r[10].text, r[11].text, r[2].text, home), "to": full(r[12].text, r[13].text, r[3].text, home),
         "kind": kinds.indices.contains(r[4].int) ? kinds[r[4].int] : "note", "re": n(r[5]), "read": r[6].int != 0, "subject": r[7].text,
         "key": r[8].blob.map { hex($0) as Any } ?? NSNull(), "size": n(r[9]), "at": r[1].int, "readAt": r[6].int > 1 ? r[6].int as Any : NSNull()]
    }
    let s = try stats(db)
    return ["stats": ["file": s.file, "messages": s.messages, "unread": s.unread, "bodies": s.bodies, "sent": s.sent, "raw": s.raw, "stored": s.stored, "dictionaries": s.dictionaries],
            "projects": projects, "agents": agents, "messages": msgs, "now": at, "tasks": tasksNamed(msgs.map { $0["subject"] as! String }, at),
            "commits": try commitsFor(db, project), "plan": try tasksFor(db, project)]
}

/// The owner's inbox: the one the page acts as, and the only one.
func ownerId(_ db: Db) throws -> Int { try makeAgent(db, general, "", owner) }

/// Marks a message to the owner as read. True if it was unread.
func markRead(_ db: Db, _ id: Int) throws -> Bool {
    try db.run("update msgs set read = ? where id = ? and dst = ? and read = 0", [.int(Int64(now())), .int(Int64(id)), .int(Int64(try ownerId(db)))])
    return db.changes == 1
}

/// The owner's answer to message `id`: it goes to the other side of that message, and a message to the owner counts as read.
func answer(_ db: Db, _ id: Int, _ given: String) throws -> Int {
    let text = given.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty || text.unicodeScalars.count > 8000 { throw Fail("write 1 to 8000 characters") }
    let me = try ownerId(db)
    guard let row = try db.one("select src, dst from msgs where id = ?", [.int(Int64(id))]) else { throw Fail("there is no message #\(id) to answer") }
    let to = row[0].int != me ? row[0].int : row[1].int
    // The first line is the subject. Whatever does not fit there is the body.
    let line = text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }).first.map(String.init) ?? ""
    let first = line.unicodeScalars.split { $0.properties.isWhitespace }.map { String(String.UnicodeScalarView($0)) }.joined(separator: " ")
    let subject = first.unicodeScalars.count <= 200 ? first : String(String.UnicodeScalarView(first.unicodeScalars.prefix(197))) + "..."
    return try db.writing {
        let new = try send(db, me, to, "reply", subject, text != subject ? Array(text.utf8) : nil, id)
        _ = try markRead(db, id)
        try db.run("update agents set seen = ? where id = ?", [.int(Int64(now())), .int(Int64(me))])
        return new
    }
}

/// The folder with view.html: beside the program or above it, or what POST_HOME names.
private let pageFile: String = {
    var places = [ProcessInfo.processInfo.environment["POST_HOME"] ?? ""].filter { !$0.isEmpty }
    var dir = ((Bundle.main.executablePath ?? CommandLine.arguments[0]) as NSString).resolvingSymlinksInPath
    for _ in 0..<6 { dir = (dir as NSString).deletingLastPathComponent; places.append(dir) }
    return (places.first { FileManager.default.fileExists(atPath: $0 + "/view.html") } ?? ".") + "/view.html"
}()

private let plain = "text/plain; charset=utf-8"
private func words(_ code: Int, _ text: String) -> Response { Response(code: code, kind: plain, body: Data(text.utf8)) }
private func json(_ code: Int, _ v: Any) -> Response { Response(code: code, kind: "application/json", body: (try? JSONSerialization.data(withJSONObject: v)) ?? Data("{}".utf8)) }

private func handle(_ r: Request) -> Response {
    // Only by this machine's own names: a page elsewhere whose name is pointed at 127.0.0.1 must not be able to read the mail.
    let host = r.headers["host"] ?? ""
    let name = host.lastIndex(of: ":").map { String(host[..<$0]) } ?? host
    if !(name == "127.0.0.1" || name == "localhost" || host.hasPrefix("[::1]")) { return words(403, "use http://127.0.0.1") }
    do {
        switch r.method {
        case "GET":
            if r.path == "/" {
                guard let page = FileManager.default.contents(atPath: pageFile) else { return words(500, "view.html is missing") }
                return Response(code: 200, kind: "text/html; charset=utf-8", body: page)
            }
            guard r.path == "/api/state" || r.path == "/api/body" else { return words(404, "not found") }
            let db = try connect()
            defer { db.close() }
            if r.path == "/api/state" {
                guard let who = Int(r.query["agent"] ?? "0") else { return words(400, "invalid literal for int() with base 10: '\(r.query["agent"] ?? "")'") }
                return json(200, try state(db, who, r.query["project"] ?? ""))
            }
            guard let id = Int(r.query["id"] ?? "0") else { return words(400, "invalid literal for int() with base 10: '\(r.query["id"] ?? "")'") }
            let h = try db.one("select h from msgs where id = ?", [.int(Int64(id))])?[0].blob
            return Response(code: 200, kind: plain, body: Data(try h.map { try getBlob(db, $0) } ?? []))
        case "POST":
            // A page elsewhere can't send JSON here without asking first, and nothing here says yes.
            if (r.headers["content-type"] ?? "").split(separator: ";", omittingEmptySubsequences: false).first?.trimmingCharacters(in: .whitespaces) != "application/json" { return words(415, "send JSON") }
            if r.body.count > 40_000 { return words(413, "too large") }
            guard let sent = (try? JSONSerialization.jsonObject(with: r.body)) as? J else { return words(400, "send a JSON object") }
            let given = sent["id"]
            guard let id = (given as? NSNumber)?.intValue ?? (given as? String).flatMap({ Int($0) }) else { return words(400, "'id'") }
            guard r.path == "/api/read" || r.path == "/api/answer" else { return words(404, "not found") }
            let db = try connect()
            defer { db.close() }
            if r.path == "/api/read" { return json(200, ["read": try markRead(db, id)]) }
            let text = sent["text"].map { $0 as? String ?? "\($0)" } ?? ""
            return json(201, ["id": try answer(db, id, text)])
        default:
            return words(501, "Unsupported method ('\(r.method)')")
        }
    } catch let f as Fail {
        return words(400, f.text)
    } catch {
        return words(400, "\(error)")
    }
}

func servePage(port: Int) -> Never { serve(port: port, handler: handle) }

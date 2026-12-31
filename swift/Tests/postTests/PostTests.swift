import XCTest
@testable import post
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

// Run with: swift test
// Every command goes to the built program, each test with a mail file of its own, and the checks that look into the file
// read it with the program's own code. POST_BIN=PATH sends the commands to another program instead: with
//     POST_ENGINE=python POST_BIN=../post swift test
// they go to the Python one, which shows that the two keep the same file.

private typealias Got = (code: Int32, out: [UInt8], err: String)

private func freePort() -> Int {
    let fd = socket(AF_INET, streamType, 0)
    defer { close(fd) }
    var a = sockaddr_in()
    a.sin_family = sa_family_t(AF_INET)
    inet_pton(AF_INET, "127.0.0.1", &a.sin_addr)
    _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    var n = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &n) } }
    return Int(in_port_t(bigEndian: a.sin_port))
}
/// The status the page gives one request, 0 when it gives none.
private func status(_ port: Int, _ method: String, _ path: String, host: String, kind: String? = nil, body: String = "") -> Int {
    let fd = socket(AF_INET, streamType, 0)
    defer { close(fd) }
    var wait = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
    var a = sockaddr_in()
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = in_port_t(port).bigEndian
    inet_pton(AF_INET, "127.0.0.1", &a.sin_addr)
    if withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) != 0 { return 0 }
    var head = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n"
    if let kind { head += "Content-Type: \(kind)\r\n" }
    if method != "GET" { head += "Content-Length: \(body.utf8.count)\r\n" }
    let bytes = Array((head + "\r\n" + body).utf8)
    if send(fd, bytes, bytes.count, 0) != bytes.count { return 0 }
    var all: [UInt8] = [], chunk = [UInt8](repeating: 0, count: 4096)
    while true { let n = recv(fd, &chunk, chunk.count, 0); if n <= 0 { break }; all += chunk[0..<n] }
    let first = String(decoding: all.prefix(40), as: UTF8.self).split(separator: " ")
    return first.count > 1 ? Int(first[1]) ?? 0 : 0
}
final class PostTests: XCTestCase {
    private var dir = ""
    private var before: [String: String?] = [:]

    private static let program: String = {
        if let named = ProcessInfo.processInfo.environment["POST_BIN"], !named.isEmpty { return URL(fileURLWithPath: named).standardizedFileURL.path }
        #if os(macOS)
        for b in Bundle.allBundles where b.bundlePath.hasSuffix(".xctest") { return b.bundleURL.deletingLastPathComponent().appendingPathComponent("post").path }
        #endif
        return Bundle.main.bundleURL.appendingPathComponent("post").path
    }()

    override func setUp() {
        dir = NSTemporaryDirectory() + "post-test-" + UUID().uuidString
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for name in ["POST_DB", "POST_ID", "POST_PROJECT", "POST_BRANCH"] { before[name] = ProcessInfo.processInfo.environment[name]; unsetenv(name) }
        setenv("POST_DB", dir + "/post.db", 1)
        continueAfterFailure = false
    }
    override func tearDown() {
        onEncode = nil
        try? FileManager.default.removeItem(atPath: dir)
        for (name, value) in before { if let value { setenv(name, value, 1) } else { unsetenv(name) } }
    }

    private func start(_ program: String, _ argv: [String], cwd: String? = nil) -> (Process, Pipe, Pipe) {
        let p = Process(), out = Pipe(), err = Pipe()
        p.executableURL = URL(fileURLWithPath: program)
        p.arguments = argv
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        try! p.run()
        return (p, out, err)
    }
    private func runPost(_ argv: [String], cwd: String? = nil) -> Got {
        let (p, out, err) = start(Self.program, argv, cwd: cwd)
        var said = Data()
        let reading = DispatchGroup()
        DispatchQueue.global().async(group: reading) { said = err.fileHandleForReading.readDataToEndOfFile() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        reading.wait()
        p.waitUntilExit()
        return (p.terminationStatus, Array(data), String(decoding: said, as: UTF8.self))
    }
    @discardableResult
    private func ok(_ argv: String..., cwd: String? = nil, line: UInt = #line) -> String {
        let got = runPost(argv, cwd: cwd)
        XCTAssertEqual(got.code, 0, got.err, line: line)
        return String(decoding: got.out, as: UTF8.self)
    }
    private func write(_ name: String, _ text: String) -> String {
        let path = dir + "/" + name
        try! Data(text.utf8).write(to: URL(fileURLWithPath: path))
        return path
    }
    private func git(_ argv: [String]) {
        let (p, out, err) = start("/usr/bin/env", ["git"] + argv)
        _ = out.fileHandleForReading.readDataToEndOfFile(); _ = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "git " + argv.joined(separator: " "))
    }
    private func count(_ db: Db, _ sql: String) throws -> Int { try db.one(sql)![0].int }

    // ---- a page of its own, for the tests that ask it

    private func withPage(_ work: (Int) -> Void) {
        let port = freePort()
        let (p, out, _) = start(Self.program, ["serve", "--port", String(port)])
        defer { p.terminate(); p.waitUntilExit() }
        _ = out.fileHandleForReading.availableData      // its first line: it is listening
        work(port)
    }

    // ---- the tests

    func testAMessageArrivesAndIsReadOnce() {
        ok("--as", "review", "inbox")                       // makes the inbox
        XCTAssertEqual(ok("send", "review", "QUICK: look at b06194bd", "three lines in MovableContent.swift", "--as", "builder", "-k", "quick"), "sent #1 to review\n")
        let inbox = ok("--as", "review", "inbox")
        XCTAssert(inbox.contains("*#1 builder>review quick"))
        XCTAssert(inbox.contains("| QUICK: look at b06194bd"))
        XCTAssertFalse(inbox.contains("three lines"), "an inbox shows headers only")
        XCTAssert(ok("--as", "review", "get", "1").contains("three lines in MovableContent.swift"))
        XCTAssertEqual(ok("--as", "review", "inbox"), "nothing new\n")
        XCTAssert(ok("--as", "review", "inbox", "--all").contains(" #1 "))
    }

    func testOptionsComeAnywhereAndABodyMayStartWithADash() {
        ok("--as", "review", "inbox")
        ok("send", "review", "subject", "-k", "deep", "the body", "--as", "builder")
        ok("--as", "builder", "send", "-k", "quick", "review", "second", "--", "- a list item")
        XCTAssert(ok("inbox", "--as", "review").contains("deep"))
        XCTAssert(ok("get", "2", "--as", "review").contains("- a list item"))
    }

    func testPeekAndAnotherReaderLeaveItUnread() {
        ok("--as", "review", "inbox")
        ok("--as", "builder", "send", "review", "subject", "body")
        ok("--as", "review", "get", "1", "--peek")
        ok("--as", "builder", "get", "1")
        XCTAssert(ok("--as", "review", "inbox").contains("*#1"))
    }

    func testNobodyByThatName() {
        let got = runPost(["--as", "builder", "send", "nobody", "subject"])
        XCTAssertEqual(got.code, 1)
        XCTAssert(got.err.contains("nobody is called nobody"))
        ok("--as", "builder", "send", "nobody", "subject", "--new")
    }

    func testWhoYouAreIsNeeded() {
        let got = runPost(["inbox"])
        XCTAssertEqual(got.code, 1)
        XCTAssert(got.err.contains("say who you are"))
    }

    func testTheSameBodyIsKeptOnce() throws {
        for name in ["a", "b", "c"] { ok("--as", name, "inbox") }
        let body = String(repeating: "the same long log line\n", count: 200)
        for name in ["a", "b", "c"] { ok("--as", "sender", "send", name, "log", body) }
        let db = try connect()
        XCTAssertEqual(try count(db, "select count(*) from blobs"), 1)
        let s = try stats(db)
        XCTAssertEqual(s.sent, 3 * body.utf8.count)
        XCTAssertEqual(s.raw, body.utf8.count)
        XCTAssertLessThan(s.stored, body.utf8.count / 20)
    }

    func testBodiesComeBackAsTheyWere() throws {
        let db = try connect()
        let all = Array(0...255).map { UInt8($0) }
        let samples: [[UInt8]] = [Array("x".utf8), Array("short text".utf8), Array(Array(repeating: all, count: 40).joined()),
                                  Array(String(repeating: "By reading only. No finding. ", count: 30).utf8), (0..<3000).map { _ in UInt8.random(in: 0...255) }]
        for data in samples { XCTAssertEqual(try getBlob(db, try putBlob(db, data)), data) }
    }

    func testAShortMessageIsSmallerWithTheDictionary() throws {
        let text = Array("QUICK: please look over the commit. By reading only. Nothing built or run. No finding.".utf8)
        let db = try connect()
        let (d, z) = try encode(db, text)
        XCTAssertEqual(d, 1)
        XCTAssertLessThan(z.count, deflate(text).count)
        XCTAssertLessThan(z.count, text.count / 2)
    }

    func testPutCatAndLines() {
        let path = write("numbers.txt", (1...50).map { "line \($0)" }.joined(separator: "\n"))
        let key = ok("put", path).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssert(key.hasPrefix("blob:"))
        XCTAssertEqual(ok("cat", key + "#3-4"), "line 3\nline 4")
        XCTAssertEqual(ok("cat", String(key.prefix(13)), "-l", "50"), "line 50")
        XCTAssertEqual(runPost(["cat", "blob:ffff"]).code, 1)
    }

    func testAGitKeyReadsLinesFromACommit() {
        let repo = dir + "/repo"
        try! FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        let g = ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        git(g + ["init", "-q"])
        _ = write("repo/a.txt", "one\ntwo\nthree\n")
        git(g + ["add", "a.txt"])
        git(g + ["commit", "-q", "-m", "first"])
        XCTAssertEqual(ok("cat", "git:\(repo)@HEAD:a.txt#2-3"), "two\nthree")
        XCTAssertEqual(runPost(["cat", "git:\(repo)@HEAD:missing.txt"]).code, 1)
    }

    func testFindAndThread() {
        ok("--as", "review", "inbox")
        ok("--as", "builder", "send", "review", "hairline on Android", "the drawLine width")
        ok("--as", "review", "send", "builder", "no finding", "-r", "1")
        ok("--as", "builder", "send", "review", "thanks", "-r", "2")
        ok("--as", "builder", "send", "review", "another matter")
        XCTAssert(ok("find", "drawline").contains("#1 "))
        XCTAssert(ok("find", "hairline", "android").contains("#1 "))
        XCTAssertEqual(ok("find", "nothingofthekind"), "nothing found\n")
        let thread = ok("--as", "review", "thread", "3")
        let numbers = thread.split(separator: "\n").map { line in String(line.split(separator: " ")[0].drop { $0 == "*" }) }
        XCTAssertEqual(numbers, ["#1", "#2", "#3"])
        XCTAssert(thread.contains("reply re#1"))
    }

    func testWaitEndsWhenMailComes() {
        ok("--as", "review", "inbox")
        XCTAssertEqual(ok("--as", "review", "wait", "--timeout", "0.2", "--every", "0.05"), "nothing new\n")
        ok("--as", "builder", "send", "review", "here")
        XCTAssert(ok("--as", "review", "wait", "--timeout", "5").contains("#1 builder>review"))
    }

    func testGcRemovesOldReadMailAndItsBody() throws {
        ok("--as", "review", "inbox")
        ok("--as", "builder", "send", "review", "old", String(repeating: "an old body ", count: 50))
        ok("--as", "builder", "send", "review", "new", String(repeating: "a new body ", count: 50))
        ok("--as", "review", "get", "1")
        let db = try connect()
        try db.run("update msgs set read = ? where id = 1", [.int(Int64(now() - 30 * 86400))])
        db.close()
        XCTAssert(ok("gc", "--days", "14", "--blobs").contains("1 messages removed, 1 bodies removed"))
        XCTAssert(ok("--as", "review", "inbox").contains("*#2"))
        XCTAssertEqual(ok("find", "old"), "nothing found\n")
    }

    func testGcKeepsABodyThatMailStillNames() {
        ok("--as", "review", "inbox")
        let inner = ok("put", write("inner.txt", String(repeating: "the inner log\n", count: 40))).trimmingCharacters(in: .whitespacesAndNewlines)
        let outer = ok("put", write("outer.txt", "see " + inner + " for the rest\n")).trimmingCharacters(in: .whitespacesAndNewlines)
        let loose = ok("put", write("loose.txt", String(repeating: "nobody names this\n", count: 40))).trimmingCharacters(in: .whitespacesAndNewlines)
        ok("--as", "builder", "send", "review", "the log is " + outer.prefix(13))        // a shortened key, in the subject
        XCTAssert(ok("gc", "--blobs").contains("0 messages removed, 1 bodies removed"))
        XCTAssert(ok("cat", inner).contains("the inner log"))
        XCTAssert(ok("cat", outer).contains("for the rest"))
        XCTAssertNotEqual(runPost(["cat", loose]).code, 0)
    }

    func testANumberIsNeverGivenOutTwice() throws {
        ok("--as", "review", "inbox")
        ok("--as", "builder", "send", "review", "first")
        ok("--as", "builder", "send", "review", "second")
        ok("--as", "review", "get", "2")
        let db = try connect()
        try db.run("update msgs set read = 1, ts = 1000 where id = 2")       // opened, and sent long ago
        db.close()
        XCTAssert(ok("gc").contains("1 messages removed"))
        XCTAssert(ok("--as", "builder", "send", "review", "third").contains("sent #3"))
    }

    func testAFileWhoseNumbersCouldRepeatIsTakenOver() throws {
        var db = try Db(dbPath())
        try db.script(schema.replacingOccurrences(of: " autoincrement", with: ""))
        try db.run("insert into dicts(id, data) values (1, ?)", [.blob(seed)])
        try db.run("insert into agents(id, name, made, seen) values (1, 'builder', 1, 1), (2, 'review', 1, 1)")
        try db.run("insert into msgs(id, ts, src, dst, kind, subj) values (7, 1, 1, 2, 0, 'kept')")
        try db.run("insert into words(rowid, subj, body) values (7, 'kept', '')")
        db.close()
        XCTAssert(ok("--as", "review", "inbox").contains("#7 builder>review"))
        XCTAssert(ok("find", "kept").contains("#7"))
        ok("--as", "review", "get", "7")
        db = try connect()
        try db.run("update msgs set read = 1")
        XCTAssertEqual(try db.run("select name from sqlite_master where type = 'index' and tbl_name = 'msgs'").map { $0[0].text }.sorted(), ["by_body", "unread"])
        db.close()
        ok("gc")
        XCTAssert(ok("--as", "builder", "send", "review", "next").contains("sent #8"))
    }

    func testNobodySwapsTheDictionaryWhileABodyIsPacked() throws {
        ok("--as", "review", "inbox")
        let db = try connect()
        let other = try Db(dbPath())
        other.patience(50)
        var packed = 0
        onEncode = {
            let refused = (try? other.run("begin immediate")) == nil       // what `train` begins with
            XCTAssert(refused)
            packed += 1
        }
        _ = try post.send(db, 1, 1, "note", "subject", Array(String(repeating: "a body ", count: 30).utf8))
        onEncode = nil
        XCTAssertEqual(packed, 1)
        try other.run("begin immediate")        // and afterwards it may
        try other.run("rollback")
    }

    func testThePageAnswersOnlyToThisMachinesNames() {
        withPage { port in
            XCTAssertEqual(status(port, "GET", "/api/state", host: "127.0.0.1:\(port)"), 200)
            XCTAssertEqual(status(port, "GET", "/api/state", host: "localhost:\(port)"), 200)
            XCTAssertEqual(status(port, "GET", "/api/state", host: "evil.example:\(port)"), 403)
            XCTAssertEqual(status(port, "GET", "/api/state", host: "127.0.0.1.evil.example"), 403)
        }
    }

    func testThreadShowsWhatIsLeftAfterItsStartWasRemoved() throws {
        ok("--as", "b", "inbox")
        ok("--as", "a", "send", "b", "the question")
        ok("--as", "b", "send", "a", "the answer", "-r", "1")
        ok("--as", "a", "send", "b", "thanks", "-r", "2")
        let db = try connect()
        try db.run("update msgs set read = 5 where id = 1")
        db.close()
        ok("gc", "--days", "1")
        let out = ok("--as", "a", "thread", "3")
        XCTAssert(out.contains("the answer"))
        XCTAssert(out.contains("thanks"))
    }

    func testGcKeepsMailThatWasOpenedBeforeTimesWereKept() throws {
        ok("--as", "b", "inbox")
        ok("--as", "a", "send", "b", "opened long ago, sent now")
        var db = try connect()
        try db.run("update msgs set read = 1")       // opened, nobody knows when
        db.close()
        XCTAssert(ok("gc", "--days", "30").contains("0 messages removed"))
        db = try connect()
        try db.run("update msgs set ts = 1000")
        db.close()
        XCTAssert(ok("gc", "--days", "30").contains("1 messages removed"))
    }

    func testFindTakesANameWithUnderscores() {
        ok("--as", "b", "inbox")
        ok("--as", "a", "send", "b", "the snake_case_name thing")
        for words in ["snake_case_name", "case_name", "snake-case", "SNAKE"] { XCTAssert(ok("--as", "a", "find", words).contains("snake_case_name"), words) }
        XCTAssert(ok("--as", "a", "find", "snake_camel").contains("nothing found"))
    }

    func testCatGivesBackBytesThatAreNotText() {
        let data = Array(Array(repeating: Array(0...255).map { UInt8($0) }, count: 3).joined())
        let path = dir + "/raw.bin"
        try! Data(data).write(to: URL(fileURLWithPath: path))
        let key = String(ok("put", path).split(separator: "\n")[0].split(separator: " ")[0])
        XCTAssertEqual(runPost(["cat", key]).out, data)
    }

    func testAMissingFileIsSaidInOneLine() {
        ok("--as", "b", "inbox")
        for argv in [["put", "/no/such/file"], ["--as", "a", "send", "b", "subject", "-f", "/no/such/file"]] {
            let got = runPost(argv)
            XCTAssertEqual(got.code, 1)
            XCTAssertEqual(got.out, [])
            XCTAssertEqual(got.err.filter { $0 == "\n" }.count, 1, got.err)
            XCTAssert(got.err.contains("/no/such/file"))
        }
    }

    func testBodiesMoveOutOfTheOldTableLayout() throws {
        ok("--as", "b", "inbox")
        var db = try connect()
        try db.script("drop table blobs; create table blobs(h blob primary key, d integer, n integer not null, z blob not null) without rowid;")
        db.close()
        ok("--as", "a", "send", "b", "with a body", String(repeating: "kept through the move ", count: 40))
        db = try connect()
        try db.script("alter table blobs rename to t; create table blobs(h blob primary key, d integer, n integer not null, z blob not null) without rowid; insert into blobs select * from t; drop table t;")
        db.close()
        XCTAssert(ok("--as", "b", "get", "1").contains("kept through the move"))
        db = try connect()
        XCTAssertFalse(try tableSql(db, "blobs").contains("without rowid"))
        XCTAssertEqual(try count(db, "select count(*) from blobs"), 1)
        db.close()
    }

    func testTheOwnerMarksReadAndAnswersFromThePage() throws {
        ok("--as", "robert", "inbox")       // the owner's inbox is there, in no project
        ok("--as", "movies/lead", "send", "robert", "Which of the two?", "A or B", "-k", "quick")
        ok("--as", "movies/lead", "send", "movies/review", "not for the owner", "--new")
        let db = try connect()
        let me = try ownerId(db)
        let ids = try db.run("select id from msgs order by id").map { $0[0].int }
        let first = ids[0], other = ids[1]
        XCTAssertFalse(try markRead(db, other), "only mail to the owner")
        XCTAssertEqual(try db.one("select read from msgs where id = ?", [.int(Int64(other))])![0].int, 0)
        XCTAssertTrue(try markRead(db, first))
        XCTAssertFalse(try markRead(db, first), "once")
        let new = try answer(db, first, "Take B\nA costs twice as much.")
        let row = try db.one("select src, dst, re, subj from msgs where id = ?", [.int(Int64(new))])!
        let lead = try db.one("select id from agents where name = 'lead'")![0].int
        XCTAssertEqual(row, [.int(Int64(me)), .int(Int64(lead)), .int(Int64(first)), .text("Take B")])
        XCTAssert(ok("--as", "movies/lead", "get", String(new)).contains("A costs twice"))
        let short = try answer(db, new, "ok")             // the owner's own message: the answer goes to the other side
        XCTAssertEqual(try db.one("select dst, h from msgs where id = ?", [.int(Int64(short))])!, [.int(Int64(lead)), .null])
        for bad in ["", "   ", String(repeating: "x", count: 8001)] { XCTAssertThrowsError(try answer(db, first, bad)) { XCTAssert($0 is Fail) } }
        XCTAssertThrowsError(try answer(db, 9999, "hello")) { XCTAssert($0 is Fail) }
        db.close()
    }

    func testThePageTakesOnlyJsonFromThisMachine() {
        ok("--as", "robert", "inbox")
        ok("--as", "movies/lead", "send", "robert", "For you")
        withPage { port in
            let here = "127.0.0.1:\(port)", json = "application/json"
            XCTAssertEqual(status(port, "POST", "/api/read", host: "evil.example", kind: json, body: #"{"id":1}"#), 403)
            XCTAssertEqual(status(port, "POST", "/api/read", host: here, kind: "text/plain", body: #"{"id":1}"#), 415, "a form on another page can send this kind")
            XCTAssertEqual(status(port, "POST", "/api/read", host: here, kind: json, body: "{}"), 400)
            XCTAssertEqual(status(port, "POST", "/api/elsewhere", host: here, kind: json, body: #"{"id":1}"#), 404)
            XCTAssertEqual(status(port, "POST", "/api/answer", host: here, kind: json, body: #"{"id":1,"text":""}"#), 400)
            XCTAssertEqual(status(port, "POST", "/api/read", host: here, kind: json, body: #"{"id":1}"#), 200)
            XCTAssertEqual(ok("--as", "robert", "inbox").trimmingCharacters(in: .whitespacesAndNewlines), "nothing new")
            XCTAssertEqual(status(port, "POST", "/api/answer", host: here, kind: json, body: #"{"id":1,"text":"Thanks"}"#), 201)
        }
        XCTAssert(ok("--as", "movies/lead", "inbox").contains("Thanks"))
    }

    func testTrainMakesMailSmallerAndKeepsItReadable() throws {
        ok("--as", "review", "inbox")
        let bodies = (0..<40).map { "Review of commit \($0) on lane-input: no finding in Sources/SwiftMultiplatform/ui/ui/node/LayoutNode.swift, checked setModifier and diffSlots, case \($0 * 7)" }
        for b in bodies { ok("--as", "builder", "send", "review", "review", b) }
        var db = try connect()
        let before = try stats(db).stored
        db.close()
        XCTAssert(ok("train").contains("dictionary 2"))
        db = try connect()
        XCTAssertLessThan(try stats(db).stored, before)
        XCTAssertEqual(try count(db, "select count(*) from dicts"), 1, "the old dictionary is gone when nothing uses it")
        db.close()
        XCTAssert(ok("--as", "review", "get", "18").contains(bodies[17]))
    }

    func testThePageReadsWithoutMarking() throws {
        ok("--as", "review", "inbox")
        ok("--as", "builder", "send", "review", "subject", "body")
        let db = try connect()
        let s = try state(db, 0, "")
        XCTAssertEqual((s["stats"] as? J)?["unread"] as? Int, 1)
        let messages = s["messages"] as! [J], agents = s["agents"] as! [J]
        XCTAssertEqual(messages[0]["from"] as? String, "builder")
        XCTAssertEqual(agents.filter { $0["name"] as? String == "review" }.map { $0["unread"] as? Int }, [1])
        XCTAssertEqual((try state(db, 999, "")["messages"] as! [J]).count, 0)
    }

    func testTheSameNameIsAnotherInboxInEachProject() {
        ok("--as", "review", "--project", "movies", "inbox")
        ok("--as", "review", "--project", "tile", "inbox")
        ok("--as", "code", "--project", "movies", "send", "review", "for the movies review")
        ok("--as", "tile/code", "send", "review", "for the tile review")
        let movies = ok("--as", "movies/review", "inbox"), tile = ok("--as", "review", "--project", "tile", "inbox")
        XCTAssert(movies.contains("code>review"))
        XCTAssert(movies.contains("for the movies review"))
        XCTAssertFalse(movies.contains("tile"))
        XCTAssert(tile.contains("for the tile review"))
        XCTAssertFalse(tile.contains("movies"))
    }

    func testABranchHasInboxesOfItsOwn() {
        ok("--as", "test", "--project", "movies", "--branch", "lane-tv", "inbox")
        ok("--as", "movies/test@feature/player", "inbox")
        // Left out, the branch is the sender's own.
        XCTAssertEqual(ok("--as", "movies/code@lane-tv", "send", "test", "ready on tv"), "sent #1 to test@lane-tv\n")
        XCTAssertEqual(ok("--as", "movies/code@feature/player", "send", "test", "ready on player"), "sent #2 to test@feature/player\n")
        XCTAssert(ok("--as", "movies/test@lane-tv", "inbox").contains("ready on tv"))
        XCTAssertFalse(ok("--as", "movies/test@lane-tv", "inbox").contains("ready on player"))
        // From no branch, two inboxes are called test: it must be said which.
        let got = runPost(["--as", "movies/plan", "send", "test", "which one"])
        XCTAssertEqual(got.code, 1)
        XCTAssert(got.err.contains("movies/test@feature/player, movies/test@lane-tv"))
        ok("--as", "movies/plan", "send", "test@lane-tv", "this one")
    }

    func testAnotherProjectAndTheOwnerAreReachedByAddress() {
        ok("--as", "robert", "inbox")                              // in no project
        ok("--as", "tile/review", "inbox")
        XCTAssertEqual(ok("--as", "movies/code", "send", "robert", "for the owner"), "sent #1 to general/robert\n")
        XCTAssertEqual(ok("--as", "movies/code", "send", "tile/review", "across projects"), "sent #2 to tile/review\n")
        XCTAssert(ok("--as", "robert", "inbox").contains("movies/code>robert"))
        XCTAssert(ok("--as", "tile/review", "inbox").contains("movies/code>review"))
        XCTAssert(runPost(["--as", "movies/code", "send", "nobody", "x"]).err.contains("nobody is called nobody in movies"))
    }

    func testWhoAndFindStayInTheProject() {
        ok("--as", "robert", "inbox")
        ok("--as", "movies/review", "inbox")
        ok("--as", "tile/review", "inbox")
        ok("--as", "movies/code", "send", "review", "hairline in movies")
        ok("--as", "tile/code", "send", "review", "hairline in tile")
        let who = ok("--project", "movies", "who")
        XCTAssert(who.contains("review "))
        XCTAssert(who.contains("general/robert"))
        XCTAssertFalse(who.contains("tile"))
        XCTAssert(ok("--project", "movies", "who", "-a").contains("tile/review"))
        let found = ok("--project", "movies", "find", "hairline")
        XCTAssert(found.contains("hairline in movies"))
        XCTAssertFalse(found.contains("hairline in tile"))
        XCTAssert(ok("--project", "movies", "find", "hairline", "-a").contains("hairline in tile"))
        XCTAssert(ok("find", "hairline").contains("hairline in tile"), "outside any project everything is seen")
    }

    func testAFileFromBeforeProjectsIsTakenOver() throws {
        let db = try Db(dbPath())
        try db.script("""
            create table agents(id integer primary key, name text not null unique, made integer not null, seen integer not null);
            insert into agents values (1, 'review', 1, 1), (2, 'builder', 1, 1);
            """)
        db.close()
        ok("--as", "builder", "send", "review", "still here")
        XCTAssert(ok("--as", "review", "inbox").contains("builder>review"))
        XCTAssertEqual(ok("who").split(separator: "\n").count, 2)
    }

    func testThePageShowsOneProject() throws {
        ok("--as", "movies/review", "inbox")
        ok("--as", "tile/review", "inbox")
        ok("--as", "movies/code@lane-tv", "send", "review", "in movies")
        ok("--as", "tile/code", "send", "review", "in tile")
        let db = try connect()
        let every = try state(db, 0, "")
        XCTAssertEqual((every["projects"] as! [J]).map { $0["name"] as? String }, ["movies", "tile"])
        XCTAssertEqual((every["messages"] as! [J]).count, 2)
        let one = try state(db, 0, "movies")
        let messages = one["messages"] as! [J]
        XCTAssertEqual(messages.map { $0["subject"] as? String }, ["in movies"])
        XCTAssertEqual(messages[0]["from"] as? String, "code@lane-tv")
        XCTAssertEqual((one["agents"] as! [J]).compactMap { $0["name"] as? String }.sorted(), ["code@lane-tv", "review"])
    }

    func testHereNamesTheRepositoryFromAnyFolderInIt() {
        let repo = dir + "/my repo"
        try! FileManager.default.createDirectory(atPath: repo + "/deep", withIntermediateDirectories: true)
        git(["init", "-q", "-b", "lane-x", repo])
        XCTAssert(ok("here", cwd: repo + "/deep").contains("--project my-repo --branch lane-x"))
    }

    // ---- roles

    private func rolesOnly() throws {}       // both programs have roles now
    private func plannerOnly() throws { if ProcessInfo.processInfo.environment["POST_ENGINE"] == "python" { throw XCTSkip("the planner is in the Swift program only") } }
    private func fails(_ argv: String..., cwd: String? = nil, saying: String, line: UInt = #line) {
        let got = runPost(argv, cwd: cwd)
        XCTAssertEqual(got.code, 1, line: line)
        XCTAssert(got.err.contains(saying), got.err, line: line)
    }

    func testARoleIsJoinedAndShown() throws {
        try rolesOnly()
        XCTAssert(ok("--as", "movies/tess", "join", "test", cwd: dir).hasPrefix("movies/tess holds the role test\n"))
        ok("--as", "movies/cody", "join", "code", cwd: dir)
        ok("--as", "movies/tess", "join", "review", cwd: dir)          // a second join replaces the first
        let who = ok("--project", "movies", "who")
        XCTAssert(who.contains("0 unread  role review"))
        XCTAssert(who.contains("0 unread  role code"))
        fails("--as", "movies/tess", "join", "not a role", saying: "not a role")
    }

    func testOnlyTheRightRoleSendsAReadyOrAResult() throws {
        try rolesOnly()
        let sha = "1f1a3c21aa"
        ok("--as", "movies/cody", "join", "code", cwd: dir)
        ok("--as", "movies/tess", "join", "test", cwd: dir)
        ok("--as", "movies/nobody", "inbox")
        fails("--as", "movies/tess", "send", "cody", "ready", "-k", "ready", "-c", sha, saying: "holds the role code, and this one holds test")
        fails("--as", "movies/nobody", "send", "cody", "ready", "-k", "ready", "-c", sha, saying: "join code")
        fails("--as", "movies/cody", "send", "tess", "ready", "-k", "ready", saying: "names its commit")
        fails("--as", "movies/cody", "send", "tess", "ready", "-k", "ready", "-c", "main!", saying: "7 to 40 hex digits")
        fails("--as", "movies/cody", "send", "tess", "tests pass", "-k", "result", "-c", sha, "-o", "pass", saying: "marking its own work")
        fails("--as", "movies/nobody", "send", "cody", "pass", "-k", "result", "-c", sha, "-o", "pass", saying: "holds a role")
        fails("--as", "movies/tess", "send", "cody", "pass", "-k", "result", "-c", sha, saying: "says how it went")
        fails("--as", "movies/tess", "send", "cody", "pass", "-k", "result", "-c", sha, "-o", "waive", saying: "only the owner")
        fails("--as", "movies/tess", "send", "cody", "pass", "-k", "result", "-c", sha, "-o", "pass", "--role", "review", saying: "only the owner")
        fails("--as", "movies/tess", "send", "cody", "a note", "-c", sha, saying: "go with -k ready or -k result")
        XCTAssertEqual(ok("find", "ready"), "nothing found\n", "a refused message is not kept")
        ok("--as", "movies/cody", "send", "tess", "READY: the player", "-k", "ready", "-c", sha)
        XCTAssert(ok("--as", "movies/tess", "inbox").contains("cody>tess ready"))
        ok("--as", "movies/tess", "send", "cody", "PASS: 41 tests", "-k", "result", "-c", sha, "-o", "pass", "-r", "1")
        XCTAssert(ok("--as", "movies/cody", "inbox").contains("tess>cody result re#1"))
    }

    func testStatusFollowsACommitThroughItsRoles() throws {
        try rolesOnly()
        let one = "1f1a3c21aa", two = "2b2b2b2b2b2b"
        for (name, role) in [("cody", "code"), ("tess", "test"), ("rhea", "review"), ("pia", "performance")] { ok("--as", "movies/" + name, "join", role, cwd: dir) }
        fails("--project", "movies", "status", cwd: dir, saying: "no commit has been sent as ready yet")
        ok("--as", "movies/cody", "send", "tess", "READY one", "-k", "ready", "-c", one)
        var got = runPost(["--project", "movies", "status"], cwd: dir)
        var text = String(decoding: got.out, as: UTF8.self)
        XCTAssertEqual(got.code, 1)
        XCTAssert(text.contains("commit 1f1a3c21aa  ready #1 by cody"), text)
        XCTAssert(text.contains("test    waiting  on tess"), text)
        XCTAssert(text.contains("review  waiting  on rhea"), text)
        XCTAssert(text.contains("not yet: test, review"), text)
        ok("--as", "movies/tess", "send", "cody", "FAIL: one test", "-k", "result", "-c", one, "-o", "fail")
        ok("--as", "movies/rhea", "send", "cody", "No finding", "-k", "result", "-c", "1f1a3c21aaffee", "-o", "pass")     // the same commit, named longer
        ok("--as", "movies/pia", "send", "cody", "3% slower on the tablet", "-k", "result", "-c", one, "-o", "info")
        text = String(decoding: runPost(["--project", "movies", "status", one], cwd: dir).out, as: UTF8.self)
        XCTAssert(text.contains("test         failed   #2 by tess"), text)
        XCTAssert(text.contains("review       passed   #3 by rhea"), text)
        XCTAssert(text.contains("performance  reported #4 by pia"), text)
        XCTAssert(text.contains("(not required)"), text)
        XCTAssert(text.contains("not yet: test"), text)
        ok("--as", "movies/tess", "send", "cody", "PASS after the fix to the test data", "-k", "result", "-c", one, "-o", "pass")
        got = runPost(["--project", "movies", "status", one], cwd: dir)
        XCTAssertEqual(got.code, 0)
        XCTAssert(String(decoding: got.out, as: UTF8.self).contains("every required role has passed this commit"))
        // A new commit: what was said about the old one says nothing about it.
        ok("--as", "movies/cody", "send", "tess", "READY two", "-k", "ready", "-c", two)
        got = runPost(["--project", "movies", "status"], cwd: dir)
        text = String(decoding: got.out, as: UTF8.self)
        XCTAssertEqual(got.code, 1)
        XCTAssert(text.contains("commit 2b2b2b2b2b2b"), text)
        XCTAssert(text.contains("test    stale    its last result is for 1f1a3c21aa, another commit"), text)
        // The owner may stand in for a role on one commit.
        ok("--as", "robert", "send", "movies/cody", "One line, no test needed", "-k", "result", "-c", two, "-o", "waive", "--role", "test")
        ok("--as", "movies/rhea", "send", "cody", "No finding", "-k", "result", "-c", two, "-o", "pass")
        got = runPost(["--project", "movies", "status", two], cwd: dir)
        XCTAssertEqual(got.code, 0, String(decoding: got.out, as: UTF8.self))
        XCTAssert(String(decoding: got.out, as: UTF8.self).contains("test    waived"))
        // Another project sees none of it.
        fails("--project", "tile", "status", cwd: dir, saying: "no commit has been sent as ready yet")
    }

    func testPathPatterns() {
        XCTAssert(fits("Sources/a/b.swift", "Sources/**"))
        XCTAssert(fits("Sources/b.swift", "Sources/**/*.swift"))
        XCTAssert(fits("Sources/x/y/b.swift", "Sources/**/*.swift"))
        XCTAssertFalse(fits("Tests/b.swift", "Sources/**"))
        XCTAssertFalse(fits("SourcesExtra/b.swift", "Sources/**"))
        XCTAssert(fits("README.md", "*.md"))
        XCTAssertFalse(fits("docs/README.md", "*.md"))
        XCTAssert(fits("a+b (1).txt", "a+b (?).txt"))
    }

    func testTheHookRefusesFilesOutsideTheRole() throws {
        try rolesOnly()
        let repo = dir + "/repo"
        try FileManager.default.createDirectory(atPath: repo + "/Sources", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: repo + "/Tests", withIntermediateDirectories: true)
        let g = ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        git(g + ["init", "-q"])
        XCTAssert(ok("roles", "--init", cwd: repo).contains("post-roles.json"))
        fails("roles", "--init", cwd: repo, saying: "there is one already")
        XCTAssert(ok("--as", "movies/cody", "join", "code", cwd: repo).contains("it may change: Sources/**"))
        XCTAssert(ok("--as", "movies/rhea", "join", "review", cwd: repo).contains("it changes no files"))
        let roles = ok("--project", "movies", "roles", cwd: repo)
        XCTAssert(roles.contains("required: test, review"), roles)
        XCTAssert(roles.contains("limits: builds 1, freeDiskGB 60, sessions 4"), roles)
        XCTAssert(roles.contains("code: may change Sources/**; held by cody"), roles)
        XCTAssert(roles.contains("test: may change Tests/**, Fixtures/**; held by nobody"), roles)
        _ = write("repo/Sources/a.swift", "let a = 1\n")
        _ = write("repo/Tests/a.swift", "let t = 1\n")
        git(g + ["add", "Sources/a.swift"])
        XCTAssertEqual(runPost(["--as", "movies/cody", "check-commit"], cwd: repo).code, 0)
        git(g + ["add", "Tests/a.swift"])
        var got = runPost(["--as", "movies/cody", "check-commit"], cwd: repo)
        XCTAssertEqual(got.code, 1)
        XCTAssert(got.err.contains("the role code may not change: Tests/a.swift"), got.err)
        XCTAssertFalse(got.err.contains("Sources/a.swift,"), got.err)
        got = runPost(["--as", "movies/rhea", "check-commit"], cwd: repo)
        XCTAssertEqual(got.code, 1)
        XCTAssert(got.err.contains("it changes no files"), got.err)
        XCTAssertEqual(runPost(["check-commit"], cwd: repo).code, 0, "a person, with no name set, is not asked")
        XCTAssertEqual(runPost(["--as", "movies/stranger", "check-commit"], cwd: repo).code, 0, "nor a session without a role")
        XCTAssertEqual(runPost(["check-commit", "--role", "test"], cwd: repo).code, 1)
        fails("check-commit", "--role", "pilot", cwd: repo, saying: "no role called pilot")
        // And through git itself.
        XCTAssert(ok("roles", "--hook", cwd: repo).contains("pre-commit"))
        fails("roles", "--hook", cwd: repo, saying: "there is a pre-commit hook already")
        func commit(_ id: String) -> Int32 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["git"] + g + ["commit", "-q", "-m", "try"]
            p.environment = ProcessInfo.processInfo.environment.merging(["POST_ID": id]) { _, new in new }
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try! p.run(); p.waitUntilExit()
            return p.terminationStatus
        }
        if Self.program.hasSuffix("/post") {
            XCTAssertNotEqual(commit("movies/cody"), 0, "the hook refuses the test file")
            git(g + ["reset", "-q", "Tests/a.swift"])
            XCTAssertEqual(commit("movies/cody"), 0)
        }
    }

    func testThePageShowsCommitsAndCleanupForgetsThem() throws {
        try rolesOnly()
        ok("--as", "movies/cody", "join", "code", cwd: dir)
        ok("--as", "movies/tess", "join", "test", cwd: dir)
        ok("--as", "movies/cody", "send", "tess", "READY", "-k", "ready", "-c", "1f1a3c21aa")
        ok("--as", "movies/tess", "send", "cody", "PASS", "-k", "result", "-c", "1f1a3c21aa", "-o", "pass")
        var db = try connect()
        let commits = try state(db, 0, "movies")["commits"] as! [J]
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(commits[0]["sha"] as? String, "1f1a3c21aa")
        XCTAssertEqual(commits[0]["from"] as? String, "cody")
        let roles = commits[0]["roles"] as! [J]
        XCTAssertEqual(roles.map { $0["role"] as? String }, ["test", "review"])
        XCTAssertEqual(roles.map { $0["state"] as? String }, ["passed", "waiting"])
        XCTAssertEqual((try state(db, 0, "tile")["commits"] as! [J]).count, 0)
        try db.run("update msgs set read = 5")
        db.close()
        ok("gc", "--days", "1")
        db = try connect()
        XCTAssertEqual(try count(db, "select count(*) from marks"), 0)
        XCTAssertEqual((try state(db, 0, "")["commits"] as! [J]).count, 0)
        db.close()
    }

    // ---- the planner

    private func planRepo(_ limits: String, protected: String = "[]") throws -> String {
        let repo = dir + "/plan"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        git(["-C", repo, "init", "-q", "-b", "main"])
        _ = write("plan/post-roles.json", """
            {"required": ["test"], "limits": \(limits), "protected": \(protected), "rules": ["never push"],
             "roles": {"plan": {"write": []}, "code": {"write": ["Sources/**"]}, "test": {"write": ["Tests/**"]}, "review": {"write": []}}}
            """)
        for (name, role) in [("pat", "plan"), ("cody", "code"), ("cora", "code"), ("tess", "test"), ("rhea", "review")] { ok("--as", "movies/" + name, "join", role, cwd: repo) }
        return repo
    }

    func testATaskGoesFromThePlannerToDone() throws {
        try plannerOnly()
        let repo = try planRepo(#"{"freeDiskGB": 60, "sessions": 2, "builds": 1}"#)
        setenv("POST_FREE_GB", "100", 1); defer { unsetenv("POST_FREE_GB") }
        fails("--as", "movies/cody", "task", "tess", "write tests", cwd: repo, saying: "holds the role plan")
        fails("--as", "movies/pat", "task", "pat", "do it", cwd: repo, saying: "goes to another session")
        fails("--as", "movies/pat", "task", "cody", "the player", cwd: repo, saying: "names the files it may touch")
        ok("--as", "movies/stray", "inbox")
        fails("--as", "movies/pat", "task", "stray", "the player", cwd: repo, saying: "holds no role yet")
        XCTAssertEqual(ok("--as", "movies/pat", "task", "cody", "the player", "make it start", "--files", "Sources/Player/**", "--disk", "5", "--build", cwd: repo), "sent task #1 to cody\n")
        XCTAssert(ok("--as", "movies/pat", "plan", cwd: repo).contains("#1 cody (code)  sent  the player"))
        let body = ok("--as", "movies/cody", "get", "1")
        XCTAssert(body.contains("make it start"), body)
        XCTAssert(body.contains("files you may change: Sources/Player/**"), body)
        XCTAssert(body.contains("disk budget: 5 GB"), body)
        XCTAssert(body.contains("rule: never push"), body)
        XCTAssert(body.contains("-k ready -c COMMIT -t 1"), body)
        XCTAssert(ok("--as", "movies/pat", "plan", cwd: repo).contains("taken"))
        let sha = "1f1a3c21aa"
        fails("--as", "movies/cora", "send", "tess", "READY", "-k", "ready", "-c", sha, "-t", "1", cwd: dir, saying: "task #1 is cody's")
        fails("--as", "movies/cody", "send", "tess", "note", "-t", "1", cwd: dir, saying: "goes with -k ready")
        ok("--as", "movies/cody", "send", "tess", "READY", "-k", "ready", "-c", sha, "-t", "1", cwd: dir)
        XCTAssert(ok("--as", "movies/pat", "plan", cwd: repo).contains("1f1a3c21aa waits on test"))
        ok("--as", "movies/tess", "send", "cody", "FAIL", "-k", "result", "-c", sha, "-o", "fail", cwd: dir)
        XCTAssert(ok("--as", "movies/pat", "plan", cwd: repo).contains("failed for test; waits on cody"))
        fails("--as", "movies/pat", "done", "1", cwd: repo, saying: "has not passed: test failed")
        ok("--as", "movies/tess", "send", "cody", "PASS", "-k", "result", "-c", sha, "-o", "pass", cwd: dir)
        XCTAssert(ok("--as", "movies/pat", "plan", cwd: repo).contains("passed; waits on cody to clean up"))
        fails("--as", "movies/pat", "done", "1", cwd: repo, saying: "has not said it cleaned up")
        fails("--as", "movies/tess", "done", "1", "--freed", "2", cwd: repo, saying: "closed by pat")
        fails("--as", "movies/cody", "done", "1", cwd: repo, saying: "how much room")
        ok("--as", "movies/cody", "done", "1", "--freed", "4.5", cwd: repo)
        XCTAssert(ok("--as", "movies/pat", "inbox").contains("cleaned up after #1: freed 4.5 GB"))
        XCTAssert(ok("--as", "movies/pat", "plan", cwd: repo).contains("waits on pat to close it"))
        XCTAssertEqual(ok("--as", "movies/pat", "done", "1", cwd: repo), "task #1 is done\n")
        let plan = ok("--as", "movies/pat", "plan", cwd: repo)
        XCTAssert(plan.contains("no task is in flight"), plan)
        XCTAssert(plan.contains("1 done, 0 dropped; freed 4.5 GB in all"), plan)
        fails("--as", "movies/pat", "done", "1", cwd: repo, saying: "done already")
        let db = try connect()
        XCTAssertEqual((try state(db, 0, "movies")["plan"] as! [J]).count, 0)
        db.close()
    }

    func testThePlannerKeepsTheLimits() throws {
        try plannerOnly()
        let repo = try planRepo(#"{"freeDiskGB": 60, "sessions": 2, "builds": 1}"#)
        setenv("POST_FREE_GB", "50", 1); defer { unsetenv("POST_FREE_GB") }
        fails("--as", "movies/pat", "task", "cody", "a", "--files", "Sources/A/**", cwd: repo, saying: "50 GB free, under the floor of 60 GB")
        XCTAssert(ok("--as", "movies/pat", "plan", cwd: repo).contains("a new task may not start: the disk is under its floor"))
        setenv("POST_FREE_GB", "64", 1)
        fails("--as", "movies/pat", "task", "cody", "a", "--files", "Sources/A/**", "--disk", "5", cwd: repo, saying: "would take it under the floor")
        ok("--as", "movies/pat", "task", "cody", "a", "--files", "Sources/A/**", "--disk", "2", "--build", "--device", "pixel3", cwd: repo)
        fails("--as", "movies/pat", "task", "cody", "more", "--files", "Sources/B/**", cwd: repo, saying: "cody still has task #1")
        fails("--as", "movies/pat", "task", "cora", "b", "--files", "Sources/**", cwd: repo, saying: "two tasks never change the same files at once")
        fails("--as", "movies/pat", "task", "cora", "b", "--files", "Sources/A/x.swift", cwd: repo, saying: "is in the files of task #1")
        fails("--as", "movies/pat", "task", "cora", "b", "--files", "Sources/B/**", "--build", cwd: repo, saying: "tasks that build are in flight")
        fails("--as", "movies/pat", "task", "tess", "t", "--files", "Tests/**", "--device", "pixel3", cwd: repo, saying: "the device pixel3 is in use by task #1")
        ok("--as", "movies/pat", "task", "cora", "b", "--files", "Sources/B/**", cwd: repo)
        fails("--as", "movies/pat", "task", "rhea", "read it", cwd: repo, saying: "2 sessions have a task, and the limit is 2")
        XCTAssert(ok("--as", "movies/pat", "plan", cwd: repo).contains("2 of 2 sessions with a task; 1 of 1 builds"))
        XCTAssertEqual(ok("--as", "movies/pat", "done", "2", "--drop", cwd: repo), "task #2 is dropped\n")
        ok("--as", "movies/pat", "task", "rhea", "read it", cwd: repo)            // a role that changes nothing needs no files
        // A task in flight outlives the cleanup, however old its message is.
        var db = try connect()
        try db.run("update msgs set read = 5")
        db.close()
        ok("gc", "--days", "1")
        db = try connect()
        XCTAssertEqual(try count(db, "select count(*) from tasks"), 2)
        XCTAssertEqual((try state(db, 0, "movies")["plan"] as! [J]).map { $0["to"] as? String }, ["cody", "rhea"])
        db.close()
        // No board there: the task is sent all the same.
        setenv("POST_BOARD", "http://127.0.0.1:\(freePort())", 1); defer { unsetenv("POST_BOARD") }
        ok("--as", "movies/pat", "done", "1", "--drop", cwd: repo)
        let sent = ok("--as", "movies/pat", "task", "cody", "c", "--files", "Sources/C/**", "--board", "MOV", cwd: repo)
        XCTAssert(sent.contains("sent task #") && sent.contains("the board did not take it"), sent)
    }

    func testAProtectedBranchTakesOnlyACommitThatPassed() throws {
        try rolesOnly()
        let repo = try planRepo("{}", protected: #"["main"]"#)
        let g = ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "core.hooksPath=.git/hooks"]
        func gitAs(_ id: String?, _ argv: [String], input: String? = nil) -> Int32 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["git"] + g + argv
            var env = ProcessInfo.processInfo.environment
            env["POST_ID"] = id
            p.environment = env
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try! p.run(); p.waitUntilExit()
            return p.terminationStatus
        }
        func head(_ name: String) -> String {
            let (p, out, _) = start("/usr/bin/env", ["git", "-C", repo, "rev-parse", name])
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            p.waitUntilExit()
            return text
        }
        try FileManager.default.createDirectory(atPath: repo + "/Sources", withIntermediateDirectories: true)
        _ = write("plan/Sources/a.swift", "let a = 1\n")
        XCTAssertEqual(gitAs(nil, ["add", "."]), 0)
        XCTAssertEqual(gitAs(nil, ["commit", "-q", "-m", "first"]), 0)
        let hooks = ok("roles", "--hook", cwd: repo)
        for name in ["pre-commit", "pre-merge-commit", "pre-push", "reference-transaction"] { XCTAssert(hooks.contains("hooks/" + name), hooks) }
        guard Self.program.hasSuffix("/post") else { return }
        // On the protected branch a session does not commit; a person does.
        _ = write("plan/Sources/a.swift", "let a = 2\n")
        XCTAssertEqual(gitAs(nil, ["add", "."]), 0)
        XCTAssertNotEqual(gitAs("movies/cody", ["commit", "-q", "-m", "on main"]), 0)
        var got = runPost(["--as", "movies/cody", "check-commit"], cwd: repo)
        XCTAssert(got.err.contains("the branch main is protected"), got.err)
        // On a branch of its own it does, and main moves there only when the commit has passed.
        XCTAssertEqual(gitAs("movies/cody", ["checkout", "-q", "-b", "work"]), 0)
        XCTAssertEqual(gitAs("movies/cody", ["commit", "-q", "-m", "on work"]), 0)
        let sha = head("work"), first = head("main")
        XCTAssertNotEqual(gitAs("movies/cody", ["branch", "-f", "main", "work"]), 0, "not passed yet")
        XCTAssertEqual(head("main"), first)
        ok("--as", "movies/cody", "send", "tess", "READY", "-k", "ready", "-c", sha, cwd: repo)
        ok("--as", "movies/tess", "send", "cody", "FAIL", "-k", "result", "-c", sha, "-o", "fail", cwd: repo)
        XCTAssertNotEqual(gitAs("movies/pat", ["branch", "-f", "main", "work"]), 0, "failed")
        got = runPost(["--as", "movies/pat", "check-branch", "pre-push", "origin", "url"], cwd: repo)
        XCTAssertEqual(got.code, 0, "nothing is pushed: nothing to refuse")
        ok("--as", "movies/tess", "send", "cody", "PASS", "-k", "result", "-c", sha, "-o", "pass", cwd: repo)
        XCTAssertNotEqual(gitAs("movies/pat", ["branch", "-D", "main"]), 0, "nor is it deleted")
        XCTAssertEqual(gitAs("movies/pat", ["branch", "-f", "main", "work"]), 0, "passed")
        XCTAssertEqual(head("main"), sha)
        XCTAssertEqual(gitAs("movies/cody", ["branch", "-f", "side", first]), 0, "another branch is nobody's business")
        XCTAssertEqual(gitAs(nil, ["branch", "-f", "main", first]), 0, "a person is not asked")
        fails("check-branch", "post-commit", "--role", "code", cwd: repo, saying: "asked by a git hook")
    }
}

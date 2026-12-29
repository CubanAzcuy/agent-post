"""Run with: python3 -m unittest -v test_post

That tests the Python program (post.py). To test the Swift one, name it:

    POST_BIN=swift/.build/release/post python3 -m unittest test_post

Every command then goes to that program, and the checks that look into the file still read it with the Python code,
so the run also shows that the two keep the same file.
"""
import contextlib
import importlib.machinery
import importlib.util
import io
import os
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.realpath(__file__))
loader = importlib.machinery.SourceFileLoader("post", os.path.join(HERE, "post.py"))
BIN = os.environ.get("POST_BIN")
BIN = os.path.abspath(BIN) if BIN else None
PROGRAM = [BIN] if BIN else [sys.executable, os.path.join(HERE, "post.py")]
spec = importlib.util.spec_from_loader("post", loader)
post = importlib.util.module_from_spec(spec)
loader.exec_module(post)


class PostTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        os.environ["POST_DB"] = os.path.join(self.dir.name, "post.db")
        for name in ("POST_ID", "POST_PROJECT", "POST_BRANCH"):
            os.environ.pop(name, None)

    def tearDown(self):
        self.dir.cleanup()

    def run_post(self, *argv, stdin=None):
        if BIN:
            got = subprocess.run([BIN] + list(argv), capture_output=True, input=stdin)
            return got.returncode, got.stdout.decode(errors="replace"), got.stderr.decode(errors="replace")
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = post.main(list(argv))
        return code, out.getvalue(), err.getvalue()

    def ok(self, *argv):
        code, out, err = self.run_post(*argv)
        self.assertEqual(code, 0, err)
        return out

    def test_a_message_arrives_and_is_read_once(self):
        self.ok("--as", "review", "inbox")                       # makes the inbox
        out = self.ok("send", "review", "QUICK: look at b06194bd", "three lines in MovableContent.swift", "--as", "builder", "-k", "quick")
        self.assertEqual(out, "sent #1 to review\n")
        inbox = self.ok("--as", "review", "inbox")
        self.assertIn("*#1 builder>review quick", inbox)
        self.assertIn("| QUICK: look at b06194bd", inbox)
        self.assertNotIn("three lines", inbox, "an inbox shows headers only")
        self.assertIn("three lines in MovableContent.swift", self.ok("--as", "review", "get", "1"))
        self.assertEqual(self.ok("--as", "review", "inbox"), "nothing new\n")
        self.assertIn(" #1 ", self.ok("--as", "review", "inbox", "--all"))

    def test_options_come_anywhere_and_a_body_may_start_with_a_dash(self):
        self.ok("--as", "review", "inbox")
        self.ok("send", "review", "subject", "-k", "deep", "the body", "--as", "builder")
        self.ok("--as", "builder", "send", "-k", "quick", "review", "second", "--", "- a list item")
        self.assertIn("deep", self.ok("inbox", "--as", "review"))
        self.assertIn("- a list item", self.ok("get", "2", "--as", "review"))

    def test_peek_and_another_reader_leave_it_unread(self):
        self.ok("--as", "review", "inbox")
        self.ok("--as", "builder", "send", "review", "subject", "body")
        self.ok("--as", "review", "get", "1", "--peek")
        self.ok("--as", "builder", "get", "1")
        self.assertIn("*#1", self.ok("--as", "review", "inbox"))

    def test_nobody_by_that_name(self):
        code, _, err = self.run_post("--as", "builder", "send", "nobody", "subject")
        self.assertEqual(code, 1)
        self.assertIn("nobody is called nobody", err)
        self.ok("--as", "builder", "send", "nobody", "subject", "--new")

    def test_who_you_are_is_needed(self):
        code, _, err = self.run_post("inbox")
        self.assertEqual(code, 1)
        self.assertIn("say who you are", err)

    def test_the_same_body_is_kept_once(self):
        for name in ("a", "b", "c"):
            self.ok("--as", name, "inbox")
        body = "the same long log line\n" * 200
        for name in ("a", "b", "c"):
            self.ok("--as", "sender", "send", name, "log", body)
        db = post.connect()
        self.assertEqual(db.execute("select count(*) from blobs").fetchone()[0], 1)
        s = post.stats(db)
        self.assertEqual(s["sent"], 3 * len(body))
        self.assertEqual(s["raw"], len(body))
        self.assertLess(s["stored"], len(body) // 20)

    def test_bodies_come_back_as_they_were(self):
        db = post.connect()
        for data in (b"x", b"short text", bytes(range(256)) * 40, ("By reading only. No finding. " * 30).encode(), os.urandom(3000)):
            self.assertEqual(post.get_blob(db, post.put_blob(db, data)), data)

    def test_a_short_message_is_smaller_with_the_dictionary(self):
        text = b"QUICK: please look over the commit. By reading only. Nothing built or run. No finding."
        db = post.connect()
        d, z = post.encode(db, text)
        self.assertEqual(d, 1)
        self.assertLess(len(z), len(post.deflate(text)))
        self.assertLess(len(z), len(text) // 2)

    def test_put_cat_and_lines(self):
        path = os.path.join(self.dir.name, "numbers.txt")
        with open(path, "w") as f:
            f.write("\n".join("line %d" % i for i in range(1, 51)))
        key = self.ok("put", path).strip()
        self.assertTrue(key.startswith("blob:"))
        self.assertEqual(self.ok("cat", key + "#3-4"), "line 3\nline 4")
        self.assertEqual(self.ok("cat", key[:13], "-l", "50"), "line 50")
        code, _, err = self.run_post("cat", "blob:ffff")
        self.assertEqual(code, 1)

    def test_a_git_key_reads_lines_from_a_commit(self):
        repo = os.path.join(self.dir.name, "repo")
        os.mkdir(repo)
        git = ["git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        subprocess.run(git + ["init", "-q"], check=True)
        with open(os.path.join(repo, "a.txt"), "w") as f:
            f.write("one\ntwo\nthree\n")
        subprocess.run(git + ["add", "a.txt"], check=True)
        subprocess.run(git + ["commit", "-q", "-m", "first"], check=True)
        self.assertEqual(self.ok("cat", "git:%s@HEAD:a.txt#2-3" % repo), "two\nthree")
        code, _, err = self.run_post("cat", "git:%s@HEAD:missing.txt" % repo)
        self.assertEqual(code, 1)

    def test_find_and_thread(self):
        self.ok("--as", "review", "inbox")
        self.ok("--as", "builder", "send", "review", "hairline on Android", "the drawLine width")
        self.ok("--as", "review", "send", "builder", "no finding", "-r", "1")
        self.ok("--as", "builder", "send", "review", "thanks", "-r", "2")
        self.ok("--as", "builder", "send", "review", "another matter")
        self.assertIn("#1 ", self.ok("find", "drawline"))
        self.assertIn("#1 ", self.ok("find", "hairline", "android"))
        self.assertEqual(self.ok("find", "nothingofthekind"), "nothing found\n")
        thread = self.ok("--as", "review", "thread", "3")
        self.assertEqual([line.split()[0].lstrip("*") for line in thread.splitlines()], ["#1", "#2", "#3"])
        self.assertIn("reply re#1", thread)

    def test_wait_ends_when_mail_comes(self):
        self.ok("--as", "review", "inbox")
        self.assertEqual(self.ok("--as", "review", "wait", "--timeout", "0.2", "--every", "0.05"), "nothing new\n")
        self.ok("--as", "builder", "send", "review", "here")
        self.assertIn("#1 builder>review", self.ok("--as", "review", "wait", "--timeout", "5"))

    def test_gc_removes_old_read_mail_and_its_body(self):
        self.ok("--as", "review", "inbox")
        self.ok("--as", "builder", "send", "review", "old", "an old body " * 50)
        self.ok("--as", "builder", "send", "review", "new", "a new body " * 50)
        self.ok("--as", "review", "get", "1")
        db = post.connect()
        db.execute("update msgs set read = ? where id = 1", (int(time.time()) - 30 * 86400,))
        db.close()
        self.assertIn("1 messages removed, 1 bodies removed", self.ok("gc", "--days", "14", "--blobs"))
        self.assertIn("*#2", self.ok("--as", "review", "inbox"))
        self.assertEqual(self.ok("find", "old"), "nothing found\n")

    def test_gc_keeps_a_body_that_mail_still_names(self):
        self.ok("--as", "review", "inbox")
        with open(os.path.join(self.dir.name, "inner.txt"), "w") as f:
            f.write("the inner log\n" * 40)
        inner = self.ok("put", f.name).strip()
        with open(os.path.join(self.dir.name, "outer.txt"), "w") as f:
            f.write("see " + inner + " for the rest\n")
        outer = self.ok("put", f.name).strip()
        with open(os.path.join(self.dir.name, "loose.txt"), "w") as f:
            f.write("nobody names this\n" * 40)
        loose = self.ok("put", f.name).strip()
        self.ok("--as", "builder", "send", "review", "the log is " + outer[:13])        # a shortened key, in the subject
        self.assertIn("0 messages removed, 1 bodies removed", self.ok("gc", "--blobs"))
        self.assertIn("the inner log", self.ok("cat", inner))
        self.assertIn("for the rest", self.ok("cat", outer))
        self.assertNotEqual(self.run_post("cat", loose)[0], 0)

    def test_a_number_is_never_given_out_twice(self):
        self.ok("--as", "review", "inbox")
        self.ok("--as", "builder", "send", "review", "first")
        self.ok("--as", "builder", "send", "review", "second")
        self.ok("--as", "review", "get", "2")
        db = post.connect()
        db.execute("update msgs set read = 1, ts = 1000 where id = 2")       # opened, and sent long ago
        db.close()
        self.assertIn("1 messages removed", self.ok("gc"))
        self.assertIn("sent #3", self.ok("--as", "builder", "send", "review", "third"))

    def test_a_file_whose_numbers_could_repeat_is_taken_over(self):
        import sqlite3
        db = sqlite3.connect(os.environ["POST_DB"], isolation_level=None)
        db.executescript(post.SCHEMA.replace(" autoincrement", ""))
        db.execute("insert into dicts(id, data) values (1, ?)", (post.SEED,))
        db.execute("insert into agents(id, name, made, seen) values (1, 'builder', 1, 1), (2, 'review', 1, 1)")
        db.execute("insert into msgs(id, ts, src, dst, kind, subj) values (7, 1, 1, 2, 0, 'kept')")
        db.execute("insert into words(rowid, subj, body) values (7, 'kept', '')")
        db.close()
        self.assertIn("#7 builder>review", self.ok("--as", "review", "inbox"))
        self.assertIn("#7", self.ok("find", "kept"))
        self.ok("--as", "review", "get", "7")
        db = post.connect()
        db.execute("update msgs set read = 1")
        self.assertEqual(sorted(r[0] for r in db.execute("select name from sqlite_master where type = 'index' and tbl_name = 'msgs'")), ["by_body", "unread"])
        db.close()
        self.ok("gc")
        self.assertIn("sent #8", self.ok("--as", "builder", "send", "review", "next"))

    def test_nobody_swaps_the_dictionary_while_a_body_is_packed(self):
        import sqlite3
        self.ok("--as", "review", "inbox")
        db = post.connect()
        other = sqlite3.connect(os.environ["POST_DB"], timeout=0.05, isolation_level=None)
        packed, real = [], post.encode

        def encode(d, data):
            with self.assertRaises(sqlite3.OperationalError):       # what `train` begins with
                other.execute("begin immediate")
            packed.append(1)
            return real(d, data)
        post.encode = encode
        try:
            post.send(db, 1, 1, "note", "subject", b"a body " * 30)
        finally:
            post.encode = real
        self.assertEqual(packed, [1])
        other.execute("begin immediate")        # and afterwards it may
        other.execute("rollback")

    def test_the_page_answers_only_to_this_machines_names(self):
        import http.client
        import socket
        import sys
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        server = subprocess.Popen(PROGRAM + ["serve", "--port", str(port)], stdout=subprocess.PIPE)
        try:
            server.stdout.readline()

            def status(host):
                c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                c.request("GET", "/api/state", headers={"Host": host})
                return c.getresponse().status
            self.assertEqual(status("127.0.0.1:%d" % port), 200)
            self.assertEqual(status("localhost:%d" % port), 200)
            self.assertEqual(status("evil.example:%d" % port), 403)
            self.assertEqual(status("127.0.0.1.evil.example"), 403)
        finally:
            server.kill()
            server.wait()
            server.stdout.close()

    def test_thread_shows_what_is_left_after_its_start_was_removed(self):
        self.ok("--as", "b", "inbox")
        self.ok("--as", "a", "send", "b", "the question")
        self.ok("--as", "b", "send", "a", "the answer", "-r", "1")
        self.ok("--as", "a", "send", "b", "thanks", "-r", "2")
        db = post.connect()
        db.execute("update msgs set read = 5 where id = 1")
        db.close()
        self.ok("gc", "--days", "1")
        out = self.ok("--as", "a", "thread", "3")
        self.assertIn("the answer", out)
        self.assertIn("thanks", out)

    def test_gc_keeps_mail_that_was_opened_before_times_were_kept(self):
        self.ok("--as", "b", "inbox")
        self.ok("--as", "a", "send", "b", "opened long ago, sent now")
        db = post.connect()
        db.execute("update msgs set read = 1")       # opened, nobody knows when
        db.close()
        self.assertIn("0 messages removed", self.ok("gc", "--days", "30"))
        db = post.connect()
        db.execute("update msgs set ts = 1000")
        db.close()
        self.assertIn("1 messages removed", self.ok("gc", "--days", "30"))

    def test_find_takes_a_name_with_underscores(self):
        self.ok("--as", "b", "inbox")
        self.ok("--as", "a", "send", "b", "the snake_case_name thing")
        for words in ("snake_case_name", "case_name", "snake-case", "SNAKE"):
            self.assertIn("snake_case_name", self.ok("--as", "a", "find", words), words)
        self.assertIn("nothing found", self.ok("--as", "a", "find", "snake_camel"))

    def test_cat_gives_back_bytes_that_are_not_text(self):
        import sys
        data = bytes(range(256)) * 3
        path = os.path.join(self.dir.name, "raw.bin")
        with open(path, "wb") as f:
            f.write(data)
        key = self.ok("put", path).split()[0]
        got = subprocess.run(PROGRAM + ["cat", key], capture_output=True, env=dict(os.environ, POST_DB=os.environ["POST_DB"]))
        self.assertEqual(got.stdout, data)

    def test_a_missing_file_is_said_in_one_line(self):
        self.ok("--as", "b", "inbox")
        for argv in (("put", "/no/such/file"), ("--as", "a", "send", "b", "subject", "-f", "/no/such/file")):
            code, out, err = self.run_post(*argv)
            self.assertEqual((code, out), (1, ""))
            self.assertEqual(err.count("\n"), 1, err)
            self.assertIn("/no/such/file", err)

    def test_bodies_move_out_of_the_old_table_layout(self):
        self.ok("--as", "b", "inbox")
        db = post.connect()
        db.executescript("drop table blobs; create table blobs(h blob primary key, d integer, n integer not null, z blob not null) without rowid;")
        db.close()
        self.ok("--as", "a", "send", "b", "with a body", "kept through the move " * 40)
        db = post.connect()
        db.executescript("alter table blobs rename to t; create table blobs(h blob primary key, d integer, n integer not null, z blob not null) without rowid; insert into blobs select * from t; drop table t;")
        db.close()
        self.assertIn("kept through the move", self.ok("--as", "b", "get", "1"))
        db = post.connect()
        self.assertNotIn("without rowid", post.table_sql(db, "blobs"))
        self.assertEqual(db.execute("select count(*) from blobs").fetchone()[0], 1)
        db.close()

    def test_the_owner_marks_read_and_answers_from_the_page(self):
        self.ok("--as", "robert", "inbox")       # the owner's inbox is there, in no project
        self.ok("--as", "movies/lead", "send", "robert", "Which of the two?", "A or B", "-k", "quick")
        self.ok("--as", "movies/lead", "send", "movies/review", "not for the owner", "--new")
        import view
        db = post.connect()
        me = view.owner(post, db)
        first, other = [r[0] for r in db.execute("select id from msgs order by id")]
        self.assertFalse(view.mark_read(post, db, other), "only mail to the owner")
        self.assertEqual(db.execute("select read from msgs where id = ?", (other,)).fetchone()[0], 0)
        self.assertTrue(view.mark_read(post, db, first))
        self.assertFalse(view.mark_read(post, db, first), "once")
        new = view.answer(post, db, first, "Take B\nA costs twice as much.")
        src, dst, re_id, subj = db.execute("select src, dst, re, subj from msgs where id = ?", (new,)).fetchone()
        lead = db.execute("select id from agents where name = 'lead'").fetchone()[0]
        self.assertEqual((src, dst, re_id, subj), (me, lead, first, "Take B"))
        self.assertIn("A costs twice", self.ok("--as", "movies/lead", "get", str(new)))
        short = view.answer(post, db, new, "ok")             # the owner's own message: the answer goes to the other side
        self.assertEqual(db.execute("select dst, h from msgs where id = ?", (short,)).fetchone(), (lead, None))
        for bad in ("", "   ", "x" * 8001):
            with self.assertRaises(post.Fail):
                view.answer(post, db, first, bad)
        with self.assertRaises(post.Fail):
            view.answer(post, db, 9999, "hello")
        db.close()

    def test_the_page_takes_only_json_from_this_machine(self):
        import http.client
        import socket
        import sys
        self.ok("--as", "robert", "inbox")
        self.ok("--as", "movies/lead", "send", "robert", "For you")
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        server = subprocess.Popen(PROGRAM + ["serve", "--port", str(port)], stdout=subprocess.PIPE)
        try:
            server.stdout.readline()

            def status(path, body, kind="application/json", host=None):
                c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                c.request("POST", path, body=body, headers={"Host": host or "127.0.0.1:%d" % port, "Content-Type": kind})
                return c.getresponse().status
            self.assertEqual(status("/api/read", '{"id":1}', host="evil.example"), 403)
            self.assertEqual(status("/api/read", '{"id":1}', kind="text/plain"), 415, "a form on another page can send this kind")
            self.assertEqual(status("/api/read", "{}"), 400)
            self.assertEqual(status("/api/elsewhere", '{"id":1}'), 404)
            self.assertEqual(status("/api/answer", '{"id":1,"text":""}'), 400)
            self.assertEqual(status("/api/read", '{"id":1}'), 200)
            self.assertEqual(self.ok("--as", "robert", "inbox").strip(), "nothing new")
            self.assertEqual(status("/api/answer", '{"id":1,"text":"Thanks"}'), 201)
        finally:
            server.kill()
            server.wait()
            server.stdout.close()
        self.assertIn("Thanks", self.ok("--as", "movies/lead", "inbox"))

    def test_train_makes_mail_smaller_and_keeps_it_readable(self):
        self.ok("--as", "review", "inbox")
        bodies = ["Review of commit %d on lane-input: no finding in Sources/SwiftMultiplatform/ui/ui/node/LayoutNode.swift, checked setModifier and diffSlots, case %d" % (i, i * 7)
                  for i in range(40)]
        for b in bodies:
            self.ok("--as", "builder", "send", "review", "review", b)
        db = post.connect()
        before = post.stats(db)["stored"]
        db.close()
        self.assertIn("dictionary 2", self.ok("train"))
        db = post.connect()
        self.assertLess(post.stats(db)["stored"], before)
        self.assertEqual(db.execute("select count(*) from dicts").fetchone()[0], 1, "the old dictionary is gone when nothing uses it")
        db.close()
        self.assertIn(bodies[17], self.ok("--as", "review", "get", "18"))

    def test_the_page_reads_without_marking(self):
        import view
        self.ok("--as", "review", "inbox")
        self.ok("--as", "builder", "send", "review", "subject", "body")
        db = post.connect()
        s = view.state(post, db, 0, "")
        self.assertEqual(s["stats"]["unread"], 1)
        self.assertEqual(s["messages"][0]["from"], "builder")
        self.assertEqual([a["unread"] for a in s["agents"] if a["name"] == "review"], [1])
        self.assertEqual(view.state(post, db, 999, "")["messages"], [])

    def test_the_same_name_is_another_inbox_in_each_project(self):
        self.ok("--as", "review", "--project", "movies", "inbox")
        self.ok("--as", "review", "--project", "tile", "inbox")
        self.ok("--as", "code", "--project", "movies", "send", "review", "for the movies review")
        self.ok("--as", "tile/code", "send", "review", "for the tile review")
        movies, tile = self.ok("--as", "movies/review", "inbox"), self.ok("--as", "review", "--project", "tile", "inbox")
        self.assertIn("code>review", movies)
        self.assertIn("for the movies review", movies)
        self.assertNotIn("tile", movies)
        self.assertIn("for the tile review", tile)
        self.assertNotIn("movies", tile)

    def test_a_branch_has_inboxes_of_its_own(self):
        self.ok("--as", "test", "--project", "movies", "--branch", "lane-tv", "inbox")
        self.ok("--as", "movies/test@feature/player", "inbox")
        # Left out, the branch is the sender's own.
        self.assertEqual(self.ok("--as", "movies/code@lane-tv", "send", "test", "ready on tv"), "sent #1 to test@lane-tv\n")
        self.assertEqual(self.ok("--as", "movies/code@feature/player", "send", "test", "ready on player"), "sent #2 to test@feature/player\n")
        self.assertIn("ready on tv", self.ok("--as", "movies/test@lane-tv", "inbox"))
        self.assertNotIn("ready on player", self.ok("--as", "movies/test@lane-tv", "inbox"))
        # From no branch, two inboxes are called test: it must be said which.
        code, _, err = self.run_post("--as", "movies/plan", "send", "test", "which one")
        self.assertEqual(code, 1)
        self.assertIn("movies/test@feature/player, movies/test@lane-tv", err)
        self.ok("--as", "movies/plan", "send", "test@lane-tv", "this one")

    def test_another_project_and_the_owner_are_reached_by_address(self):
        self.ok("--as", "robert", "inbox")                              # in no project
        self.ok("--as", "tile/review", "inbox")
        self.assertEqual(self.ok("--as", "movies/code", "send", "robert", "for the owner"), "sent #1 to general/robert\n")
        self.assertEqual(self.ok("--as", "movies/code", "send", "tile/review", "across projects"), "sent #2 to tile/review\n")
        self.assertIn("movies/code>robert", self.ok("--as", "robert", "inbox"))
        self.assertIn("movies/code>review", self.ok("--as", "tile/review", "inbox"))
        code, _, err = self.run_post("--as", "movies/code", "send", "nobody", "x")
        self.assertIn("nobody is called nobody in movies", err)

    def test_who_and_find_stay_in_the_project(self):
        self.ok("--as", "robert", "inbox")
        self.ok("--as", "movies/review", "inbox")
        self.ok("--as", "tile/review", "inbox")
        self.ok("--as", "movies/code", "send", "review", "hairline in movies")
        self.ok("--as", "tile/code", "send", "review", "hairline in tile")
        who = self.ok("--project", "movies", "who")
        self.assertIn("review ", who)
        self.assertIn("general/robert", who)
        self.assertNotIn("tile", who)
        self.assertIn("tile/review", self.ok("--project", "movies", "who", "-a"))
        found = self.ok("--project", "movies", "find", "hairline")
        self.assertIn("hairline in movies", found)
        self.assertNotIn("hairline in tile", found)
        self.assertIn("hairline in tile", self.ok("--project", "movies", "find", "hairline", "-a"))
        self.assertIn("hairline in tile", self.ok("find", "hairline"), "outside any project everything is seen")

    def test_a_file_from_before_projects_is_taken_over(self):
        import sqlite3
        db = sqlite3.connect(os.environ["POST_DB"])
        db.executescript("""create table agents(id integer primary key, name text not null unique, made integer not null, seen integer not null);
                            insert into agents values (1, 'review', 1, 1), (2, 'builder', 1, 1);""")
        db.close()
        self.ok("--as", "builder", "send", "review", "still here")
        self.assertIn("builder>review", self.ok("--as", "review", "inbox"))
        self.assertEqual(len(self.ok("who").splitlines()), 2)

    def test_the_page_shows_one_project(self):
        import view
        self.ok("--as", "movies/review", "inbox")
        self.ok("--as", "tile/review", "inbox")
        self.ok("--as", "movies/code@lane-tv", "send", "review", "in movies")
        self.ok("--as", "tile/code", "send", "review", "in tile")
        db = post.connect()
        every = view.state(post, db, 0, "")
        self.assertEqual([p["name"] for p in every["projects"]], ["movies", "tile"])
        self.assertEqual(len(every["messages"]), 2)
        one = view.state(post, db, 0, "movies")
        self.assertEqual([m["subject"] for m in one["messages"]], ["in movies"])
        self.assertEqual(one["messages"][0]["from"], "code@lane-tv")
        self.assertEqual(sorted(a["name"] for a in one["agents"]), ["code@lane-tv", "review"])

    def test_here_names_the_repository_from_any_folder_in_it(self):
        repo = os.path.join(self.dir.name, "my repo")
        os.makedirs(os.path.join(repo, "deep"))
        subprocess.run(["git", "init", "-q", "-b", "lane-x", repo], check=True)
        before = os.getcwd()
        os.chdir(os.path.join(repo, "deep"))
        try:
            out = self.ok("here")
        finally:
            os.chdir(before)
        self.assertIn("--project my-repo --branch lane-x", out)


if __name__ == "__main__":
    unittest.main()

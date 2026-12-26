"""Run with: python3 -m unittest -v test_post"""
import contextlib
import importlib.machinery
import importlib.util
import io
import os
import subprocess
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.realpath(__file__))
loader = importlib.machinery.SourceFileLoader("post", os.path.join(HERE, "post"))
spec = importlib.util.spec_from_loader("post", loader)
post = importlib.util.module_from_spec(spec)
loader.exec_module(post)


class PostTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        os.environ["POST_DB"] = os.path.join(self.dir.name, "post.db")
        os.environ.pop("POST_ID", None)

    def tearDown(self):
        self.dir.cleanup()

    def run_post(self, *argv, stdin=None):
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
        s = view.state(post, db, "")
        self.assertEqual(s["stats"]["unread"], 1)
        self.assertEqual(s["messages"][0]["from"], "builder")
        self.assertEqual([a["unread"] for a in s["agents"] if a["name"] == "review"], [1])
        self.assertEqual(view.state(post, db, "nobody")["messages"], [])


if __name__ == "__main__":
    unittest.main()

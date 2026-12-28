"""The page to watch the mail on: `post serve`. Looking changes nothing. The owner can do two things from it, as the owner's inbox only:
mark a message to them as read, and answer a message."""
import json
import os
import re
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

HERE = os.path.dirname(os.path.realpath(__file__))


OWNER = "robert"
BOARD = os.environ.get("BOARD_URL", "http://127.0.0.1:8790")
TASK = re.compile(r"\b(r\d+-[a-z0-9][a-z0-9-]*[a-z0-9])\b")
runs = {}       # run id: (when asked, {task id: what the board says})


def tasks_named(subjects, now):
    """What the agent board says about the tasks that subjects name, like r10-copy. Asked at most twice a minute a run; nothing if it is not there."""
    found = {}
    for task in {t for s in subjects for t in TASK.findall(s)}:
        run = task.split("-")[0]
        if run not in runs or now - runs[run][0] > 30:
            known = {}
            try:
                with urllib.request.urlopen(BOARD + "/api/runs/" + run, timeout=2) as r:
                    for v in json.loads(r.read())["tasks"]:
                        t = v["task"]
                        known[t["id"]] = {"title": t["title"], "status": t["status"], "progress": t["progress"], "quiet": v.get("quietMin"),
                                          "started": (t.get("startedAt") or 0) // 1000, "finished": (t.get("finishedAt") or 0) // 1000,
                                          "updated": t["updatedAt"] // 1000, "session": (v.get("session") or {}).get("state")}
            except (OSError, ValueError, KeyError):
                pass
            runs[run] = (now, known)
        if task in runs[run][1]:
            found[task] = runs[run][1][task]
    return found


board_agents = [0, {}]       # when asked, {mail name: what the board says about that session}


def on_board(now):
    """The sessions the agent board knows, by the name they send mail under. Asked at most twice a minute; nothing if the board is not there."""
    if now - board_agents[0] > 30:
        known = {}
        try:
            with urllib.request.urlopen(BOARD + "/api/agents", timeout=2) as r:
                for a in json.loads(r.read()):
                    s = a["session"]
                    if s.get("mail") and not a["helper"]:
                        known.setdefault(s["mail"], {"state": s["state"], "idle": s["idleMin"], "context": s["contextTokens"], "repo": s.get("repo", ""),
                                                     "branch": s.get("branch", ""), "session": s["id"][:8], "tasks": len(a.get("tasks", []))})
        except (OSError, ValueError, KeyError):
            pass
        board_agents[:] = [now, known]
    return board_agents[1]


def state(post, db, who, project):
    """`project` "" is every project; `who` is an inbox's number, 0 for all."""
    now = int(time.time())
    home = project or post.GENERAL      # an inbox of no project is shown by its bare name
    projects = [{"name": p, "unread": u} for p, u in db.execute(
        """select a.project, (select count(*) from msgs m join agents x on x.id = m.dst where x.project = a.project and m.read = 0)
           from agents a group by a.project order by a.project""")]
    agents = [{"id": i, "name": post.full(p, b, n, home), "project": p, "branch": b, "seen": now - s, "seenAt": s, "unread": u, "total": t, "oldest": o, "newest": w}
              for i, p, b, n, s, u, t, o, w in db.execute(
        """select a.id, a.project, a.branch, a.name, a.seen, (select count(*) from msgs where dst = a.id and read = 0),
                  (select count(*) from msgs where dst = a.id or src = a.id), (select min(ts) from msgs where dst = a.id and read = 0),
                  (select max(ts) from msgs where dst = a.id and read = 0)
           from agents a %s order by a.project, a.name, a.branch"""
        % ("where a.project = ?" if project else ""), [project] if project else [])]
    # The same agent on the board: found by the name it sends mail under, bare or with its project.
    known = on_board(now)
    for a in agents:
        bare = a["name"].split("/")[-1].split("@")[0]
        a["board"] = known.get(a["name"]) or known.get(bare) if a["project"] in ("", post.GENERAL) or known.get(a["name"]) or (known.get(bare) or {}).get("repo") == a["project"] else None
    where, args = [], []
    if who:
        where, args = where + ["(m.src = ? or m.dst = ?)"], args + [who, who]
    if project:
        where, args = where + ["(a.project = ? or b.project = ?)"], args + [project, project]
    msgs = [{"id": r[0], "age": now - r[1], "from": post.full(r[10], r[11], r[2], home), "to": post.full(r[12], r[13], r[3], home), "kind": post.KINDS[r[4]],
             "re": r[5], "read": bool(r[6]), "subject": r[7], "key": r[8].hex() if r[8] else None, "size": r[9],
             # A message opened before times were kept says 1: opened, nobody knows when.
             "at": r[1], "readAt": r[6] if r[6] > 1 else None}
            for r in db.execute(post.HEAD + ("where " + " and ".join(where) + " " if where else "") + "order by m.id desc limit 300", args)]
    return {"stats": post.stats(db), "projects": projects, "agents": agents, "messages": msgs, "now": now, "tasks": tasks_named([m["subject"] for m in msgs], now)}


def owner(post, db):
    """The owner's inbox: the one the page acts as, and the only one."""
    return post.make_agent(db, post.GENERAL, "", OWNER)


def mark_read(post, db, mid):
    """Marks a message to the owner as read. True if it was unread."""
    return db.execute("update msgs set read = ? where id = ? and dst = ? and read = 0", (int(time.time()), mid, owner(post, db))).rowcount == 1


def answer(post, db, mid, text):
    """The owner's answer to message `mid`: it goes to the other side of that message, and a message to the owner counts as read."""
    text = text.strip()
    if not text or len(text) > 8000:
        raise post.Fail("write 1 to 8000 characters")
    me = owner(post, db)
    row = db.execute("select src, dst from msgs where id = ?", (mid,)).fetchone()
    if row is None:
        raise post.Fail("there is no message #%d to answer" % mid)
    to = row[0] if row[0] != me else row[1]
    # The first line is the subject. Whatever does not fit there is the body.
    first = " ".join(text.splitlines()[0].split())
    subject = first if len(first) <= 200 else first[:197] + "..."
    with post.writing(db):
        new = post.send(db, me, to, "reply", subject, text.encode() if text != subject else None, mid)
        mark_read(post, db, mid)
        db.execute("update agents set seen = ? where id = ?", (int(time.time()), me))
    return new


def serve(port, post):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def reply(self, code, kind, data):
            self.send_response(code)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            self.wfile.write(data)

        def local(self):
            # Only by this machine's own names: a page elsewhere whose name is pointed at 127.0.0.1 must not be able to read the mail.
            host = self.headers.get("Host", "")
            if host.rsplit(":", 1)[0] in ("127.0.0.1", "localhost") or host.startswith("[::1]"):
                return True
            self.reply(403, "text/plain; charset=utf-8", b"use http://127.0.0.1")
            return False

        def do_POST(self):
            if not self.local():
                return
            # A page elsewhere can't send JSON here without asking first, and nothing here says yes.
            if self.headers.get("Content-Type", "").split(";")[0].strip() != "application/json":
                return self.reply(415, "text/plain; charset=utf-8", b"send JSON")
            length = int(self.headers.get("Content-Length") or 0)
            if length > 40_000:
                return self.reply(413, "text/plain; charset=utf-8", b"too large")
            try:
                sent = json.loads(self.rfile.read(length))
                mid = int(sent["id"])
                db = post.connect()
                try:
                    if self.path == "/api/read":
                        return self.reply(200, "application/json", json.dumps({"read": mark_read(post, db, mid)}).encode())
                    if self.path == "/api/answer":
                        return self.reply(201, "application/json", json.dumps({"id": answer(post, db, mid, str(sent.get("text", "")))}).encode())
                finally:
                    db.close()
                self.reply(404, "text/plain; charset=utf-8", b"not found")
            except (post.Fail, ValueError, KeyError, TypeError) as e:
                self.reply(400, "text/plain; charset=utf-8", str(e).encode())

        def do_GET(self):
            if not self.local():
                return
            url = urlparse(self.path)
            q = parse_qs(url.query)
            try:
                if url.path == "/":
                    with open(os.path.join(HERE, "view.html"), "rb") as f:
                        return self.reply(200, "text/html; charset=utf-8", f.read())
                db = post.connect()
                try:
                    if url.path == "/api/state":
                        return self.reply(200, "application/json", json.dumps(state(post, db, int(q.get("agent", ["0"])[0] or 0), q.get("project", [""])[0])).encode())
                    if url.path == "/api/body":
                        row = db.execute("select h from msgs where id = ?", (int(q.get("id", ["0"])[0]),)).fetchone()
                        text = post.get_blob(db, row[0]) if row and row[0] else b""
                        return self.reply(200, "text/plain; charset=utf-8", text)
                finally:
                    db.close()
                self.reply(404, "text/plain; charset=utf-8", b"not found")
            except (post.Fail, ValueError) as e:
                self.reply(400, "text/plain; charset=utf-8", str(e).encode())

    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)      # this machine only
    print("post: http://127.0.0.1:%d  (Ctrl-C ends it)" % port, flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass

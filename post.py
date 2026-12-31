#!/usr/bin/env python3
"""post: a small, fast mailbox for AI sessions on one machine.

One SQLite file. Every agent has an inbox with an address: PROJECT/NAME@BRANCH, where the project and the branch may be left out.
So `review` can be one inbox in each project, and `code` one on each branch. A message is a short header and, if it has one, a body that is
stored once by its hash and compressed with a shared dictionary. Code is never copied: a message names it as
git:REPO@COMMIT:PATH#FROM-TO and the reader fetches the lines.

Python 3.9 or later, standard library only.
"""
import argparse
import contextlib
import hashlib
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
import zlib

KINDS = ["note", "quick", "deep", "reply", "done", "task", "ready", "result", "change-request"]     # the last four belong to roles: post_roles.py
HASH_BYTES = 12
DICT_MAX = 32768
FTS_BODY_MAX = 8192
GENERAL = "general"     # the project of an inbox that belongs to none: the owner's, for one
DEFAULT_DB = os.path.expanduser("~/Documents/ai docs/agent-post/post.db")

# What the first messages are compressed against, until `post train` makes a better one from real mail. The most useful words come last.
SEED = (
    "\n- \n\n## \nBy reading only. Nothing built or run. No finding. Verdict Suggested fix: Test: Saved: answers/ "
    "measured not measured from memory Compose Kotlin Android Linux Apple iPhone iPad Pixel modifier composition "
    "recomposition LayoutNode Composer.swift .swift .kt Sources/ Tests/ func let var guard return private "
    "branch commit worktree diff against passed failed suite checked: what I would like checked: "
    "(low) (medium) (high) git: blob: QUICK: DEEP: please look over the "
).encode()

SCHEMA = """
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


class Fail(Exception):
    pass


def db_path():
    return os.environ.get("POST_DB") or DEFAULT_DB


def connect(path=None):
    path = path or db_path()
    new = not os.path.exists(path)
    if new:
        os.makedirs(os.path.dirname(path), exist_ok=True)
    db = sqlite3.connect(path, timeout=10, isolation_level=None)
    if new:
        db.execute("pragma page_size = 1024")       # small rows: less empty room in each page
    db.execute("pragma journal_mode = delete")      # no files beside the one
    db.execute("pragma synchronous = normal")
    db.executescript(SCHEMA)
    if "project" not in [r[1] for r in db.execute("pragma table_info(agents)")]:        # a file from before there were projects
        db.executescript("""begin immediate;
            alter table agents rename to agents_old;
            create table agents(id integer primary key, project text not null default 'general', branch text not null default '',
                name text not null, made integer not null, seen integer not null, unique(project, branch, name));
            insert into agents(id, name, made, seen) select id, name, made, seen from agents_old;
            drop table agents_old;
            commit;""")
    if "autoincrement" not in msgs_sql(db):         # a file from when a number could be given out again after `gc`
        with writing(db):
            if "autoincrement" not in msgs_sql(db):     # nobody did it while this call waited
                db.execute("alter table msgs rename to msgs_old")
                db.execute("drop index if exists unread")
                db.execute("drop index if exists by_body")
                for statement in SCHEMA.split(";"):
                    if " msgs(" in statement:
                        db.execute(statement)
                db.execute("insert into msgs(id, ts, src, dst, kind, re, read, subj, h) select id, ts, src, dst, kind, re, read, subj, h from msgs_old")
                db.execute("drop table msgs_old")
    if "without rowid" in table_sql(db, "blobs"):       # bodies are long rows, which a table without rowid stores badly: every lookup walks through them
        with writing(db):
            if "without rowid" in table_sql(db, "blobs"):
                db.execute("alter table blobs rename to blobs_old")
                db.execute("create table blobs(h blob primary key, d integer, n integer not null, z blob not null)")
                db.execute("insert into blobs(h, d, n, z) select h, d, n, z from blobs_old")
                db.execute("drop table blobs_old")
    if db.execute("select count(*) from dicts").fetchone()[0] == 0:
        db.execute("insert or ignore into dicts(id, data) values (1, ?)", (SEED,))
    return db


def table_sql(db, name):
    return db.execute("select sql from sqlite_master where type = 'table' and name = ?", (name,)).fetchone()[0].lower()


def msgs_sql(db):
    return table_sql(db, "msgs")


@contextlib.contextmanager
def writing(db):
    """One writer at a time from the first read to the last write. Inside another `writing` it is part of that one."""
    if db.in_transaction:
        yield
        return
    db.execute("begin immediate")
    try:
        yield
    except BaseException:
        db.execute("rollback")
        raise
    db.execute("commit")


# ---- bodies

def newest_dict(db):
    return db.execute("select id, data from dicts order by id desc limit 1").fetchone()


def deflate(data, zdict=None):
    c = zlib.compressobj(9, zlib.DEFLATED, -15, 9, zlib.Z_DEFAULT_STRATEGY, zdict) if zdict else zlib.compressobj(9, zlib.DEFLATED, -15, 9)
    return c.compress(data) + c.flush()


def inflate(z, zdict=None):
    d = zlib.decompressobj(-15, zdict) if zdict else zlib.decompressobj(-15)
    return d.decompress(z) + d.flush()


def encode(db, data):
    """The smallest of: as it is, deflated, deflated against the newest dictionary. Returns (d, z)."""
    best = (None, data)
    plain = deflate(data)
    if len(plain) < len(best[1]):
        best = (0, plain)
    did, ddata = newest_dict(db)
    with_dict = deflate(data, ddata)
    if len(with_dict) < len(best[1]):
        best = (did, with_dict)
    return best


def put_blob(db, data):
    h = hashlib.blake2b(data, digest_size=HASH_BYTES).digest()
    with writing(db):       # `train` must not swap the dictionary between packing the body and keeping it
        if db.execute("select 1 from blobs where h = ?", (h,)).fetchone() is None:
            d, z = encode(db, data)
            db.execute("insert into blobs(h, d, n, z) values (?, ?, ?, ?)", (h, d, len(data), z))
    return h


def get_blob(db, h):
    row = db.execute("select d, z from blobs where h = ?", (h,)).fetchone()
    if row is None:
        raise Fail("no such body: " + h.hex())
    d, z = row
    if d is None:
        return bytes(z)
    if d == 0:
        return inflate(z)
    return inflate(z, db.execute("select data from dicts where id = ?", (d,)).fetchone()[0])


def find_blob(db, prefix):
    try:
        lo = bytes.fromhex(prefix if len(prefix) % 2 == 0 else prefix[:-1])
    except ValueError:
        raise Fail("not a key: " + prefix)
    rows = [r[0] for r in db.execute("select h from blobs where h >= ? order by h limit 50", (lo,)) if r[0].hex().startswith(prefix)]
    if not rows:
        raise Fail("no such key: " + prefix)
    if len(rows) > 1:
        raise Fail("more than one key starts with " + prefix)
    return rows[0]


def lines_of(text, span):
    if not span:
        return text
    m = re.fullmatch(r"(\d+)(?:-(\d+))?", span)
    if not m:
        raise Fail("lines are given as FROM-TO, for example 10-40")
    a = int(m.group(1))
    b = int(m.group(2) or a)
    rows = text.split("\n")
    return "\n".join(rows[max(a, 1) - 1:b])


def read_git(ref):
    m = re.fullmatch(r"git:(.+?)@([0-9A-Za-z_./-]+):([^#]+)(?:#(\d+(?:-\d+)?))?", ref)
    if not m:
        raise Fail("a git key is git:REPO@COMMIT:PATH or git:REPO@COMMIT:PATH#FROM-TO")
    repo, commit, path, span = m.groups()
    if commit.startswith("-") or not os.path.isdir(os.path.expanduser(repo)):
        raise Fail("no such repo: " + repo)
    r = subprocess.run(["git", "--no-optional-locks", "-C", os.path.expanduser(repo), "show", commit + ":" + path],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode != 0:
        raise Fail(r.stderr.decode(errors="replace").strip())
    return lines_of(r.stdout.decode(errors="replace"), span)


# ---- agents and messages

NAME = r"[A-Za-z0-9][A-Za-z0-9._-]{0,39}"
BRANCH = r"[A-Za-z0-9][A-Za-z0-9._/-]{0,79}"
ADDRESS = re.compile(r"(?:(%s)/)?(%s)(?:@(%s))?" % (NAME, NAME, BRANCH))


def parse(text):
    """PROJECT/NAME@BRANCH as (project, name, branch); what is left out is None."""
    m = ADDRESS.fullmatch(text.strip())
    if not m:
        raise Fail("an address is NAME, PROJECT/NAME, NAME@BRANCH or PROJECT/NAME@BRANCH; a name is 1 to 40 letters, digits, dots, "
                   "dashes or underscores: " + repr(text))
    return m.groups()


def checked(what, text, pattern):
    if text and not re.fullmatch(pattern, text):
        raise Fail("not a %s: %r" % (what, text))
    return text


def full(project, branch, name, home=GENERAL):
    """The address as it is shown: without the project where that is the reader's own. `home` None shows it always."""
    return ("" if project == home else project + "/") + name + ("@" + branch if branch else "")


def home_of(args):
    """The project and branch this call is made from: from the address in --as, else --project and --branch, else the environment."""
    given = getattr(args, "me", None) or os.environ.get("POST_ID") or ""
    project, name, branch = parse(given) if given else (None, None, None)
    project = project or checked("project", getattr(args, "project", None) or os.environ.get("POST_PROJECT"), NAME) or GENERAL
    branch = branch or checked("branch", getattr(args, "branch", None) or os.environ.get("POST_BRANCH"), BRANCH) or ""
    return project, branch, name


def find_agent(db, project, branch, name):
    row = db.execute("select id from agents where project = ? and branch = ? and name = ?", (project, branch, name)).fetchone()
    return row[0] if row else None


def make_agent(db, project, branch, name):
    now = int(time.time())
    aid = find_agent(db, project, branch, name)
    if aid is None:         # two sessions may make the same inbox at the same moment: the second finds the first's
        db.execute("insert or ignore into agents(project, branch, name, made, seen) values (?, ?, ?, ?, ?)", (project, branch, name, now, now))
        aid = find_agent(db, project, branch, name)
    return aid


def resolve(db, text, home, make=False):
    """The inbox an address names, as seen from `home` (project, branch). A part that is left out is looked for nearest first:
    the sender's own branch, then no branch, then the only inbox of that name in the project, then the same outside any project."""
    project, name, branch = parse(text)
    places = [project] if project else [home[0]] + ([GENERAL] if home[0] != GENERAL else [])
    for place in places:
        tries = [branch] if branch is not None else ([home[1]] if place == home[0] and home[1] else []) + [""]
        for b in tries:
            aid = find_agent(db, place, b, name)
            if aid:
                return aid
        if branch is None:
            rows = db.execute("select id from agents where project = ? and name = ?", (place, name)).fetchall()
            if len(rows) == 1:
                return rows[0][0]
            if len(rows) > 1:
                break
    if make:
        return make_agent(db, places[0], branch or "", name)
    near = [full(p, b, n, None) for p, b, n in db.execute("select project, branch, name from agents where name = ? order by project, branch", (name,))]
    raise Fail("nobody is called %s in %s. %s" % (text, home[0], "There are: " + ", ".join(near) + "." if near else "`post who -a` lists every inbox."))


def me(db, args):
    project, branch, name = args.home = home_of(args)
    if not name:
        raise Fail("say who you are: --as NAME, or set POST_ID")
    aid = make_agent(db, project, branch, name)
    db.execute("update agents set seen = ? where id = ?", (int(time.time()), aid))
    return aid


def send(db, src, dst, kind, subj, body=None, re_id=None):
    subj = " ".join(subj.split())
    if not subj:
        raise Fail("a message needs a subject: one line that says what it is about")
    if len(subj) > 200:
        raise Fail("the subject is one line of at most 200 characters; put the rest in the body")
    with writing(db):       # the body, the header and the words, or none of them
        h = put_blob(db, body) if body else None
        mid = db.execute("insert into msgs(ts, src, dst, kind, re, subj, h) values (?, ?, ?, ?, ?, ?, ?)",
                         (int(time.time()), src, dst, KINDS.index(kind), re_id, subj, h)).lastrowid
        text = body.decode(errors="replace")[:FTS_BODY_MAX] if body else ""
        db.execute("insert into words(rowid, subj, body) values (?, ?, ?)", (mid, subj, text))
    return mid


def age(ts, now=None):
    s = max(0, int((now or time.time()) - ts))
    for unit, n in (("d", 86400), ("h", 3600), ("m", 60)):
        if s >= n:
            return "%d%s" % (s // n, unit)
    return "%ds" % s


def size(n):
    if n is None:
        return "-"
    return "%dB" % n if n < 1024 else "%.1fK" % (n / 1024.0) if n < 1048576 else "%.1fM" % (n / 1048576.0)


HEAD = """select m.id, m.ts, a.name, b.name, m.kind, m.re, m.read, m.subj, m.h, (select n from blobs where h = m.h),
                 a.project, a.branch, b.project, b.branch
          from msgs m join agents a on a.id = m.src join agents b on b.id = m.dst """


def header_line(r, now=None, home=GENERAL):
    mid, ts, src, dst, kind, re_id, read, subj, h, n, sp, sb, dp, db_ = r
    mark = " " if read else "*"
    reply = " re#%d" % re_id if re_id else ""
    return "%s#%d %s>%s %s%s %s %s | %s" % (mark, mid, full(sp, sb, src, home), full(dp, db_, dst, home), KINDS[kind], reply, age(ts, now), size(n), subj)


# ---- commands

def cmd_send(db, a):
    src = me(db, a)
    dst = resolve(db, a.to, a.home, make=a.new)
    if a.file:
        with open(a.file, "rb") as f:
            body = f.read()
    elif a.body == "-":
        body = sys.stdin.buffer.read()
    else:
        body = a.body.encode() if a.body else None
    kind = a.kind or ("reply" if a.re else "note")
    if a.re and db.execute("select 1 from msgs where id = ?", (a.re,)).fetchone() is None:
        raise Fail("there is no message #%d to answer" % a.re)
    import post_roles
    if a.task is not None:
        raise Fail("-t TASK is the planner's, which is in the Swift program only")
    mark = post_roles.mark_for(db, src, kind, a.commit, a.outcome, a.role)
    with writing(db):
        mid = send(db, src, dst, kind, a.subject, body, a.re)
        if mark:
            db.execute("insert into marks(msg, sha, role, outcome) values (?, ?, ?, ?)", (mid,) + mark)
    print("sent #%d to %s" % (mid, full(*db.execute("select project, branch, name from agents where id = ?", (dst,)).fetchone(), a.home[0])))


def cmd_inbox(db, a):
    aid = me(db, a)
    where = "where m.dst = ? " + ("" if a.all else "and m.read = 0 ")
    rows = db.execute(HEAD + where + "order by m.id desc limit ?", (aid, a.n)).fetchall()
    if not rows:
        print("nothing new" if not a.all else "nothing")
        return
    for r in reversed(rows):
        print(header_line(r, home=a.home[0]))


def cmd_get(db, a):
    aid = me(db, a)
    r = db.execute(HEAD + "where m.id = ?", (a.id,)).fetchone()
    if r is None:
        raise Fail("no message #%d" % a.id)
    print(header_line(r, home=a.home[0]))
    if r[8] is not None:
        print(lines_of(get_blob(db, r[8]).decode(errors="replace"), a.lines))
    if not a.peek:
        db.execute("update msgs set read = ? where id = ? and dst = ? and read = 0", (int(time.time()), a.id, aid))


def cmd_thread(db, a):
    me(db, a)
    top = a.id
    while True:
        r = db.execute("select re from msgs where id = ?", (top,)).fetchone()
        if r is None:
            raise Fail("no message #%d" % a.id)
        # What it answers may have been removed by `gc`: then this is the top of what is left.
        if not r[0] or db.execute("select 1 from msgs where id = ?", (r[0],)).fetchone() is None:
            break
        top = r[0]
    ids, wave = [top], [top]
    while wave:
        wave = [x[0] for x in db.execute("select id from msgs where re in (%s) order by id" % ",".join("?" * len(wave)), wave)]
        ids += wave
    for r in db.execute(HEAD + "where m.id in (%s) order by m.id" % ",".join("?" * len(ids)), ids):
        print(header_line(r, home=a.home[0]))


def cmd_put(db, a):
    if a.file == "-":
        data = sys.stdin.buffer.read()
    else:
        with open(a.file, "rb") as f:
            data = f.read()
    if not data:
        raise Fail("nothing to keep")
    print("blob:" + put_blob(db, data).hex())


def cmd_cat(db, a):
    key = a.key
    if key.startswith("git:"):
        sys.stdout.write(read_git(key))
        return
    span = a.lines
    if "#" in key:
        key, span = key.split("#", 1)
    if key.startswith("blob:"):
        key = key[5:]
    data = get_blob(db, find_blob(db, key))
    if span:
        sys.stdout.write(lines_of(data.decode(errors="replace"), span))
    else:               # whole, byte for byte: what was put may not be text
        raw = getattr(sys.stdout, "buffer", None)
        if raw is None:
            sys.stdout.write(data.decode(errors="replace"))
        else:
            sys.stdout.flush()
            raw.write(data)


def fts_query(text):
    words = re.findall(r"[^\W_]+", text)        # the index splits a name like snake_case into its words, so the question must too
    if not words:
        raise Fail("give at least one word to look for")
    return " ".join('"%s"' % w for w in words)


def cmd_find(db, a):
    home = home_of(a)[0]
    ids = [r[0] for r in db.execute("select rowid from words where words match ? order by rowid desc limit ?", (fts_query(" ".join(a.words)), a.n * 20))]
    scope, args = ("", []) if a.all or home == GENERAL else ("and (a.project = ? or b.project = ?) ", [home, home])
    rows = db.execute(HEAD + "where m.id in (%s) %sorder by m.id desc limit ?" % (",".join("?" * len(ids)), scope), ids + args + [a.n]).fetchall() if ids else []
    if not rows:
        print("nothing found" + ("" if a.all or home == GENERAL else " in " + home + "; -a looks in every project"))
        return
    for r in rows:
        print(header_line(r, home=home))


def cmd_who(db, a):
    now, home = time.time(), home_of(a)[0]
    scope, args = ("", []) if a.all or home == GENERAL else ("where a.project in (?, ?) ", [home, GENERAL])
    for project, branch, name, seen, unread, role in db.execute("""select a.project, a.branch, a.name, a.seen, (select count(*) from msgs where dst = a.id and read = 0),
                                                                     (select role from roles where agent = a.id)
                                                              from agents a %sorder by a.project != ?, a.project, a.seen desc""" % scope, args + [home]):
        print("%s  seen %s ago  %d unread%s" % (full(project, branch, name, home), age(seen, now), unread, "  role " + role if role else ""))


def cmd_here(db, a):
    """What to call yourself in the folder you are in: the project is the repository's name, whichever worktree this is."""
    def git(*words):
        r = subprocess.run(["git", "--no-optional-locks"] + list(words), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        return r.stdout.decode().strip() if r.returncode == 0 else ""
    common = git("rev-parse", "--path-format=absolute", "--git-common-dir")
    if not common:
        raise Fail("this folder is in no git repository: choose a project name yourself, --project NAME")
    project = re.sub(r"[^A-Za-z0-9._-]", "-", os.path.basename(os.path.dirname(common) if os.path.basename(common) == ".git" else re.sub(r"\.git$", "", common)))[:40].lstrip("-._") or GENERAL
    branch = git("branch", "--show-current")
    print("--project %s%s" % (project, " --branch " + branch if branch else ""))
    print("or once for the session:  export POST_ID=%s/NAME%s" % (project, "@" + branch if branch else ""))


def cmd_wait(db, a):
    """Ends when there is mail. Run it in the background: its end wakes the session."""
    aid = me(db, a)
    end = time.time() + a.timeout if a.timeout else None
    touched = time.time()
    while True:
        rows = db.execute(HEAD + "where m.dst = ? and m.read = 0 order by m.id", (aid,)).fetchall()
        if rows:
            for r in rows:
                print(header_line(r, home=a.home[0]))
            return
        if end and time.time() >= end:
            print("nothing new")
            return
        time.sleep(a.every)
        if time.time() - touched >= 60:     # a session that waits is there: say so, or it looks gone
            touched = time.time()
            db.execute("update agents set seen = ? where id = ?", (int(touched), aid))


def stats(db, path=None):
    path = path or db_path()
    raw, stored, bodies = db.execute("select coalesce(sum(n), 0), coalesce(sum(length(z)), 0), count(*) from blobs").fetchone()
    shared = db.execute("select coalesce(sum(b.n), 0) from msgs m join blobs b on b.h = m.h").fetchone()[0]
    msgs, unread = db.execute("select count(*), coalesce(sum(read = 0), 0) from msgs").fetchone()
    return {"file": os.path.getsize(path) if os.path.exists(path) else 0, "messages": msgs, "unread": unread, "bodies": bodies,
            "sent": shared, "raw": raw, "stored": stored, "dictionaries": db.execute("select count(*) from dicts").fetchone()[0]}


def cmd_stats(db, a):
    s = stats(db)
    print("%d messages, %d unread, %d bodies" % (s["messages"], s["unread"], s["bodies"]))
    print("bodies as sent %s, kept once %s, stored %s" % (size(s["sent"]), size(s["raw"]), size(s["stored"])))
    print("file %s  (%s)" % (size(s["file"]), db_path()))


def train(db):
    """A new dictionary from the bodies there are: lines and words that come often, the most useful at the end."""
    counts = {}
    for (h,) in db.execute("select h from blobs").fetchall():
        text = get_blob(db, h)
        seen = set()
        for piece in re.split(rb"\n", text) + re.findall(rb"[A-Za-z_][A-Za-z0-9_./:-]{3,}", text):
            piece = piece.strip()
            if 4 <= len(piece) <= 200 and piece not in seen:
                seen.add(piece)
                counts[piece] = counts.get(piece, 0) + 1
    worth = sorted(((c * len(p), p) for p, c in counts.items() if c >= 3), reverse=True)
    out, used = [], 0
    for _, p in worth:
        if used + len(p) + 1 > DICT_MAX - len(SEED):
            break
        out.append(p)
        used += len(p) + 1
    data = SEED + b"\n".join(reversed(out))
    if not out:
        return None
    return db.execute("insert into dicts(data) values (?)", (data[-DICT_MAX:],)).lastrowid


def repack(db):
    saved = 0
    for h, d, z in db.execute("select h, d, z from blobs").fetchall():
        data = get_blob(db, h)
        nd, nz = encode(db, data)
        if len(nz) < len(z):
            db.execute("update blobs set d = ?, z = ? where h = ?", (nd, nz, h))
            saved += len(z) - len(nz)
    newest = newest_dict(db)[0]
    db.execute("delete from dicts where id != ? and id not in (select distinct d from blobs where d is not null and d > 0)", (newest,))
    return saved


def cmd_train(db, a):
    db.execute("begin immediate")
    did = train(db)
    if did is None:
        db.execute("commit")
        print("too little mail to learn from yet")
        return
    saved = repack(db)
    db.execute("commit")
    db.execute("vacuum")
    print("dictionary %d; bodies are %s smaller" % (did, size(saved)))


def named_bodies(db):
    """The bodies that mail still needs: those of the messages there are, and every one that these name as blob:KEY, in a subject or in a body."""
    every = [r[0] for r in db.execute("select h from blobs")]
    keep = {r[0] for r in db.execute("select distinct h from msgs where h is not null")}
    texts = [r[0].encode() for r in db.execute("select subj from msgs")]
    look = list(keep)
    while True:
        texts += [get_blob(db, h) for h in look]
        keys = {k.decode() for t in texts for k in re.findall(rb"blob:([0-9a-f]{4,%d})" % (HASH_BYTES * 2), t)}
        look = [h for h in every if h not in keep and any(h.hex().startswith(k) for k in keys)]
        if not look:
            return keep
        keep.update(look)
        texts = []


def cmd_gc(db, a):
    cut = int(time.time()) - a.days * 86400
    db.execute("begin immediate")
    # A message opened before times were kept says 1: for that one, when it was sent counts.
    aged = "((read > 1 and read < ?) or (read = 1 and ts < ?)) and id not in (select msg from tasks where state in ('open', 'cleaned'))"     # a task in flight is kept
    old = [r[0] for r in db.execute("select id from msgs where " + aged, (cut, cut))]
    for mid in old:
        db.execute("delete from words where rowid = ?", (mid,))
        db.execute("delete from marks where msg = ?", (mid,))
        db.execute("delete from tasks where msg = ?", (mid,))
    db.execute("delete from msgs where " + aged, (cut, cut))
    gone = 0
    if a.blobs:
        keep = named_bodies(db)
        for (h,) in db.execute("select h from blobs").fetchall():
            if h not in keep:
                gone += db.execute("delete from blobs where h = ?", (h,)).rowcount
    db.execute("commit")
    db.execute("vacuum")
    print("%d messages removed, %d bodies removed, file %s" % (len(old), gone, size(os.path.getsize(db_path()))))


def cmd_serve(db, a):
    db.close()
    import view
    view.serve(a.port, sys.modules[__name__])


def parser():
    who = argparse.ArgumentParser(add_help=False)       # before or after the command
    who.add_argument("--as", dest="me", metavar="NAME", default=argparse.SUPPRESS, help="who you are: NAME or PROJECT/NAME@BRANCH (or set POST_ID)")
    who.add_argument("--project", metavar="NAME", default=argparse.SUPPRESS, help="the project you work in (or set POST_PROJECT); without one: general")
    who.add_argument("--branch", metavar="NAME", default=argparse.SUPPRESS, help="the branch you work on, if your inbox is for that branch only (or set POST_BRANCH)")
    p = argparse.ArgumentParser(prog="post", parents=[who], description="A small, fast mailbox for AI sessions on one machine.")
    subs = p.add_subparsers(dest="cmd", metavar="COMMAND")
    subs.required = True

    class S:
        @staticmethod
        def add_parser(name, **kw):
            return subs.add_parser(name, parents=[who], **kw)
    s = S

    c = s.add_parser("send", help="send a message")
    c.add_argument("to", help="NAME, or PROJECT/NAME@BRANCH for an inbox elsewhere")
    c.add_argument("subject", help="one line that says what it is about")
    c.add_argument("body", nargs="?", help="the rest; - reads it from standard input")
    c.add_argument("-f", "--file", help="take the body from a file")
    c.add_argument("-k", "--kind", choices=KINDS)
    c.add_argument("-r", "--re", type=int, metavar="ID", help="the message this answers")
    c.add_argument("--new", action="store_true", help="make the receiver's inbox if there is none yet")
    c.add_argument("-c", "--commit", help="with -k ready or -k result: the commit it is about")
    c.add_argument("-o", "--outcome", help="with -k result: pass, fail or info")
    c.add_argument("--role", help="from the owner's inbox: the role this result stands for")
    c.add_argument("-t", "--task", help="the planner's task a ready belongs to (Swift program only)")
    c.set_defaults(run=cmd_send)

    c = s.add_parser("inbox", help="one line for each new message")
    c.add_argument("-a", "--all", action="store_true", help="read ones too")
    c.add_argument("-n", type=int, default=30)
    c.set_defaults(run=cmd_inbox)

    c = s.add_parser("get", help="read a message, which marks it read")
    c.add_argument("id", type=int)
    c.add_argument("-l", "--lines", metavar="FROM-TO", help="only these lines of the body")
    c.add_argument("--peek", action="store_true", help="leave it unread")
    c.set_defaults(run=cmd_get)

    c = s.add_parser("thread", help="a message with what it answers and its answers, one line each")
    c.add_argument("id", type=int)
    c.set_defaults(run=cmd_thread)

    c = s.add_parser("put", help="keep a file or standard input once, and get its key")
    c.add_argument("file", help="a path, or - for standard input")
    c.set_defaults(run=cmd_put)

    c = s.add_parser("cat", help="what a key names: blob:KEY, blob:KEY#FROM-TO, git:REPO@COMMIT:PATH#FROM-TO")
    c.add_argument("key")
    c.add_argument("-l", "--lines", metavar="FROM-TO")
    c.set_defaults(run=cmd_cat)

    c = s.add_parser("find", help="messages that have all these words")
    c.add_argument("words", nargs="+")
    c.add_argument("-n", type=int, default=10)
    c.add_argument("-a", "--all", action="store_true", help="in every project")
    c.set_defaults(run=cmd_find)

    c = s.add_parser("who", help="the inboxes of your project")
    c.add_argument("-a", "--all", action="store_true", help="of every project")
    c.set_defaults(run=cmd_who)

    def roles(name):
        import post_roles
        return getattr(post_roles, name)
    c = s.add_parser("join", help="your inbox holds that role (code, test, review, ...) from now on")
    c.add_argument("role")
    c.add_argument("--roles", help="the roles file, if not post-roles.json at the top of the repository")
    c.set_defaults(run=lambda db, a: roles("cmd_join")(db, a, me(db, a)))

    c = s.add_parser("status", help="where each required role stands on a commit; ends with 1 until all have passed")
    c.add_argument("commit", nargs="?")
    c.add_argument("--roles")
    c.set_defaults(run=lambda db, a: roles("cmd_status")(db, a))

    c = s.add_parser("roles", help="the project's roles file; --init writes one, --hook makes git check each commit")
    c.add_argument("--init", action="store_true")
    c.add_argument("--hook", action="store_true")
    c.add_argument("--roles")
    c.set_defaults(run=lambda db, a: roles("cmd_roles")(db, a))

    c = s.add_parser("check-commit", help="what that hook runs: refuses files outside the committing session's role")
    c.add_argument("--roles")
    c.add_argument("--role")
    c.set_defaults(run=lambda db, a: roles("cmd_check_commit")(db, a))

    c = s.add_parser("check-branch", help="what the branch hooks run: a session moves a protected branch only to a commit that passed")
    c.add_argument("words", nargs="*")
    c.add_argument("--roles")
    c.add_argument("--role")
    c.set_defaults(run=lambda db, a: roles("cmd_check_branch")(db, a))

    c = s.add_parser("here", help="the project and branch of the folder you are in")
    c.set_defaults(run=cmd_here)

    c = s.add_parser("wait", help="end when there is mail (run it in the background to be woken)")
    c.add_argument("--timeout", type=float, default=0, help="seconds; 0 waits for as long as it takes")
    c.add_argument("--every", type=float, default=1.0, help="seconds between looks")
    c.set_defaults(run=cmd_wait)

    c = s.add_parser("stats", help="how much there is and how much room it takes")
    c.set_defaults(run=cmd_stats)

    c = s.add_parser("train", help="learn a dictionary from the mail there is, and pack every body again")
    c.set_defaults(run=cmd_train)

    c = s.add_parser("gc", help="remove read messages older than some days")
    c.add_argument("--days", type=int, default=14)
    c.add_argument("--blobs", action="store_true", help="also bodies that no message has or names as blob:KEY any more (a key from `put` that no mail names stops working)")
    c.set_defaults(run=cmd_gc)

    c = s.add_parser("serve", help="a page to watch the mail on")
    c.add_argument("--port", type=int, default=8791)
    c.set_defaults(run=cmd_serve)
    return p


TAKES_A_VALUE = {"--as", "--project", "--branch", "-f", "--file", "-k", "--kind", "-r", "--re", "-l", "--lines", "-n", "--timeout", "--every", "--days", "--port", "-c", "--commit", "-o", "--outcome", "--role", "--roles", "-t", "--task"}


def options_first(argv):
    """argparse wants an optional last word (the body) after every option; nobody writes it that way."""
    options, words, i = [], [], 0
    while i < len(argv):
        w = argv[i]
        if w == "--":
            words += argv[i + 1:]
            break
        if w.startswith("-") and w != "-" and not re.fullmatch(r"-\d+", w):
            options.append(w)
            if w in TAKES_A_VALUE and i + 1 < len(argv):
                i += 1
                options.append(argv[i])
        else:
            words.append(w)
        i += 1
    return words[:1] + options + (["--"] + words[1:] if len(words) > 1 else [])


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    a = parser().parse_args(options_first(argv))
    try:
        a.home = home_of(a)
        db = connect()
        return a.run(db, a) or 0
    except Fail as e:
        sys.stderr.write("post: %s\n" % e)
        return 1
    except BrokenPipeError:
        return 0
    except OSError as e:
        # A file that is not there or can't be read: said in one line, as every other mistake is.
        sys.stderr.write("post: %s%s\n" % (e.strerror or e, ": " + str(e.filename) if e.filename else ""))
        return 1
    return 0


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
    sys.exit(main())

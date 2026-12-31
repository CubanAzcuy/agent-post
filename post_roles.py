"""Roles in the Python fall-back: the same commands, words and tables as swift/Sources/post/Roles.swift. ROLES.md says why.
The planner (task, done, plan) is in the Swift program only."""
import json
import os
import re
import subprocess
import sys

_m = sys.modules.get("__main__")
if not hasattr(_m, "HASH_BYTES"):       # not run as the program: the tests, or another script
    import post as _m
Fail, GENERAL, NAME, age, find_agent, full = _m.Fail, _m.GENERAL, _m.NAME, _m.age, _m.find_agent, _m.full

OWNER = "robert"
ROLES_FILE = "post-roles.json"
OUTCOMES = ["pass", "fail", "info", "waive"]
UNREPORTING = ["code", "plan"]
STARTER = """{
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


def git_word(*words):
    try:
        r = subprocess.run(["git", "--no-optional-locks"] + list(words), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL)
    except OSError:
        return ""
    return r.stdout.decode(errors="replace").strip() if r.returncode == 0 else ""


def quoted(s):
    return repr(s)


class RolesFile:
    def __init__(self):
        self.path, self.required, self.limits, self.protected, self.rules, self.roles = None, ["test", "review"], [], [], [], {}


def roles_file(named=None):
    path = named or os.environ.get("POST_ROLES")
    if not path:
        top = git_word("rev-parse", "--show-toplevel")
        path = top + "/" + ROLES_FILE if top else None
    if not path or not os.path.exists(path):
        if named:
            raise Fail("no such roles file: " + named)
        return RolesFile()
    try:
        with open(path, "rb") as f:
            j = json.load(f)
    except ValueError:
        j = None
    if not isinstance(j, dict):
        raise Fail("the roles file is not a JSON object: " + path)
    f = RolesFile()
    f.path = path

    def texts(v):
        return isinstance(v, list) and all(isinstance(x, str) for x in v)
    if "required" in j:
        if not texts(j["required"]):
            raise Fail('"required" is a list of role names: ' + path)
        f.required = j["required"]
    for key in ("protected", "rules"):
        if key in j:
            if not texts(j[key]):
                raise Fail('"%s" is a list of texts: %s' % (key, path))
            setattr(f, key, j[key])
    limits = j.get("limits") if isinstance(j.get("limits"), dict) else {}
    f.limits = [(k, float(v)) for k, v in sorted(limits.items()) if isinstance(v, (int, float)) and not isinstance(v, bool)]
    for name, v in (j.get("roles") if isinstance(j.get("roles"), dict) else {}).items():
        if not re.fullmatch(NAME, name) or not isinstance(v, dict) or not texts(v.get("write")):
            raise Fail('each role is NAME: {"write": [PATHS]}: %s in %s' % (quoted(name), path))
        f.roles[name] = v["write"]
    for r in f.required:
        if f.roles and r not in f.roles:
            raise Fail('"required" names %s, which is not under "roles": %s' % (r, path))
    return f


def fits(path, pattern):
    """A path pattern as the roles file writes it: ** is any folders, * anything inside one folder, ? one character."""
    out, i = "", 0
    while i < len(pattern):
        c = pattern[i]
        if c == "*":
            if pattern[i + 1:i + 2] == "*":
                i += 1
                if pattern[i + 1:i + 2] == "/":
                    i += 1
                    out += "(?:.*/)?"
                else:
                    out += ".*"
            else:
                out += "[^/]*"
        elif c == "?":
            out += "[^/]"
        else:
            out += re.escape(c)
        i += 1
    return re.fullmatch(out, path, re.S) is not None


def commit_name(given):
    text = given.strip().lower()
    known = git_word("rev-parse", "--verify", "--quiet", given + "^{commit}")
    if re.fullmatch("[0-9a-f]{40}", known):
        return known
    if not re.fullmatch("[0-9a-f]{7,40}", text):
        raise Fail("a commit is 7 to 40 hex digits, or a name this folder's repository knows: " + quoted(given))
    return text


def role_of(db, agent):
    r = db.execute("select role from roles where agent = ?", (agent,)).fetchone()
    return r[0] if r else None


def is_owner(db, agent):
    return db.execute("select 1 from agents where id = ? and project = ? and branch = '' and name = ?", (agent, GENERAL, OWNER)).fetchone() is not None


def mark_for(db, src, kind, commit, outcome, for_role):
    """What a ready or a result says about a commit, checked against who sends it. None for every other kind."""
    if kind not in ("ready", "result"):
        if commit is not None or outcome is not None or for_role is not None:
            raise Fail("--commit, --outcome and --role go with -k ready or -k result")
        return None
    if commit is None:
        raise Fail("a %s names its commit: -c COMMIT. A result belongs to one commit, never to a branch" % kind)
    sha, mine = commit_name(commit), role_of(db, src)
    if kind == "ready":
        if outcome is not None or for_role is not None:
            raise Fail("a ready has no outcome: the other roles send those, with -k result")
        if mine != "code":
            raise Fail("a ready comes from an inbox that holds the role code" + (", and this one holds %s" % mine if mine else ": post --as NAME join code"))
        return sha, "code", "ready"
    if outcome not in OUTCOMES:
        raise Fail("a result says how it went: -o pass, -o fail or -o info (numbers and notes that decide nothing)")
    if is_owner(db, src):
        if not for_role or not re.fullmatch(NAME, for_role):
            raise Fail("the owner's result says which role it stands for: --role ROLE")
        return sha, for_role, outcome
    if for_role is not None:
        raise Fail("only the owner's inbox (%s) speaks for another role" % OWNER)
    if outcome == "waive":
        raise Fail("only the owner's inbox (%s) waives a role for a commit" % OWNER)
    if mine is None:
        raise Fail("a result comes from an inbox that holds a role: post --as NAME join ROLE")
    if mine in UNREPORTING:
        raise Fail("an inbox that holds %s does not report results: it would be marking its own work" % mine)
    return sha, mine, outcome


def brief_file(role):
    places = [p for p in [os.environ.get("POST_HOME", "")] if p]
    d = os.path.dirname(os.path.realpath(__file__))
    for _ in range(5):
        places.append(d)
        d = os.path.dirname(d)
    for p in places:
        if os.path.exists(p + "/roles/" + role + ".md"):
            return p + "/roles/" + role + ".md"
    return None


def cmd_join(db, a, agent):
    if not re.fullmatch(NAME, a.role):
        raise Fail("not a role: %s" % quoted(a.role))
    if True:
        db.execute("insert into roles(agent, role) values (?, ?) on conflict(agent) do update set role = excluded.role", (agent, a.role))
    print("%s holds the role %s" % (full(*db.execute("select project, branch, name from agents where id = ?", (agent,)).fetchone(), None), a.role))
    try:
        f = roles_file(a.roles)
    except Fail:
        f = None
    if f and f.path:
        if a.role in f.roles:
            print("it changes no files: it reads and reports" if not f.roles[a.role] else "it may change: " + ", ".join(f.roles[a.role]))
        else:
            print("note: %s has no role called %s" % (ROLES_FILE, a.role))
    brief = brief_file(a.role)
    if brief:
        print("its instructions: " + brief)


PICK = ("select k.msg, k.sha, k.role, k.outcome, m.ts, a.project, a.branch, a.name from marks k join msgs m on m.id = k.msg "
        "join agents a on a.id = m.src join agents b on b.id = m.dst ")
SAME = "(k.sha like ? || '%' or ? like k.sha || '%')"
WORDS = {"pass": "passed", "fail": "failed", "info": "reported", "waive": "waived"}


def standing(db, sha, required, project):
    """Where each role stands on one commit: the ready, and (role, word, passed, detail) for each."""
    scope, place = ("", []) if project is None else (" and (a.project = ? or b.project = ?)", [project, project])
    here = db.execute(PICK + "where " + SAME + scope + " order by k.msg", [sha, sha] + place).fetchall()
    ready = next((r for r in reversed(here) if r[3] == "ready"), None)
    names = list(required)
    for r in here:
        if r[3] != "ready" and r[2] not in names:
            names.append(r[2])

    def by(r):
        return "#%d by %s %s ago" % (r[0], full(r[5], r[6], r[7], project or GENERAL), age(r[4]))
    out = []
    for role in names:
        extra = "" if role in required else " (not required)"
        r = next((x for x in reversed(here) if x[2] == role and x[3] != "ready"), None)
        if r:
            out.append((role, WORDS.get(r[3], r[3]), r[3] != "fail", by(r) + extra))
            continue
        r = db.execute(PICK + "where k.role = ? and k.outcome != 'ready' and not " + SAME + scope + " order by k.msg desc limit 1", [role, sha, sha] + place).fetchone()
        if r:
            out.append((role, "stale", False, "its last result is for %s, another commit: %s" % (r[1][:10], by(r))))
            continue
        holders = [full(p, b, n, project or GENERAL) for p, b, n in db.execute(
            "select a.project, a.branch, a.name from roles r join agents a on a.id = r.agent where r.role = ?" + ("" if project is None else " and a.project = ?") + " order by a.seen desc",
            [role] + ([] if project is None else [project]))]
        out.append((role, "waiting", False, "nobody has joined as %s" % role if not holders else "on " + ", ".join(holders)))
    return ready, out


def passed_for(db, sha, required, project):
    mine = [r for r in standing(db, sha, required, project)[1] if r[0] in required]
    return all(r[2] for r in mine), [r[0] for r in mine if r[1] == "failed"], [r[0] for r in mine if not r[2] and r[1] != "failed"]


def cmd_status(db, a):
    """Prints where a commit stands. 0 when every required role has passed it, 1 until then."""
    project = None if a.home[0] == GENERAL else a.home[0]
    f = roles_file(a.roles)
    if a.commit:
        sha = commit_name(a.commit)
    else:
        scope = "where " if project is None else "join msgs m on m.id = k.msg join agents s on s.id = m.src join agents d on d.id = m.dst where (s.project = ? or d.project = ?) and "
        last = db.execute("select k.sha from marks k " + scope + "k.outcome = 'ready' order by k.msg desc limit 1", [] if project is None else [project, project]).fetchone()
        if last is None:
            raise Fail("no commit has been sent as ready yet: name one, post status COMMIT")
        sha = last[0]
    ready, roles = standing(db, sha, f.required, project)
    if ready and len(ready[1]) > len(sha):
        sha = ready[1]
    print("commit %s  %s" % (sha[:12], "ready #%d by %s %s ago" % (ready[0], full(ready[5], ready[6], ready[7], project or GENERAL), age(ready[4])) if ready else "never sent as ready"))
    width = max([len(r[0]) for r in roles] or [0])
    for role, word, _, detail in roles:
        print("  %s  %s %s" % (role.ljust(width), word.ljust(8), detail))
    left = [r[0] for r in roles if r[0] in f.required and not r[2]]
    print("no role is required" if not f.required else "every required role has passed this commit" if not left else "not yet: " + ", ".join(left))
    return 0 if not left else 1


def launcher():
    return os.path.join(os.path.dirname(os.path.realpath(__file__)), "post")


def cmd_roles(db, a):
    top = git_word("rev-parse", "--show-toplevel")
    if a.init:
        if not top:
            raise Fail("this folder is in no git repository")
        path = top + "/" + ROLES_FILE
        if os.path.exists(path):
            raise Fail("there is one already: " + path)
        with open(path, "w") as f:
            f.write(STARTER)
        print("wrote %s: change the paths to this project's, then `post roles --hook`" % path)
        return
    if a.hook:
        if not top:
            raise Fail("this folder is in no git repository")
        hooks = git_word("rev-parse", "--path-format=absolute", "--git-common-dir") + "/hooks"
        os.makedirs(hooks, exist_ok=True)
        wanted = []
        if roles_file(a.roles).protected:
            for name in ("pre-merge-commit", "pre-push", "reference-transaction"):
                wanted.append((name, 'check-branch %s "$@"' % name, "Refuses a session that moves a protected branch to a commit the required roles have not passed"))
        wanted.append(("pre-commit", "check-commit", "Refuses a commit with files outside the committing session's role"))
        for name, line, why in wanted:
            path = hooks + "/" + name
            if os.path.exists(path):
                with open(path, errors="replace") as f:
                    there = f.read()
                if " " + line.split(" ")[0] in there and name != "pre-commit":
                    print("%s is there already" % path)
                    continue
                text = "there is a %s hook already; add this line to it yourself: %s %s || exit 1    (%s)" % (name, launcher(), line, path)
                if name == "pre-commit":
                    raise Fail(text)
                print("note: " + text)
                continue
            with open(path, "w") as f:
                f.write('#!/bin/sh\n# %s (%s). Put there by `post roles --hook`.\nexec "%s" %s\n' % (why, ROLES_FILE, launcher(), line))
            os.chmod(path, 0o755)
            print("wrote " + path)
        elsewhere = git_word("config", "--get", "core.hooksPath")
        if elsewhere:
            print("note: git takes its hooks from %s here, so each of these runs only if the hook of the same name there calls the repository's own" % elsewhere)
        return
    f = roles_file(a.roles)
    project = None if a.home[0] == GENERAL else a.home[0]
    print("roles file: " + f.path if f.path else "no %s in this repository (`post roles --init` writes one): test and review are required, and no paths are checked" % ROLES_FILE)
    print("required: " + (", ".join(f.required) if f.required else "none"))
    if f.limits:
        print("limits: " + ", ".join("%s %s" % (k, int(v) if v == round(v) else v) for k, v in f.limits))
    held = db.execute("select r.role, a.project, a.branch, a.name from roles r join agents a on a.id = r.agent" + ("" if project is None else " where a.project = ?") + " order by r.role, a.seen desc",
                      [] if project is None else [project]).fetchall()
    names = sorted(f.roles)
    for r in held:
        if r[0] not in names:
            names.append(r[0])
    for role in names:
        who = [full(r[1], r[2], r[3], project or GENERAL) for r in held if r[0] == role]
        write = ("changes nothing" if not f.roles[role] else "may change " + ", ".join(f.roles[role])) if role in f.roles else ("" if f.path is None else "not in the roles file")
        print("  %s: %s" % (role, "; ".join(x for x in [write, "held by " + ", ".join(who) if who else "held by nobody"] if x)))


def complain(text):
    sys.stderr.write(text + "\n")


def cmd_check_branch(db, a, hook=None):
    """May this session move a protected branch there? A person, with no name set, is not asked. 0 when it may."""
    f = roles_file(a.roles)
    if not f.path or not f.protected:
        return 0
    if a.home[2] is None and not (getattr(a, "role", None) or os.environ.get("POST_ROLE")):
        return 0
    words = getattr(a, "words", [])
    hook = hook or (words[0] if words else "pre-commit")
    project = None if a.home[0] == GENERAL else a.home[0]

    def refuse(branch, why):
        complain("post: the branch %s is protected (%s): %s" % (branch, f.path, why))
        complain("post: work on a branch of your own, send the commit as ready, and move %s to it when `post status` says every required role has passed." % branch)
        return 1

    def not_passed(sha):
        ok, failed, waiting = passed_for(db, sha, f.required, project)
        return None if ok else "the commit %s has not passed: %s" % (sha[:10], ", ".join([x + " failed" for x in failed] + [x + " waiting" for x in waiting]))

    def gone(sha):
        return set(sha) == {"0"}
    if hook in ("pre-commit", "pre-merge-commit"):
        branch = git_word("branch", "--show-current")
        return refuse(branch, "a session does not commit or merge on it") if branch in f.protected else 0
    if hook in ("pre-push", "reference-transaction"):
        if hook == "reference-transaction" and words[1:2] != ["prepared"]:
            return 0
        for line in sys.stdin.read().split("\n"):
            l = line.split(" ")
            if hook == "pre-push" and len(l) == 4:
                new, ref, moved = l[1], l[2], True
            elif hook == "reference-transaction" and len(l) == 3:
                new, ref, moved = l[1], l[2], l[0] != l[1] or gone(l[1])
            else:
                continue
            if not ref.startswith("refs/heads/") or ref[11:] not in f.protected or not moved:
                continue
            if gone(new):
                return refuse(ref[11:], "a session does not delete it")
            why = not_passed(new)
            if why:
                return refuse(ref[11:], why)
        return 0
    raise Fail("check-branch is asked by a git hook: pre-commit, pre-merge-commit, pre-push or reference-transaction")


def cmd_check_commit(db, a):
    """The hook's question: may the session that commits change these files? 0 when it may, or when nothing says who it is."""
    f = roles_file(a.roles)
    if not f.path or not f.roles:
        return 0
    role = a.role or os.environ.get("POST_ROLE")
    if not role and a.home[2] is not None:
        agent = find_agent(db, a.home[0], a.home[1], a.home[2])
        role = role_of(db, agent) if agent is not None else None
    if cmd_check_branch(db, a, hook="pre-commit"):
        return 1
    if not role:
        return 0
    if role not in f.roles:
        raise Fail("%s has no role called %s" % (ROLES_FILE, role))
    write = f.roles[role]
    r = subprocess.run(["git", "--no-optional-locks", "diff", "--cached", "--name-only", "-z"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if r.returncode != 0:
        raise Fail("git could not list what is being committed")
    outside = [p for p in r.stdout.decode(errors="replace").split("\0") if p and not any(fits(p, w) for w in write)]
    if not outside:
        return 0
    complain("post: the role %s may not change: %s%s" % (role, ", ".join(outside[:12]), " and %d more" % (len(outside) - 12) if len(outside) > 12 else ""))
    complain("post: %s  (%s). Ask the session that owns those files, by mail." % ("it changes no files" if not write else "it may change: " + ", ".join(write), f.path))
    return 1

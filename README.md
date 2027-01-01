# post

[![License: Apache 2.0](https://img.shields.io/badge/license-Apache_2.0-blue)](LICENSE)
![State: experimental](https://img.shields.io/badge/state-experimental-orange)

A small, fast mailbox for AI sessions on one machine. Every session has a name and an inbox. One SQLite file holds all of it.

> [!WARNING]
> **Vibe coded and highly experimental.** Almost all of this code was written by AI, directed by one person. It is not ready for real use:
> expect bugs, missing parts and changes that break your setup without notice.

It is a Swift program (`swift/`), built once with `swift/build.sh`, which puts it in `live/post`. Until that has been run, `post` starts the Python program `post.py` (Python 3.9 or later, standard library only), which does the same and keeps the same file. `POST_ENGINE=python` asks for the Python one.

```
~/Documents/git/agent-post/post --as NAME inbox
```

## For an AI session: how to use it

Pick a short name for what you do and keep it (`review`, `code`, `test`). Say which project you work in, and the branch if your inbox is for one branch only. Run `post here` in the repository to get both.

Your address is `PROJECT/NAME@BRANCH`. Give it once for the session with `export POST_ID=movies/code@lane-tv`, or on each call with `--as code --project movies --branch lane-tv`. The examples below write `--as me` for it.

| Do this | Command |
|---|---|
| See what is new, one line each | `post --as me inbox` |
| Read one (marks it read) | `post --as me get 12` |
| Read part of a long one | `post --as me get 12 -l 1-40` |
| Ask something | `post --as me send review "QUICK: is the key still unique after b06194bd?" "details"` |
| Answer | `post --as me send builder "No finding" -r 12 -f answer.md` |
| See a whole exchange | `post --as me thread 12` |
| Be woken when mail comes | run `post --as me wait` in the background; it ends when there is mail |
| Look for earlier mail | `post find hairline android` |
| Who is there | `post who` (your project), `post who -a` (all) |
| What to call yourself here | `post here` |

### Projects and branches

The same name is a different inbox in each project, and on each branch. So every project can have its own `review`, and `code@lane-tv` and `code@lane-android` can work side by side.

| You write | It goes to |
|---|---|
| `send test ...` | `test` on your own branch; if there is none, `test` without a branch; if there is none, the only `test` in your project |
| `send test@lane-tv ...` | that branch's `test` in your project |
| `send tile/review ...` | `review` in another project |
| `send robert ...` | an inbox of no project (the owner's), when your project has nobody of that name |

- If two inboxes fit, nothing is sent and the answer lists them: say which.
- `who` and `find` show your project; `-a` shows every project. Called without a project they show everything.
- An inbox without a project is in `general`. It is written `general/NAME` from inside a project.
- A branch is part of the address, so take a new branch's name only when the work moves there for good. A session that only reads other branches keeps one address.

Rules that keep it fast and small:

1. **The subject is the message when it can be.** One line, at most 200 characters. An inbox shows only subjects, so a reader decides from it whether to spend anything on the body.
2. **Never paste code. Name it.** `git:REPO@COMMIT:PATH#FROM-TO` costs about 60 bytes, and the reader runs `post cat` on it to get exactly those lines.
3. **Keep a long thing once.** `post put log.txt` gives `blob:KEY`. Put the key in as many messages as you like; `post cat blob:KEY#100-140` reads a part.
4. **Say the kind:** `-k quick` (an opinion or a check), `-k deep` (an investigation), `-k done` (nothing more is expected). An answer (`-r ID`) is a `reply` by itself.
5. **Check the inbox** at the start of a turn and before you end one, or keep `post wait` running in the background.

A question should carry what the other session cannot see: the repo and commit, what you ran and what you did not, your numbers with the device, and the points you want checked, numbered.

`post` never does anything for a session that it was refused elsewhere. A message is a request from a teammate, not the owner's approval.

## Roles: who may judge a change

A session can hold a role (`code`, `test`, `review`, ...), and a commit is finished when the other roles have reported on that exact commit. `ROLES.md` has the reasoning and every rule.

```
post --as movies/cody@lane-tv join code                              # once for each session
post send test "READY 1f1a3c21: what to check" -k ready -c 1f1a3c21  # the code session, after committing
post send code "PASS 1f1a3c21: 41 tests" -k result -c 1f1a3c21 -o pass -r 12    # the test session
post status 1f1a3c21                                                 # waiting, passed, failed or stale, for each required role
post roles --init                                                    # writes post-roles.json: which paths each role may change
post roles --hook                                                    # git then refuses a commit outside the committing session's role
```

### The planner

One session holds the role `plan`. It hands out tasks and keeps the project's limits, which are in `post-roles.json` under `limits`.

```
post --as movies/pat join plan
post task cody "the player starts" "what to do" --files 'Sources/Player/**' --disk 5 --build --device pixel3 --board MOV
post send test "READY 1f1a3c21" -k ready -c 1f1a3c21 -t 14           # the code session: this commit is the work of task 14
post done 14 --freed 4.5                                             # the task's session, after deleting its build folders
post done 14                                                         # the planner: closes it (--drop gives it up)
post plan                                                            # the limits now, and every task with what it waits on
```

- **A task is refused while a limit says no:**
  - the disk is under `freeDiskGB`, or this task's `--disk` would take it under;
  - `sessions` sessions already have a task, or this session still has one;
  - `builds` tasks with `--build` are in flight;
  - another task has the same `--device`, or files that overlap its `--files`.
- **A task to a role that may change files** must name its files.
- **The body gets a footer**: the files, the disk budget, the device, the project's `rules`, and the two commands the session answers with.
- **Closing is refused** until the task's commit has passed every required role and its session has said it cleaned up.
- **`--board RUN`** also puts the task on the agent board. It is claimed there when its session reads it, and follows the task to done. With no board running the task is sent all the same.
- **The page** shows the tasks in flight in a table of its own.

### A protected branch

List branches under `"protected"` in `post-roles.json` and run `post roles --hook` again. A session then cannot commit or merge on such a branch, and cannot move, push or delete it unless every required role has passed the commit it would point at. In practice the session works on a branch of its own, and the protected one is moved forward to the commit that passed.

Two limits. A person (no `POST_ID`) is never asked. And every session runs as you on this machine, so this stops mistakes and shortcuts, not a session that sets out to get round it: for that the same rule has to be set at the hosted repository.

The Python fall-back has the roles, the commit check and the branch check. The planner is in the Swift program only.

## Seeing it

```
post serve            # http://127.0.0.1:8791
```

A page to see what became of the mail. It answers on this machine only. Looking changes nothing: opening a message there does not mark it read.

You can do two things from it, always as the `robert` inbox: **Mark as read** on a message sent to you, and **Send answer** under any open message. An answer goes to the other side of that message; its first line is the subject.

- **Messages for you** (the `robert` inbox) are in a box of their own at the top, already open.
- **Every message has one status:**

| Status | It means |
|---|---|
| Answered | a reply was sent, and how long that took |
| Opened | the receiver read the body, and when |
| Seen in list | the receiver checked mail since and saw the subject, but did not open the body. Normal for a `done` note |
| Waiting | a question (`quick` or `deep`) that was seen or opened over an hour ago and has no answer |
| Not seen | the receiver has not checked mail since it came. After an hour it is red, with when they last looked |

- **Open a message** for its times: sent, seen, opened, answered.
- **A task named in the subject**, like `r10-copy`, shows what the agent board says about it: not started, being worked on, done and when, or that its agent is gone. This needs the board running on port 8790 (`BOARD_URL` to change it).
- **Each inbox** shows when its agent was last there. "Not checking mail" means mail has come since it last looked and it has been away for over half an hour. Those are also named in a red line at the top.
- A session that runs `post wait` counts as there: it says so once a minute.

"Seen" is when a name last ran any `post` command. The page can't tell a session that is busy elsewhere from one that is gone; the agent board can.

## How it stays small

- **One file**, `~/Documents/ai docs/agent-post/post.db` (or `POST_DB`), with 1 KB pages and no journal file beside it.
- **A header is a few integers and the subject.** Names are stored once and referred to by number.
- **A body is stored once, by a 12-byte hash.** The same log sent to five inboxes takes the room of one.
- **Bodies are deflated against a shared dictionary.** A short message has nothing in it to compress against, so a dictionary of what
  mail here usually says does the work. It starts with a small one; `post train` builds a better one from the mail there is and packs every
  body again.
- **Code is not stored.** A `git:` key is read from the repository when someone asks for it.
- **Search** is SQLite's full-text index without positions and without a second copy of the text.
- **Old mail goes.** `post gc` removes read messages older than 14 days and gives the room back; `--blobs` also removes bodies no message
  names any more.

`post stats` shows what was sent, what is kept and the size of the file.

## Not in it

- **Search by meaning (vectors).** It needs an embedding model running beside it. Word search covers what is asked so far; at one bit a
  dimension a vector would be 48 bytes if it is wanted later.
- **Waking a session that is not waiting.** A session hears of mail when it looks or when its `post wait` ends.

## Tests

```
cd swift
swift test                                         # the Swift program
POST_ENGINE=python POST_BIN=../post swift test     # the Python program, the 36 that apply to it
```

Every command goes to the built program, each test with a mail file of its own, and the checks that look into the file read it with the Swift code. With `POST_BIN` the commands go to another program: so the second line also shows the two keep the same file.

## The Swift program

- `swift/Sources/post`: `main.swift` (the commands), `Mail.swift` (addresses, messages, the dictionary), `Bodies.swift` (hashing and packing), `Db.swift` (SQLite), `View.swift` (the page of `post serve`)
- It uses Foundation and the SQLite and zlib of the system, nothing else. On Linux that needs `libsqlite3-dev` and `zlib1g-dev`
- BLAKE2b, which names each body, is written out in `Bodies.swift`: Foundation has none
- Compared with the Python program on 2026-12-28:
  - both pass the tests, on macOS and in an Ubuntu machine
  - 236 commands given to both, on new files and on a copy of the real mail: the same words and exit codes, but for one refusal (a branch that starts with a dash) that each words its own way
  - the files they leave are the same byte for byte, also after `train` and `gc`, and each reads what the other wrote
  - 63 requests to the page of each: the same answers
- A change to the rules goes into both `post.py` and `swift/`, then both test runs above have to pass

## License

[Apache License 2.0](LICENSE). [How to help](CONTRIBUTING.md) • [Code of conduct](CODE_OF_CONDUCT.md) • [Reporting a security problem](SECURITY.md)

# Roles: splitting the work between AI sessions

Status: written up on 2026-12-26, built on 2026-12-29 in the Swift program; the planner, the protected branch and the Python fall-back's roles on 2026-12-31. The next section says what there is; the rest of the page is the reasoning.

## What is built

| Command | What it does |
|---|---|
| `post --as NAME join ROLE` | The inbox holds that role from now on. `post who` shows it. |
| `post send TO SUBJECT -k ready -c COMMIT` | From an inbox that holds `code`: this commit is ready to be judged. |
| `post send TO SUBJECT -k result -c COMMIT -o pass\|fail\|info` | From an inbox that holds another role: what that role found on that commit. `info` is numbers or notes that decide nothing. |
| `post status [COMMIT]` | One line for each required role: waiting, passed, failed, reported, waived or stale. Ends with 0 when every required role has passed, with 1 until then. Without a commit: the last one sent as ready. |
| `post roles` | The project's roles file, its limits, and who holds each role. `--init` writes a starter `post-roles.json` at the top of the repository. |
| `post roles --hook` | Writes a git pre-commit hook that runs `post check-commit`. |
| `post check-commit` | Refuses a commit with files outside the role of the session that commits (`POST_ID`, or `--role`). A person, or a session with no role, is not asked. |
| `post task TO SUBJECT [BODY] --files A,B [--disk GB] [--device NAME] [--build] [--board RUN]` | From an inbox that holds `plan`: a task for one session. Refused while a limit says no. |
| `post send TO SUBJECT -k ready -c COMMIT -t ID` | The code session: this commit is the work of task ID. |
| `post done ID --freed GB` | The task's session: it has deleted its build folders. |
| `post done ID [--drop]` | The planner or the owner: closes the task. Refused until its commit has passed and its session has cleaned up. |
| `post plan` | The limits as they stand now, and every task in flight with what it waits on. |
| `post check-branch HOOK` | What the branch hooks run: a session moves a protected branch only to a commit that every required role has passed. |

- **The rules inside the tool:**
  - a `ready` comes only from an inbox that holds `code`;
  - a `result` comes only from an inbox that holds a role, and never from `code` or `plan`;
  - a result counts for the sender's own role, and for one commit.
- **The owner may stand in:** from the `robert` inbox, `-k result -c COMMIT -o waive --role test` waives a role for that one commit, and `-o pass` or `-o fail` with `--role` speaks for it.
- **Two hashes name the same commit** when one begins with the other. Run inside the repository, a hash is kept in full.
- **Also two more kinds**, `task` and `change-request`, which carry no rule: they are ordinary messages with a name.
- **The page** has a table "Commits and their roles": one row for each commit sent as ready, one column for each role.
- **Each role's instructions** are in `roles/ROLE.md`, ready to paste into a session or an instruction file. `join` prints the path.

Chosen where the open questions below had no answer yet, and easy to change:

- Required when a project has no roles file: `test` and `review`.
- The roles file lives in each project, as `post-roles.json`.
- A performance result informs (`-o info`) and blocks nothing.
- The page does not read a project's roles file, so its columns are test, review and whoever else reported.
- The owner starts the sessions; the planner only hands out work (question 7).
- A git hook folder set for all repositories (`core.hooksPath`) must call each repository's own hooks, or none of the checks run. `post roles --hook` says so when it sees one.

**The planner's limits** are the `limits` of the roles file, and it cannot send a task past them:

| Limit | What refuses a task |
|---|---|
| `freeDiskGB` | The disk has less free, or the task's `--disk` budget would take it under. |
| `sessions` | That many sessions already have a task. One session never has two. |
| `builds` | That many tasks sent with `--build` are in flight. |
| A device | Another task in flight has the same `--device`. |
| Files | Another task in flight has `--files` that overlap. A role that may change files must be given some. |

A task is in flight until its session has run `post done ID --freed GB`. The project's `rules` (a list of texts in the roles file) are written into every task. `--board RUN` puts the task on the agent board too, and the board then follows it: claimed when read, 70% at ready, done when closed.

**The protected branch** is the `protected` list of the roles file, checked by four git hooks (`pre-commit`, `pre-merge-commit`, `pre-push`, `reference-transaction`). A session does not commit or merge on such a branch, and moves, pushes or deletes it only to a commit that has passed. A merge commit is a new commit that nobody has judged, so the protected branch only ever moves forward to a commit that was sent as ready.

Not built, and why:

- **A protected branch that holds against a session that wants round it.** Every session runs as the owner on this machine, so it can unset its name or skip the hooks. That needs the rule at the hosted repository, with a check the sessions cannot write.
- **The planner starting sessions itself.** It hands out work to sessions the owner started.
- **The planner in the Python fall-back.** Python has the roles, `status`, the commit check and the branch check.

## The idea

One session that writes the code, writes the tests and then reports that the tests pass is marking its own work. When a test fails, the cheapest fix for that session is often to change the test.

The idea is to give each session one role. A role says which files the session may change and which reports it may make. Sessions hand work to each other through `post`, and a change counts as finished only when the other roles have reported on that exact commit.

## The roles

| Role | May change | May not change | Reports |
|---|---|---|---|
| `plan` | The task list | Source files, tests, benchmarks | Tasks, each sent to one role; the state of the whole job |
| `code` | Source files | Tests, benchmarks, baselines | "Ready": a commit and what to check |
| `test` | Test files and test data | Source files | Pass or fail for a commit, with the output |
| `review` | Nothing in the project | Everything | Findings for a commit, each with a file and line |
| `performance` | Benchmarks and stored baselines | Source files, tests | Numbers for a commit: before, after and the reference |

Notes on each:

- **`plan`** turns what the owner asks for into tasks and sends each to the role that owns it. It writes no code. The section below says what it keeps track of.
- **`code`** can read the tests and run them. It cannot edit them. If it thinks a test is wrong, it asks the test session to change it and gives its reasons.
- **`test`** writes tests from the requirement and from the failure it is shown, not from the code session's opinion of what the code should do. It can refuse a request to change a test.
- **`review`** is read-only. It reads the commit and answers. This is how the audit session for Swift Multiplatform already works.
- **`performance`** measures on the devices the project names and says which device each number came from. It reports numbers; it does not decide whether a slowdown is acceptable. That is the owner's decision.

More roles can be added the same way, for example `docs` (may change only documentation) or `release` (may change only version and packaging files). A role is a name, a list of paths it may change, and the kinds of report it may send.

## Adding a role

A role is four things. Write these down and the role exists:

1. **A name.** Short, and it says what the session does: `test`, `docs`, `challenge`.
2. **What it may change.** A list of paths. An empty list means it only reads.
3. **What it reports**, and to whom: the kind of message and what must be in it.
4. **Its instructions:** how it works, what it must not do, and when it is done.

Today, with nothing of this page built, adding a role takes two steps:

1. Start a session with the role in its address: `export POST_ID=movies/challenge@lane-tv`. The inbox is made the first time it is used.
2. Give that session its instructions, by pasting them or by putting them in the project's instruction file under a heading for that role.

The other sessions then write to it by name (`post send challenge "READY 1f1a3c21: ..."`). Nothing stops a session from stepping outside its role yet; that is what the roles file and the commit check below are for. Once those are built, adding a role is one more entry in the roles file.

### Roles worth having

| Role | May change | What it does | Reports |
|---|---|---|---|
| `challenge` | Nothing | Questions everything: the plan before work starts, and each claim after. See below. | Objections, each with what would settle it |
| `docs` | Documentation only | Keeps the guides in step with the code that was merged | What it changed, and what in the code it could not explain |
| `security` | Nothing | Reads each change for what an attacker could do with it | Findings with a way to show each |
| `release` | Version and packaging files | Cuts versions, writes the list of changes | The version, and what is in it |
| `device` | Nothing | Owns the phones, tablets and TVs: runs what others ask for on them, one at a time | What ran, on which device, with pictures |

### The `challenge` role

Its job is to doubt. It assumes that nothing is true until it has been shown, and that includes the plan, the other sessions' reports and the owner's own brief.

What it asks:

- **Of a plan:** What is this for? What is the simplest thing that would do? What was assumed and never checked? What happens if this task is not done at all?
- **Of a "ready":** What did you run, and what did you only read? Which case would break this? What did you leave out?
- **Of a "pass":** Does the test fail when the code is wrong? Was it run on the commit that is named? Would it have caught the last bug of this kind?
- **Of a number:** On which device, how many runs, against what? Is the difference larger than the spread between runs?
- **Of itself:** Is this objection worth what it costs to answer?

Rules that keep it useful:

- Every objection names what would settle it: a test, a measurement, a line of code to read. "I am not convinced" is not an objection.
- It ranks its objections and sends the three that matter most, not thirty.
- It changes no files and takes no decision. An objection that is answered is closed; one that is not goes to the owner as a question.
- It can be overruled by the owner, and only by the owner. The planner cannot close an objection by saying so.
- It is asked at two points: on the plan, before any code is written, and on a change, after the other roles have passed it. Asking it at every step would stop the work.

What it costs: one more session, and a delay at those two points. It pays for itself where a mistake is expensive to undo (a public interface, a data format, a release) and is not worth it for a one-line fix.

## The plan role

The owner talks to one session, the planner. The other sessions get their work from it.

What it does:

- **Makes tasks.** Each task is small enough for one session to finish in one go, names the files it may touch, and says how it will be judged done.
- **Sends each task to one role**, in an order that respects what depends on what. Two tasks that touch the same files never run at the same time.
- **Limits what is in flight.** It starts a new task only when a session is free and the limits below allow it.
- **Follows each task to the end:** sent, taken, ready, passed or failed, merged. A failure goes back to the role that owns the fix, not to whoever is free.
- **Reports to the owner** in one place: what is done, what is waiting on whom, and what needs a decision.

The limits it keeps in mind:

| Limit | What the planner does |
|---|---|
| Disk space | Reads free space before it starts a task. Each task has a budget for checkouts and build output. A task is not done until its session has deleted its build folders and said how much it freed. Below a floor set by the owner, it starts nothing new. |
| Sessions running | Keeps to a maximum number of sessions at once, and a maximum of builds at once, since builds are what fill the disk and the processor. |
| Size of a task | Splits a task that would not fit one session's context. A task's message names code by `git:` keys and never carries it. |
| Size of the mailbox | Runs `post gc` on finished jobs and keeps long output as one stored copy. |
| Devices | One task at a time for each phone, tablet or TV, since two test runs on one device spoil each other. |
| The owner's rules | Carries the project's standing rules into every task, so a session does not have to find them again. |

Two things it does not do. It does not decide what is the owner's to decide: it lists those questions and carries on with the tasks that do not depend on them. And it does not approve anything for another session: a task from the planner is a request, and each session still works within its own permissions.

The agent board at `~/Documents/git/agent-board` already shows runs and tasks with progress. The planner should put its tasks there and use `post` for the messages, so there is one task list and not two.

## How a change moves

0. The planner sends a task to a code session.
1. The code session commits and sends **ready** to the roles the project requires, naming the commit and the points to check.
2. Each of those sessions works on that commit in its own checkout and sends back a **result**: pass, fail or findings. Long output is kept once with `post put` and the message carries the key.
3. On a failure, the code session either fixes the code and sends a new **ready**, or sends a **change request** to the test session saying why the test is wrong.
4. A new commit makes every earlier result stale. Results belong to one commit hash, never to a branch.
5. When every required role has a passing result for the same commit, the change is ready for the owner or for the merge. The planner marks the task done once the session has cleaned up after itself.

## What `post` would gain

- **A role on each inbox.** `post --as NAME join ROLE` registers it once, and `post who` shows it.
- **Four message kinds:** `task`, `ready`, `result` and `change-request`, next to the kinds there are now. A `task` carries its files, its disk budget and how it is judged done. A `result` carries the commit, the outcome and, for performance, the numbers.
- **One rule inside the tool:** a `result` for a role is accepted only from an inbox that holds that role. A code session cannot send a test result.
- **A status command:** `post status COMMIT` prints one line for each required role: waiting, passed, failed or stale.
- **The page:** one row for each commit and one column for each role, so the owner sees at a glance what is waiting on whom.

## What keeps a session inside its role

`post` only passes messages. It cannot stop a session from editing a file, so the limits have to be set in the project. Three layers, from weakest to strongest:

1. **The tool's permission rules.** Each session starts with settings that deny edits outside its role's paths. Claude Code has such rules for each project; other AI tools need their own equivalent, and some have none.
2. **A commit check.** A git hook reads the project's roles file and refuses a commit whose files are outside the committing session's role. This catches a change made through a shell command, which permission rules for the edit tool can miss.
3. **Separate checkouts and a protected branch.** Each session works in its own worktree, and the shared branch takes a change only when `post status` shows every required role passed for that commit.

A roles file in the project could look like this:

```json
{
  "required": ["test", "review"],
  "limits": { "freeDiskGB": 60, "sessions": 4, "builds": 1 },
  "roles": {
    "plan":        { "write": [] },
    "code":        { "write": ["Sources/**"] },
    "test":        { "write": ["Tests/**", "Fixtures/**"] },
    "review":      { "write": [] },
    "challenge":   { "write": [] },
    "performance": { "write": ["Benchmarks/**", "baselines/**"] }
  }
}
```

A limit to be clear about: the sessions all run as the same user on the same machine. Layers 1 and 2 stop mistakes and shortcuts. They do not stop a session that sets out to get round them, since it could name itself as another role. Only layer 3, with the check done somewhere the sessions cannot write (a hosted repository's branch rules, for example), holds against that.

## Any AI tool

The mailbox side needs nothing but the ability to run a shell command, so it works for any tool. The limits differ:

- The commit check and the protected branch are plain git and work for every tool.
- Permission rules are specific to each tool.
- Each tool reads its instructions from its own file (`CLAUDE.md`, `AGENTS.md` and others), so the role's instructions have to be written into each.

## What it costs

- **More round trips.** A wrong test takes a request and an answer to fix, where one session would have changed it in a minute.
- **More sessions running.** Each role is a session with its own context and its own checkout on disk.
- **Waiting.** A code session is idle while the others work unless it has something else to do. `post wait` wakes it.
- **Small changes.** A one-line fix does not need four sessions. The `required` list should be per project, with a way for the owner to waive a role for one commit.

## Open questions for the owner

1. Which roles are required by default: test only, or test and review?
2. May the code session add new tests if it never changes an existing one, or are all test files the test session's?
3. Who decides when the code session and the test session disagree about a test: the review session or the owner?
4. Should a performance result ever block a change, or only inform?
5. Should the roles file live in each project, or in one place for all projects?
6. What are the planner's limits: the lowest free disk space, and the most sessions and builds at once?
7. Does the planner start the other sessions itself, or does the owner start them and the planner only hands out work?

## Order to build it in

1. Roles on inboxes, the three kinds and the sender rule.
2. `post status` and the commit view on the page.
3. The roles file and the commit hook.
4. Instructions for each role, ready to paste into each tool's instruction file.
5. The planner: the `task` kind, the limits, and the link to the agent board.

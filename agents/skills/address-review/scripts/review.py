#!/usr/bin/env python3
"""Read and update review comments recorded in Neovim (config/nvim/lua/agent_review.lua).

This script is the only code that reads or writes them; Neovim calls it too.
agent_review.lua describes the fields of a comment.

    review.py path                       print the store path
    review.py list [--all|--status S] [--json]
                                         without the comments on other people's PRs
    review.py list --pr [PR] [...]       only those, of one PR (number or branch) or all
    review.py show ID
    review.py reply ID -m TEXT           add to the thread; the comment stays open
    review.py reply ID --discuss -m TEXT the same, and the user has the next word:
                                         the comment is not approved (any more)
    review.py resolve ID -m TEXT [--commit SHA]
    review.py wontfix ID -m TEXT
    review.py reopen ID [-m TEXT]
    review.py add --pr BRANCH -m TEXT    record what the user said about a whole PR,
    review.py add --stack [TOP] -m TEXT  or about the stack from the trunk to branch
                                         TOP (default: the current one)
        [--live]                         to discuss first; otherwise it is approved
    review.py prune                      drop resolved/wontfix comments
    review.py log [TEXT] [--project P] [--tag T] [--since YYYY-MM-DD] [--json]
                                         search all past comments, of every repository
    review.py log --feedback [...]       only the text after @workflow-feedback
    review.py log --import               add this repository's comments to the log

TEXT may be - to read it from standard input, which avoids shell quoting.
The user's questions on the side (kind "tangent") are not comments: only dump,
change, prune and log include them.
IDs may be abbreviated to any unique prefix. Run inside the repository (or
pass --repo DIR); searching the log works anywhere.

For Neovim, with --store PATH instead of --repo:

    review.py dump                       {"comments": [...], "problems": [...]}
    review.py change                     make the change (JSON) on standard input

Store: <git-common-dir>/agent-review/changes/, shared by all worktrees of the
repository. Several machines may use it at once, e.g. two sandboxes and their
host, and on such a shared folder neither locks nor replaced files can be
trusted: either may be missed by another machine. So each machine appends to a
file of its own, <host>-<boot id>.jsonl, and nothing is ever rewritten. A line
is one change:

    v, at     1, and the time it is ordered by (see append)
    by        "user" | "agent"
    id        the comment
    event     "add" | "edit" | "reply" | "approve" | "discuss" | "resolve" |
              "wontfix" | "reopen" | "delete" | "prune" | "import" | "post"
    comment   for add and import: the whole comment
    set       fields to change, e.g. {"status": "resolved"}; null removes one
    reply     to add to the thread

A comment is its add with all later changes applied. Changes made on two
machines at once are therefore both kept.

Other people's PRs: the review-pr skill's pr.py fetches them, and keeps a record of
each in <git-common-dir>/agent-review/prs/<branch, URL-quoted>.json, which Neovim
reads too:

    v, branch   1, and the local branch, review/<number>-<their branch>
    number, url, title, author
    base        the ref it is compared with: of the remote, or of the PR below
    heads       the commits it has been at when fetched, the newest last

A comment on such a PR has `pr` {number, url, title, author, branch}. Approving it
means that it may be posted there; nobody changes the code for it. Once it is, it has
`posted`, which the skill's post.py describes.

Every change is also appended to a permanent log, which outlives the clone and
`prune`: ${XDG_STATE_HOME:-~/.local/state}/agent-review/<month>.<host>-<boot id>.jsonl.
In a sandbox that has the host's directory mounted at /mnt/agent-review, the log is
there instead, unless XDG_STATE_HOME is set. Several sandboxes may mount it, so again
each machine has its own files. A line:

    v, at, event, by    as above
    project   the origin remote as host/path, else the clone's directory name
    comment   the whole comment after the change (before it, for a delete), so the
              last line of a comment has its code, thread and outcome
"""

from __future__ import annotations

import argparse
import contextlib
import datetime
import glob
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import time
import urllib.parse

STORE_DIR = "agent-review"
CHANGES_DIR = "changes"
PRS_DIR = "prs"
OLD_FILE = "comments.jsonl"  # the store until 2026-12, imported when found
STATUSES = ("open", "resolved", "wontfix")
TANGENT = "tangent"  # kind of a question on the side, which only Neovim handles
FEEDBACK_TAG = "@workflow-feedback"
MOUNTED_LOG = "/mnt/agent-review"  # mono-jig mounts only under /mnt
# How long to retry a file that another machine has just created: it can be
# listed but impossible to open for a second or more.
open_retry_s = 3.0


def git(*args: str, cwd: str | None = None) -> str | None:
    res = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True)
    return res.stdout.strip() if res.returncode == 0 else None


def store_path(repo: str | None) -> str:
    common = git("rev-parse", "--path-format=absolute", "--git-common-dir", cwd=repo)
    if not common:
        sys.exit("review.py: not inside a git repository")
    return os.path.join(common, STORE_DIR, CHANGES_DIR)


def now() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def format_time(t: datetime.datetime) -> str:
    return t.strftime("%Y-%m-%dT%H:%M:%S.") + f"{t.microsecond // 1000:03d}Z"


def writer_id() -> str:
    """This machine since it booted. Appending to one file is safe only within that."""
    host = re.sub(r"[^A-Za-z0-9-]", "_", socket.gethostname())
    try:
        with open("/proc/sys/kernel/random/boot_id", encoding="utf-8") as f:  # Linux only
            return f"{host}-{f.read()[:8]}"
    except FileNotFoundError:
        return host


def append_line(path: str, entry: dict) -> None:
    """Append entry in one write, so that processes on this machine don't interleave."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd = os.open(path, os.O_CREAT | os.O_APPEND | os.O_RDWR, 0o600)
    with os.fdopen(fd, "r+b", buffering=0) as f:
        size = f.seek(0, os.SEEK_END)
        cut_off = size > 0 and os.pread(fd, 1, size - 1) != b"\n"  # by a crash or a full disk
        data = (b"\n" if cut_off else b"") + json.dumps(entry, ensure_ascii=False).encode() + b"\n"
        if f.write(data) != len(data):
            raise OSError(f"could not write all of a change to {path}; is the disk full?")


def read_retrying(path: str) -> bytes:
    start = time.monotonic()
    while True:
        try:
            with open(path, "rb") as f:
                return f.read()
        except OSError:
            if time.monotonic() - start > open_retry_s:
                raise
            time.sleep(0.1)


def read_changes(store: str) -> tuple[list[dict], list[str]]:
    """All changes in order, and what could not be read."""
    changes, problems = [], []
    for path in sorted(glob.glob(os.path.join(glob.escape(store), "*.jsonl"))):
        name = os.path.basename(path)
        try:
            data = read_retrying(path)
        except OSError as e:
            problems.append(f"cannot read the changes made on {name.removesuffix('.jsonl')}: {e.strerror}")
            continue
        lines = data.split(b"\n")
        lines.pop()  # empty, or a line still being written
        for number, line in enumerate(lines, 1):
            if not line.strip():
                continue
            try:
                change = json.loads(line)
                if not all(isinstance(change[k], str) for k in ("at", "id", "event")):
                    raise ValueError
                changes.append(change)
            except (ValueError, KeyError, TypeError):
                problems.append(f"skipped damaged line {number} of {name}")
    changes.sort(key=lambda c: c["at"])  # stable: a file's own order decides ties
    return changes, problems


def apply(comment: dict, change: dict) -> None:
    for key, value in (change.get("set") or {}).items():
        if value is None:
            comment.pop(key, None)
        else:
            comment[key] = value
    if change.get("reply"):
        comment.setdefault("replies", []).append(change["reply"])


def load(store: str) -> tuple[list[dict], list[str]]:
    """The comments, oldest first, and what could not be read."""
    problems = import_old(store)
    changes, unread = read_changes(store)
    problems += unread
    comments: dict[str, dict] = {}
    for change in changes:
        if change.get("comment"):
            # one id twice: two machines imported the same file
            comments.setdefault(change["id"], change["comment"])
    for change in changes:
        if change["event"] in ("delete", "prune"):
            comments.pop(change["id"], None)
        elif change["id"] in comments:
            apply(comments[change["id"]], change)
    return list(comments.values()), problems


def append(store: str, event: str, by: str, ident: str, **what: dict | None) -> None:
    """Save one change to a comment.

    Its time is later than any change seen here, even if another machine's clock
    is ahead: an answer must not end up before what it answers.
    """
    stamp = datetime.datetime.now(datetime.timezone.utc)
    seen = max((c["at"] for c in read_changes(store)[0]), default="")
    if seen >= format_time(stamp):
        stamp = datetime.datetime.fromisoformat(seen.replace("Z", "+00:00")) + datetime.timedelta(milliseconds=1)
    change = {"v": 1, "at": format_time(stamp), "event": event, "by": by, "id": ident}
    change.update({k: v for k, v in what.items() if v})
    append_line(os.path.join(store, writer_id() + ".jsonl"), change)


def import_old(store: str) -> list[str]:
    """Take over the comments of the previous format, and set its file aside.
    Returns what went wrong."""
    old = os.path.join(os.path.dirname(store), OLD_FILE)
    if not os.path.exists(old):
        return []
    try:
        lines = read_retrying(old).splitlines()
    except OSError as e:
        return [f"cannot import {old} yet: {e.strerror}"]
    for line in lines:
        try:
            c = json.loads(line)
            append(store, "import", "user", c["id"], comment=c)
        except (ValueError, KeyError, TypeError):
            pass  # damaged; still in the file set aside
    os.rename(old, f"{old}.imported-{int(time.time())}")
    return []


def load_or_warn(store: str, tangents: bool = False) -> list[dict]:
    items, problems = load(store)
    for problem in problems:
        print(f"review.py: {problem}", file=sys.stderr)
    return [c for c in items if tangents or c.get("kind") != TANGENT]


def save_change(store: str, event: str, by: str, comment: dict, what: dict) -> None:
    """Save and log a change, and make it in comment."""
    append(store, event, by, comment["id"], **what)
    apply(comment, what)
    write_log(store, event, by, comment)


def change_from_nvim(store: str, change: dict) -> dict | None:
    """Make a change; returns the comment after it (before it, for a delete), or None
    if the comment is gone. A new comment comes whole, in `comment`."""
    event, by, ident = change["event"], change["by"], change["id"]
    comment = change.get("comment")
    if not comment:
        comment = next((c for c in load(store)[0] if c["id"] == ident), None)
        if not comment:
            return None
    save_change(store, event, by, comment, {k: change.get(k) for k in ("comment", "set", "reply")})
    return comment


def log_dir() -> str:
    if not os.environ.get("XDG_STATE_HOME") and os.path.isdir(MOUNTED_LOG):
        return MOUNTED_LOG
    state = os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state")
    return os.path.join(state, "agent-review")


def remote_name(url: str) -> str | None:
    """A remote's URL as host/path, without any credentials."""
    m = re.match(r"\w[\w+.-]*://([^/]+)/(.+)$", url) or re.match(r"([^/:]+):(.+)$", url)
    return m[1].rpartition("@")[2] + "/" + m[2].rstrip("/").removesuffix(".git") if m else None


def project_name(store: str) -> str:
    """The origin remote as host/path, else the clone's name."""
    common = os.path.dirname(os.path.dirname(store))
    url = git("config", "--get", "remote.origin.url", cwd=common) or ""
    return remote_name(url) or os.path.basename(common.removesuffix("/.git"))


def pr_path(store: str, branch: str) -> str:
    return os.path.join(os.path.dirname(store), PRS_DIR, urllib.parse.quote(branch, safe="") + ".json")


def read_pr(store: str, branch: str) -> dict | None:
    """The record of someone else's PR, if that is what this branch is."""
    try:
        return json.loads(read_retrying(pr_path(store, branch))) if os.path.exists(pr_path(store, branch)) else None
    except ValueError:
        sys.exit(f"review.py: damaged file {pr_path(store, branch)}; fetch the PR again after deleting it")


def pr_field(record: dict) -> dict:
    """What a comment says about the PR it is on."""
    return {k: record[k] for k in ("number", "url", "title", "author", "branch")}


def is_on_pr(c: dict, pr: str) -> bool:
    return bool(c.get("pr")) and pr.lstrip("#!") in ("", str(c["pr"].get("number")), c["pr"].get("branch"))


def is_posted(c: dict) -> bool:
    """Posted on the PR, and nothing was said or edited since. Neovim has the same."""
    p = c.get("posted")
    return bool(p) and p["body"] == c.get("body") and p["replies"] == len(c.get("replies") or [])


def write_log(store: str, event: str, by: str, comment: dict) -> None:
    append_log(store, event, by, {"comment": comment})


def append_log(store: str, event: str, by: str, entry: dict) -> None:
    """What it describes is already saved, so a failure is only a warning."""
    at = datetime.datetime.now(datetime.timezone.utc)
    head = {"v": 1, "at": format_time(at), "event": event, "by": by, "project": project_name(store)}
    try:
        append_line(os.path.join(log_dir(), f"{at:%Y-%m}.{writer_id()}.jsonl"), {**head, **entry})
    except OSError as e:
        print(f"review.py: saved, but not written to the log: {e}", file=sys.stderr)


def log_events(kind: str, *fields: str) -> list[dict]:
    """The events with an object `kind` that has these fields, oldest first.

    Skips lines that lack them, e.g. cut off by a crash: one bad line must not
    hide the rest of the log.
    """
    events = []
    for path in glob.glob(os.path.join(log_dir(), "*.jsonl")):
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                with contextlib.suppress(ValueError):
                    e = json.loads(line)
                    value = e.get(kind) if isinstance(e, dict) else None
                    if (
                        isinstance(value, dict)
                        and all(field in value for field in fields)
                        and all(isinstance(e.get(k), str) for k in ("at", "event", "project"))
                    ):
                        events.append(e)
    events.sort(key=lambda e: e["at"])  # stable: a file's own order decides ties
    return events


def read_log() -> list[dict]:
    """The logged comments, oldest first: the last state of each, plus
    `project` and `history` [{at, event, by}]."""
    comments: dict[tuple[str, str], dict] = {}
    for e in log_events("comment", "id"):
        at, key = e["at"], (e["project"], e["comment"]["id"])
        history = comments[key]["history"] if key in comments else []
        history.append({"at": at, "event": e["event"], "by": e.get("by", "?")})
        comments[key] = {**e["comment"], "project": e["project"], "history": history}
    return list(comments.values())


def texts(c: dict) -> list[str]:
    return [c.get("body") or "", *((r.get("body") or "") for r in c.get("replies") or [])]


def feedback(c: dict) -> list[str]:
    """What the user wrote after @workflow-feedback, in the comment and their replies."""
    own = [c.get("body") or ""]
    own += [r.get("body") or "" for r in c.get("replies") or [] if r.get("by") == "user"]
    return [t.split(FEEDBACK_TAG, 1)[1].strip(" :\n") for t in own if FEEDBACK_TAG in t]


def search_log(args: argparse.Namespace) -> list[dict]:
    def wanted(c: dict) -> bool:
        haystack = "\n".join([*texts(c), c.get("path", ""), c.get("context") or "", *(c.get("code") or [])])
        return (
            (not args.text or args.text.lower() in haystack.lower())
            and (not args.project or args.project.lower() in c["project"].lower())
            and (not args.tag or c.get("tag") == args.tag)
            and (not args.since or c["history"][-1]["at"] >= args.since)
            and (not args.feedback or bool(feedback(c)))
        )

    return [c for c in read_log() if wanted(c)]


def where(c: dict) -> str:
    """What the comment is on: code, a PR or a stack."""
    if c.get("scope") == "stack":
        return f"the whole stack ({', '.join(c.get('branches') or [])})"
    if c.get("scope"):
        return f"the whole PR {c.get('branch')}"
    if not c.get("path"):
        return "(not on code)"
    return f"{c.get('path')}:{c.get('line_start')}-{c.get('line_end')}"


def render_logged(c: dict) -> str:
    """A comment from the log, using nothing but the log: its clone may be gone."""
    deleted = c["history"][-1]["event"] == "delete"
    state = "deleted" if deleted else c.get("status", "?")
    kind = "question on the side, " if c.get("kind") == TANGENT else ""
    out = [f"## {c['id']} [{kind}{state}] {c['project']} {where(c)}"]
    out[0] += f"  ({c['context']})" if c.get("context") else ""
    branch = c.get("branch") or (c.get("head") if not is_sha(c.get("head")) else None)
    out.extend(render_origin(c))
    viewed = [] if c.get("scope") or not c.get("path") else [f"{short(c.get('rev'))} ({c.get('side', 'new')} side)"]
    viewed.append(f"HEAD {short(c.get('head_sha'))}" + (f" ({branch})" if branch else ""))
    out.append("viewed: " + ", ".join(viewed))
    if c.get("commits"):
        out.append("commits: " + ", ".join(short(s) for s in c["commits"]))
    out.append("history: " + ", ".join(f"{h['at'][:16]} {h['event']} ({h['by']})" for h in c["history"]))
    return "\n".join(out + render_thread(c))


def find(items: list[dict], ident: str) -> dict:
    hits = [c for c in items if c.get("id") == ident] or [
        c for c in items if c.get("id", "").startswith(ident)
    ]
    if len(hits) != 1:
        sys.exit(f"review.py: {'no' if not hits else 'ambiguous'} comment matching {ident!r}")
    return hits[0]


def is_sha(rev: str | None) -> bool:
    return bool(rev) and len(rev) == 40 and all(ch in "0123456789abcdef" for ch in rev)


_commit_cache: dict[str, str] = {}
_pr_branch_cache: dict[str, tuple[str | None, list[str]]] = {}


def trunk_names(repo: str | None) -> set[str]:
    names = {"main", "master"}
    head = git("symbolic-ref", "--short", "refs/remotes/origin/HEAD", cwd=repo)
    if head:
        names.add(head.split("/", 1)[-1])
    return names


def stack_branches(top: str, repo: str | None) -> list[str]:
    """The branches from the trunk to top, bottom first."""
    trunk = next((t for t in ("main", "master") if git("rev-parse", "--verify", "-q", f"refs/heads/{t}", cwd=repo)), None)
    if not trunk:
        sys.exit("review.py: no main or master branch")
    out = git("for-each-ref", f"--merged={top}", f"--no-merged={trunk}", "--format=%(refname:short)", "refs/heads", cwd=repo)
    names = (out or "").split()
    return sorted(names, key=lambda n: int(git("rev-list", "--count", f"{trunk}..{n}", cwd=repo) or 0))


def pr_stack(store: str, top: str) -> list[str]:
    """The same for someone else's PRs. Empty if top is not one."""
    names: list[str] = []
    record = read_pr(store, top)
    while record and record["branch"] not in names:
        names.insert(0, record["branch"])
        record = read_pr(store, record["base"])
    return names


def general_comment(args: argparse.Namespace) -> dict:
    """A new comment on a PR or a stack, from the arguments of `add`."""
    store = args.store or store_path(args.repo)
    if args.pr:
        fields = {"scope": "branch", "branch": args.pr}
    else:
        branches = pr_stack(store, args.stack) or stack_branches(args.stack, args.repo)
        if not branches:
            sys.exit(f"review.py: no branches between the trunk and {args.stack}")
        fields = {"scope": "stack", "branch": branches[-1], "branches": branches}
    sha = git("rev-parse", "--verify", "-q", f"refs/heads/{fields['branch']}", cwd=args.repo)
    if not sha:
        sys.exit(f"review.py: no branch {fields['branch']}")
    record = read_pr(store, fields["branch"])
    if record:
        fields["pr"] = pr_field(record)
    return {
        "id": "r" + secrets.token_hex(3),
        "status": "open",
        "state": "live" if args.live else "approved",
        "created": now(),
        "repo": git("rev-parse", "--show-toplevel", cwd=args.repo),
        "head_sha": sha,
        **fields,
    }


def pr_branch(sha: str, repo: str | None) -> tuple[str | None, list[str]]:
    """(owning branch, all local branches containing sha).

    The owning ("PR") branch is the lowest branch of the stack that contains
    the commit: every other branch containing it also contains that branch's
    tip. None if the commit is on the trunk or the branches fork.
    """
    if sha not in _pr_branch_cache:
        out = git("branch", "--contains", sha, "--format=%(refname:short)", cwd=repo)
        names = out.split() if out else []
        owner = None
        if not set(names) & trunk_names(repo):
            for b in names:
                if all(
                    o == b
                    or subprocess.run(
                        ["git", "merge-base", "--is-ancestor", b, o], cwd=repo, capture_output=True
                    ).returncode
                    == 0
                    for o in names
                ):
                    owner = b
                    break
        _pr_branch_cache[sha] = (owner, names)
    return _pr_branch_cache[sha]


def describe_commit(sha: str, repo: str | None) -> str:
    """'abc12345 subject  [PR branch: x; also in: y]' (or the marker itself, e.g. UNCOMMITTED)."""
    if not is_sha(sha):
        return sha
    if sha not in _commit_cache:
        subject = git("log", "-1", "--format=%h %s", sha, cwd=repo) or f"{sha[:8]} (unknown commit)"
        owner, names = pr_branch(sha, repo)
        if owner:
            others = [n for n in names if n != owner]
            tag = f"PR branch: {owner}" + (f"; also in: {', '.join(others)}" if others else "")
        elif set(names) & trunk_names(repo):
            tag = "on trunk: " + ", ".join(sorted(set(names) & trunk_names(repo)))
        else:
            tag = "branches: " + (", ".join(names) or "none")
        _commit_cache[sha] = f"{subject}  [{tag}]"
    return _commit_cache[sha]


def short(rev: str | None) -> str:
    return rev[:8] if is_sha(rev) else (rev or "?")


def render_origin(c: dict) -> list[str]:
    """Whose PR it is on, and who wrote it, unless both are the user's."""
    out = []
    if c.get("pr"):
        out.append("on the PR of {author}: {title} ({url})".format(**c["pr"]))
    if c.get("author") == "agent":
        model = (c.get("agent") or {}).get("model")
        out.append("written by an agent" + (f" ({model})" if model else "") + ", not by the user")
    return out


def render_thread(c: dict) -> list[str]:
    out = []
    if c.get("tag"):
        tagged = " (only tagged: the user has not said more than this yet)" if c.get("stage") == "tagged" else ""
        out.append(f"tag: {c['tag']}{tagged}")
    if c.get("code"):
        out.append("code:")
        out.extend(f"  | {line}" for line in c["code"])
    out.append("comment:")
    out.extend(f"  {line}" for line in (c.get("body") or "").splitlines())
    for r in c.get("replies") or []:
        fixed = f", fix {short(r['commit'])}" if r.get("commit") else ""
        by = r.get("by", "?") + (", live" if r.get("live") else "")
        out.append(f"reply from {by} ({r.get('at', '')}{fixed}):")
        out.extend(f"  {line}" for line in (r.get("body") or "").splitlines())
        for p in r.get("places") or []:
            out.append(f"  - {p.get('path')}:{p.get('line_start')}  {p.get('note') or ''}".rstrip())
    return out


def status(c: dict) -> str:
    """open comments: "approved" to be changed or posted, or posted, or "live", still being discussed."""
    if c.get("status") != "open":
        return c.get("status", "?")
    if c.get("state") != "approved":
        return "live: not approved"
    if c.get("pr"):
        return "approved and posted" if is_posted(c) else "approved for posting"
    return "approved"


def render(c: dict, repo: str | None) -> str:
    out = [
        f"## {c['id']} [{status(c)}] {where(c)}"
        + (f"  ({c['context']})" if c.get("context") else "")
    ]
    out.extend(render_origin(c))
    if c.get("scope"):
        return "\n".join([*out, f"when at: {describe_commit(c.get('head_sha', '?'), repo)}", *render_thread(c)])
    side = c.get("side", "new")
    viewed = f"viewed: {short(c.get('rev'))} ({side} side"
    if c.get("other_rev"):
        viewed += f", diffed against {short(c['other_rev'])}"
    viewed += ")"
    out.append(viewed)
    if c.get("repo"):
        place = f"reviewed in worktree: {c.get('repo', '?')}"
        here = git("rev-parse", "--show-toplevel", cwd=repo)
        if c.get("repo") and here and os.path.realpath(c["repo"]) != os.path.realpath(here):
            place += " (another worktree: read code/uncommitted changes there, make changes here)"
        head = c.get("head")
        sha = c.get("head_sha")
        if sha or head:
            place += f"; HEAD {short(sha) if sha else head}"
            if head and head != sha:
                place += f" ({head})"
        out.append(place)
    if c.get("other_path"):
        out.append(f"other side path: {c['other_path']}")
    commits = c.get("commits") or []
    label = "lines last touched by" if side == "new" else "changed (deleted/replaced) by one of"
    if commits:
        out.append(f"{label}:")
        out.extend(f"  - {describe_commit(s, repo)}" for s in commits)
    return "\n".join(out + render_thread(c))


def main() -> None:
    global open_retry_s
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--repo", help="repository directory (default: cwd)")
    p.add_argument("--store", help=argparse.SUPPRESS)
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("path")
    ls = sub.add_parser("list")
    ls.add_argument("--all", action="store_true")
    ls.add_argument("--status", choices=STATUSES)
    ls.add_argument("--json", action="store_true")
    ls.add_argument("--pr", nargs="?", const="", metavar="PR", help="comments on other people's PRs: all, or of one")
    show = sub.add_parser("show")
    show.add_argument("id")
    for name in ("reply", "resolve", "wontfix", "reopen"):
        sp = sub.add_parser(name)
        sp.add_argument("id")
        sp.add_argument("-m", "--message", required=name != "reopen")
        sp.add_argument("--by", default="agent")
        if name in ("reply", "resolve"):
            sp.add_argument("--commit", help="commit containing the fix")
        if name == "reply":
            sp.add_argument("--discuss", action="store_true", help="the comment is not approved (any more)")
    ad = sub.add_parser("add")
    on = ad.add_mutually_exclusive_group(required=True)
    on.add_argument("--pr", metavar="BRANCH")
    on.add_argument("--stack", metavar="TOP", nargs="?", const="HEAD")
    ad.add_argument("-m", "--message", required=True)
    ad.add_argument("--live", action="store_true", help="discuss it first")
    sub.add_parser("prune")
    lg = sub.add_parser("log")
    lg.add_argument("text", nargs="?", help="part of the comment, thread, code, context or path; any case")
    lg.add_argument("--project", help="part of the project's name, e.g. owner/repo")
    lg.add_argument("--tag", help="chosen in the tag menu, e.g. complex")
    lg.add_argument("--since", metavar="YYYY-MM-DD", help="changed on or after this date (UTC)")
    lg.add_argument("--feedback", action="store_true", help=f"only the text after {FEEDBACK_TAG}")
    lg.add_argument("--json", action="store_true")
    lg.add_argument("--import", dest="import_", action="store_true", help="add this repository's comments to the log")
    sub.add_parser("dump")
    sub.add_parser("change")
    args = p.parse_args()

    if args.cmd == "log" and not args.import_:
        sel = search_log(args)
        if args.json:
            print(json.dumps(sel, indent=2, ensure_ascii=False))
        elif not sel:
            print(f"nothing found in {log_dir()}")
        elif args.feedback:
            for c in sel:
                for text in feedback(c):
                    print(f"{c['history'][0]['at'][:10]} {c['project']} {c['id']} {where(c)}")
                    print("\n".join(f"  {line}" for line in text.splitlines()))
        else:
            print("\n\n".join(render_logged(c) for c in sel))
        return

    path = args.store or store_path(args.repo)

    if args.cmd == "path":
        print(path)
    elif args.cmd == "dump":
        open_retry_s = 0  # Neovim waits for this, and tries again itself
        items, problems = load(path)
        print(json.dumps({"comments": items, "problems": problems}))
    elif args.cmd == "change":
        change = json.loads(sys.stdin.buffer.read().decode(errors="replace"))
        print(json.dumps(change_from_nvim(path, change)))
    elif args.cmd == "list":
        items = load_or_warn(path)
        wanted = None if args.all else (args.status or "open")
        sel = [c for c in items if wanted is None or c.get("status") == wanted]
        others = sum(1 for c in sel if c.get("pr"))
        sel = [c for c in sel if (not c.get("pr") if args.pr is None else is_on_pr(c, args.pr))]
        if args.pr is None and others:
            print(f"review.py: not listed: {others} on other people's PRs, which the review-pr skill handles",
                  file=sys.stderr)
        if args.json:
            print(json.dumps(sel, indent=2, ensure_ascii=False))
        elif not sel:
            print(f"no {wanted or ''} review comments ({path})".replace("  ", " "))
        else:
            print("\n\n".join(render(c, args.repo) for c in sel))
    elif args.cmd == "show":
        print(render(find(load_or_warn(path), args.id), args.repo))
    elif args.cmd == "log":
        items = load_or_warn(path, tangents=True)
        for c in items:
            write_log(path, "import", "user", c)
        print(f"added {len(items)} comment(s) to {log_dir()}")
    elif args.cmd == "prune":
        items = load_or_warn(path, tangents=True)
        closed = [c for c in items if c.get("status") != "open"]
        for c in closed:
            save_change(path, "prune", "agent", c, {})
        print(f"pruned {len(closed)} closed comment(s); {len(items) - len(closed)} open remain")
    else:
        message = sys.stdin.read().strip() if args.message == "-" else args.message
        if args.message is not None and not message:
            sys.exit("review.py: empty message")
        if args.cmd == "add":
            c = {**general_comment(args), "body": message}
            save_change(path, "add", "agent", c, {"comment": c})
            print(f"{c['id']}: {status(c)}, on {where(c)}")
            return
        commit = getattr(args, "commit", None)
        if commit:
            commit = git("rev-parse", "--verify", f"{commit}^{{commit}}", cwd=args.repo) or commit
        c = find(load_or_warn(path), args.id)
        reply = {"by": args.by, "body": message, "at": now()} if message else None
        if reply and commit:
            reply["commit"] = commit
        closed = {"resolve": "resolved", "wontfix": "wontfix", "reopen": "open"}.get(args.cmd)
        fields = {"status": closed} if closed else {}
        if getattr(args, "discuss", False):
            fields["state"] = "live"
        what = {"set": fields, "reply": reply}
        save_change(path, args.cmd, args.by, c, what)
        print(f"{c['id']}: {status(c)}")


if __name__ == "__main__":
    try:
        main()
    except OSError as e:
        sys.exit(f"review.py: {e}")

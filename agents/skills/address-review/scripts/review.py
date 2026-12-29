#!/usr/bin/env python3
"""Read and update review comments recorded in Neovim (config/nvim/lua/agent_review.lua).

This script is the only code that reads or writes them; Neovim calls it too.
agent_review.lua describes the fields of a comment.

    review.py path                       print the store path
    review.py list [--all|--status S] [--json]
    review.py show ID
    review.py reply ID -m TEXT           answer/ask without changing status
    review.py resolve ID -m TEXT [--commit SHA]
    review.py wontfix ID -m TEXT
    review.py reopen ID [-m TEXT]
    review.py prune                      drop resolved/wontfix comments

TEXT may be - to read it from standard input, which avoids shell quoting.
IDs may be abbreviated to any unique prefix. Run inside the repository (or
pass --repo DIR).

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
    event     "add" | "edit" | "reply" | "resolve" | "wontfix" | "reopen" |
              "delete" | "prune" | "import"
    comment   for add and import: the whole comment
    set       fields to change, e.g. {"status": "resolved"}; null removes one
    reply     to add to the thread

A comment is its add with all later changes applied. Changes made on two
machines at once are therefore both kept.
"""

from __future__ import annotations

import argparse
import datetime
import glob
import json
import os
import re
import socket
import subprocess
import sys
import time

STORE_DIR = "agent-review"
CHANGES_DIR = "changes"
OLD_FILE = "comments.jsonl"  # the store until 2026-12, imported when found
STATUSES = ("open", "resolved", "wontfix")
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


def load_or_warn(store: str) -> list[dict]:
    items, problems = load(store)
    for problem in problems:
        print(f"review.py: {problem}", file=sys.stderr)
    return items


def change_from_nvim(store: str, change: dict) -> dict | None:
    """Make a change; returns the comment after it (before it, for a delete), or None
    if the comment is gone. A new comment comes whole, in `comment`."""
    event, by, ident = change["event"], change["by"], change["id"]
    comment = change.get("comment")
    if not comment:
        comment = next((c for c in load(store)[0] if c["id"] == ident), None)
        if not comment:
            return None
    what = {k: change.get(k) for k in ("comment", "set", "reply")}
    append(store, event, by, ident, **what)
    apply(comment, what)
    return comment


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


def render(c: dict, repo: str | None) -> str:
    out = [
        f"## {c['id']} [{c.get('status', '?')}] {c.get('path')}:{c.get('line_start')}-{c.get('line_end')}"
        + (f"  ({c['context']})" if c.get("context") else "")
    ]
    side = c.get("side", "new")
    viewed = f"viewed: {short(c.get('rev'))} ({side} side"
    if c.get("other_rev"):
        viewed += f", diffed against {short(c['other_rev'])}"
    viewed += ")"
    out.append(viewed)
    if c.get("repo") or c.get("head_sha") or c.get("head"):
        where = f"reviewed in worktree: {c.get('repo', '?')}"
        here = git("rev-parse", "--show-toplevel", cwd=repo)
        if c.get("repo") and here and os.path.realpath(c["repo"]) != os.path.realpath(here):
            where += " (another worktree: read code/uncommitted changes there, make changes here)"
        head = c.get("head")
        sha = c.get("head_sha")
        if sha or head:
            where += f"; HEAD {short(sha) if sha else head}"
            if head and head != sha:
                where += f" ({head})"
        out.append(where)
    if c.get("other_path"):
        out.append(f"other side path: {c['other_path']}")
    commits = c.get("commits") or []
    label = "lines last touched by" if side == "new" else "changed (deleted/replaced) by one of"
    if commits:
        out.append(f"{label}:")
        out.extend(f"  - {describe_commit(s, repo)}" for s in commits)
    if c.get("code"):
        out.append("code:")
        out.extend(f"  | {line}" for line in c["code"])
    out.append("comment:")
    out.extend(f"  {line}" for line in (c.get("body") or "").splitlines())
    for r in c.get("replies") or []:
        fixed = f", fix {short(r['commit'])}" if r.get("commit") else ""
        out.append(f"reply from {r.get('by', '?')} ({r.get('at', '')}{fixed}):")
        out.extend(f"  {line}" for line in (r.get("body") or "").splitlines())
    return "\n".join(out)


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
    show = sub.add_parser("show")
    show.add_argument("id")
    for name in ("reply", "resolve", "wontfix", "reopen"):
        sp = sub.add_parser(name)
        sp.add_argument("id")
        sp.add_argument("-m", "--message", required=name != "reopen")
        sp.add_argument("--by", default="agent")
        if name in ("reply", "resolve"):
            sp.add_argument("--commit", help="commit containing the fix")
    sub.add_parser("prune")
    sub.add_parser("dump")
    sub.add_parser("change")
    args = p.parse_args()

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
        if args.json:
            print(json.dumps(sel, indent=2, ensure_ascii=False))
        elif not sel:
            print(f"no {wanted or ''} review comments ({path})".replace("  ", " "))
        else:
            print("\n\n".join(render(c, args.repo) for c in sel))
    elif args.cmd == "show":
        print(render(find(load_or_warn(path), args.id), args.repo))
    elif args.cmd == "prune":
        items = load_or_warn(path)
        closed = [c for c in items if c.get("status") != "open"]
        for c in closed:
            append(path, "prune", "agent", c["id"])
        print(f"pruned {len(closed)} closed comment(s); {len(items) - len(closed)} open remain")
    else:
        message = sys.stdin.read().strip() if args.message == "-" else args.message
        if args.message is not None and not message:
            sys.exit("review.py: empty message")
        commit = getattr(args, "commit", None)
        if commit:
            commit = git("rev-parse", "--verify", f"{commit}^{{commit}}", cwd=args.repo) or commit
        c = find(load_or_warn(path), args.id)
        reply = {"by": args.by, "body": message, "at": now()} if message else None
        if reply and commit:
            reply["commit"] = commit
        status = {"resolve": "resolved", "wontfix": "wontfix", "reopen": "open"}.get(args.cmd)
        what = {"set": {"status": status} if status else None, "reply": reply}
        append(path, args.cmd, args.by, c["id"], **what)
        apply(c, what)
        print(f"{c['id']}: {c['status']}")


if __name__ == "__main__":
    try:
        main()
    except OSError as e:
        sys.exit(f"review.py: {e}")

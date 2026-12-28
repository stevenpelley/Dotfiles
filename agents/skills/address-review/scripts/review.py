#!/usr/bin/env python3
"""Read and update review comments recorded in Neovim (config/nvim/lua/agent_review.lua).

Store: <git-common-dir>/agent-review/comments.jsonl, one JSON object per line,
shared by all worktrees of the repository. Comments may have been made in
another worktree than this one (field `repo`, e.g. a :DiffviewStack review
worktree). See agent_review.lua for the schema; keep the two in sync.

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
"""

from __future__ import annotations

import argparse
import contextlib
import datetime
import json
import os
import subprocess
import sys
import tempfile
import time
import uuid
from collections.abc import Iterator

STORE_DIR = "agent-review"
STORE_FILE = "comments.jsonl"
STATUSES = ("open", "resolved", "wontfix")
LOCK_STALE_S = 5.0
LOCK_RETRY_S = 0.02


def git(*args: str, cwd: str | None = None) -> str | None:
    res = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True)
    return res.stdout.strip() if res.returncode == 0 else None


def store_path(repo: str | None) -> str:
    common = git("rev-parse", "--path-format=absolute", "--git-common-dir", cwd=repo)
    if not common:
        sys.exit("review.py: not inside a git repository")
    return os.path.join(common, STORE_DIR, STORE_FILE)


def load(path: str) -> list[dict]:
    if not os.path.exists(path):
        return []
    with open(path, encoding="utf-8") as f:
        return [json.loads(line) for line in f if line.strip()]


def save(path: str, items: list[dict]) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".comments.")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        for c in items:
            f.write(json.dumps(c, ensure_ascii=False) + "\n")
    os.replace(tmp, path)


def read_text(path: str) -> str | None:
    try:
        with open(path, encoding="utf-8") as f:
            return f.read()
    except FileNotFoundError:
        return None


@contextlib.contextmanager
def lock(path: str) -> Iterator[None]:
    """Hold <path>.lock around load, change and save.

    Same protocol as with_lock in agent_review.lua: the file is created
    exclusively and holds a random token. A token that has not changed for
    LOCK_STALE_S was left by a crash. The waiter times this itself, since
    sandboxes sharing the file may disagree about the time.
    """
    os.makedirs(os.path.dirname(path), exist_ok=True)
    name, token = path + ".lock", uuid.uuid4().hex
    seen, since = None, time.monotonic()
    while True:
        try:
            fd = os.open(name, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
            break
        except FileExistsError:
            holder = read_text(name)
            if holder != seen:
                seen, since = holder, time.monotonic()
            elif time.monotonic() - since > LOCK_STALE_S:
                with contextlib.suppress(FileNotFoundError):
                    os.unlink(name)
                seen, since = None, time.monotonic()
            time.sleep(LOCK_RETRY_S)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(token)
    try:
        yield
    finally:
        if read_text(name) == token:
            os.unlink(name)


def find(items: list[dict], ident: str) -> dict:
    hits = [c for c in items if c.get("id") == ident] or [
        c for c in items if c.get("id", "").startswith(ident)
    ]
    if len(hits) != 1:
        sys.exit(f"review.py: {'no' if not hits else 'ambiguous'} comment matching {ident!r}")
    return hits[0]


def now() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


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
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--repo", help="repository directory (default: cwd)")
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
    args = p.parse_args()

    path = store_path(args.repo)

    if args.cmd == "path":
        print(path)
    elif args.cmd == "list":
        items = load(path)
        wanted = None if args.all else (args.status or "open")
        sel = [c for c in items if wanted is None or c.get("status") == wanted]
        if args.json:
            print(json.dumps(sel, indent=2, ensure_ascii=False))
        elif not sel:
            print(f"no {wanted or ''} review comments ({path})".replace("  ", " "))
        else:
            print("\n\n".join(render(c, args.repo) for c in sel))
    elif args.cmd == "show":
        print(render(find(load(path), args.id), args.repo))
    elif args.cmd == "prune":
        with lock(path):
            items = load(path)
            kept = [c for c in items if c.get("status") == "open"]
            save(path, kept)
        print(f"pruned {len(items) - len(kept)} closed comment(s); {len(kept)} open remain")
    else:
        message = sys.stdin.read().strip() if args.message == "-" else args.message
        if args.message is not None and not message:
            sys.exit("review.py: empty message")
        commit = getattr(args, "commit", None)
        if commit:
            commit = git("rev-parse", "--verify", f"{commit}^{{commit}}", cwd=args.repo) or commit
        with lock(path):
            items = load(path)
            c = find(items, args.id)
            if message:
                reply = {"by": args.by, "body": message, "at": now()}
                if commit:
                    reply["commit"] = commit
                c.setdefault("replies", []).append(reply)
            if args.cmd in ("resolve", "wontfix"):
                c["status"] = "resolved" if args.cmd == "resolve" else "wontfix"
            elif args.cmd == "reopen":
                c["status"] = "open"
            save(path, items)
        print(f"{c['id']}: {c['status']}")


if __name__ == "__main__":
    main()

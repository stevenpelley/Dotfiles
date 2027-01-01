#!/usr/bin/env python3
"""Check and store the reading list of a branch, which Neovim shows to the reviewer.

A reading list puts the changes of one PR branch in the order to read them. The
agent writes the stops; this script checks them against the diff and adds what
they leave out, so the reviewer always sees everything that changed.

    reading_list.py changes [BRANCH] [--base REV]   what changed: files and line ranges
    reading_list.py save [BRANCH] [--base REV]      check and store the list on stdin
    reading_list.py show [BRANCH]
    reading_list.py log [--project P] [--since YYYY-MM-DD]
                                                    how far past lists were read
    reading_list.py visit STORE LIST STOP           for Neovim: the user went to a stop

BRANCH defaults to the current branch. The base defaults to the branch below it
in the stack, else the trunk: the diff that :DiffviewStack and the PR show. For
someone else's PR (see review.py), it is the base of that PR.

Input of save (lines are of the new file; with "side": "old", of the old file):

    {"shape": "At most 3 sentences: the types and layers this adds.",
     "stops": [{"path": "a.py", "lines": "12-40", "category": "types",
                "reason": "At most 15 words.", "relates_to": [2]}]}

Without "lines" a stop is the whole file. relates_to holds positions of other
stops, counted from 1.

Store: <git-common-dir>/agent-review/lists/<branch, URL-quoted>.json, read by
agent_review_read.lua; keep the two in sync.
    v 1, id, created, branch, base and head (full SHAs), shape, and
    stops [{path, side, line_start, line_end, category, reason, relates_to?, code}]
code is the first lines of the range, to find it again after a restack. The stops
of category "omitted", at the end, are added by this script: one for each file
with changes that no stop covers.

The permanent log (see review.py) gets a line for each list and visit, with, in
place of `comment`:
    event "list"    list = { id, branch, base, head, shape, stops } when written
    event "visit"   visit = { list = <id>, stop = <position in stops> }
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import os
import subprocess
import sys
import tempfile
import urllib.parse
import uuid

# the store and the log are shared with address-review
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), "../../address-review/scripts"))
import review  # noqa: E402

CATEGORIES = ("types", "data", "logic", "tests", "skim")
MAX_SHAPE = 500
MAX_REASON = 120
CODE_LINES = 5


def git(*args: str, repo: str | None) -> str:
    res = subprocess.run(["git", *args], cwd=repo, capture_output=True)
    if res.returncode != 0:
        sys.exit(f"reading_list.py: git {args[0]}: {res.stderr.decode(errors='replace').strip()}")
    return res.stdout.decode("utf-8", errors="replace")


@dataclasses.dataclass
class Hunk:
    old_start: int
    old_count: int
    new_start: int
    new_count: int

    def touches(self, side: str, first: int, last: int) -> bool:
        start, count = (self.old_start, self.old_count) if side == "old" else (self.new_start, self.new_count)
        if count == 0:  # nothing on this side: the change is between start and start + 1
            return first <= start + 1 and last >= start
        return first < start + count and last >= start


@dataclasses.dataclass
class Change:
    path: str
    old_path: str
    status: str  # git's letter: A M D R C T
    binary: bool
    hunks: list[Hunk]
    text: dict[str, list[str]]  # side -> lines

    @property
    def side(self) -> str:
        return "old" if self.status == "D" else "new"

    def note(self) -> str:
        """What the line ranges don't say."""
        notes = {"A": "new file", "D": "deleted file", "R": f"renamed from {self.old_path}",
                 "C": f"copied from {self.old_path}", "T": "type changed"}
        out = [notes[self.status]] if self.status in notes else []
        if self.binary:
            out.append("binary")
        elif not self.hunks and self.status == "M":
            out.append("only the file mode changed")
        return ", ".join(out)


def parse_hunk(line: str) -> Hunk:
    def numbers(s: str) -> tuple[int, int]:
        start, _, count = s[1:].partition(",")
        return int(start), int(count or 1)

    _, old, new, *_ = line.split(" ")
    return Hunk(*numbers(old), *numbers(new))


def read_changes(base: str, head: str, repo: str | None) -> list[Change]:
    options = ["-M", "--no-ext-diff", "--no-textconv", "--no-color", "--submodule=short", base, head]
    raw = git("diff", "--raw", "--no-abbrev", "-z", *options, repo=repo).split("\0")
    patch = git("diff", "-U0", *options, repo=repo)
    patches: list[list[str]] = []
    for line in patch.split("\n"):
        if line.startswith("diff --git "):
            patches.append([])
        elif patches:
            patches[-1].append(line)

    def content(sha: str, mode: str) -> list[str]:
        if mode == "000000":  # no file
            return []
        if mode == "160000":  # submodule, as in the diff
            return [f"Subproject commit {sha}"]
        text = git("cat-file", "blob", sha, repo=repo)
        return [line.removesuffix("\r") for line in text.removesuffix("\n").split("\n")] if text else []

    changes = []
    fields, todo = iter(raw), iter(patches)
    for meta in fields:
        if not meta:
            break
        old_mode, new_mode, old_sha, new_sha, status = meta[1:].split(" ")
        old_path = next(fields)
        path = next(fields) if status[0] in "RC" else old_path
        lines = next(todo)
        if status[0] == "T":
            lines += next(todo)  # git shows a deletion and a new file
        binary = any(line.startswith("Binary files ") for line in lines)
        changes.append(
            Change(
                path=path,
                old_path=old_path,
                status=status[0],
                binary=binary,
                hunks=[parse_hunk(line) for line in lines if line.startswith("@@ ")],
                text={} if binary else {"old": content(old_sha, old_mode), "new": content(new_sha, new_mode)},
            )
        )
    return changes


def uncovered(change: Change, stops: list[dict]) -> list[tuple[str, int, int]]:
    """The changed ranges (side, first, last) that no stop covers, without blank lines around them."""
    out = []
    for h in change.hunks:
        side, start, count = "new", h.new_start, h.new_count
        if h.old_count and not any(row.strip() for row in change.text["new"][start - 1 : start - 1 + count]):
            side, start, count = "old", h.old_start, h.old_count  # only deletes, or leaves blank lines
        if side == "old" and any(s["side"] == "new" and h.touches("new", s["line_start"], s["line_end"]) for s in stops):
            continue  # a deletion inside the range of a stop
        run: tuple[int, int] | None = None
        for row in range(start, start + count):
            if any(s["side"] == side and s["line_start"] <= row <= s["line_end"] for s in stops):
                if run:
                    out.append((side, *run))
                run = None
            elif change.text[side][row - 1].strip():
                run = (run[0] if run else row, row)
        if run:
            out.append((side, *run))
    return out


def ranges_text(ranges: list[tuple[str, int, int]]) -> str:
    return ", ".join(
        (f"{first}" if first == last else f"{first}-{last}") + (" (old side)" if side == "old" else "")
        for side, first, last in ranges
    )


def stop_record(change: Change, side: str, first: int, last: int, category: str, reason: str) -> dict:
    code = change.text.get(side, [])[first - 1 : min(last, first + CODE_LINES - 1)]
    path = change.old_path if side == "old" else change.path
    return {"path": path, "side": side, "line_start": first, "line_end": last,
            "category": category, "reason": reason, "code": code}


def omitted(changes: list[Change], stops: list[dict]) -> list[dict]:
    out = []
    for c in changes:
        own = [s for s in stops if s["path"] == (c.old_path if s["side"] == "old" else c.path)]
        ranges = uncovered(c, own)
        if ranges:
            side, first, last = ranges[0]
            sides = {s for s, _, _ in ranges}
            text = ranges_text(ranges) if len(sides) > 1 else ranges_text([("new", a, b) for _, a, b in ranges])
            reason = "; ".join(filter(None, [c.note(), ("line " if text.isdigit() else "lines ") + text]))
            out.append(stop_record(c, side, first, last, "omitted", reason))
        elif not own and (c.note() or not c.hunks):  # e.g. a pure rename, or a new empty file
            out.append(stop_record(c, c.side, 1, 1, "omitted", c.note() or "changed"))
    return out


def check(data: object, changes: list[Change]) -> tuple[str, list[dict], list[str]]:
    """The shape and the stops to store, and everything that is wrong with the input."""
    if not isinstance(data, dict):
        return "", [], ["expected an object with shape and stops"]
    errors = []

    def one_line(value: object, name: str, limit: int) -> str:
        text = " ".join(value.split()) if isinstance(value, str) else ""
        if not text:
            errors.append(f"{name}: missing")
        elif len(text) > limit:
            errors.append(f"{name}: {len(text)} characters, at most {limit}")
        return text

    shape = one_line(data.get("shape"), "shape", MAX_SHAPE)
    given = data.get("stops")
    if not isinstance(given, list) or not given:
        return shape, [], [*errors, "stops: expected a list with at least one stop"]
    by_path = {("new", c.path): c for c in changes if c.status != "D"}
    by_path |= {("old", c.old_path): c for c in changes if c.status not in "AC"}
    stops = []
    for n, s in enumerate(given, 1):
        if not isinstance(s, dict):
            errors.append(f"stop {n}: expected an object")
            continue
        where = f"stop {n} ({s.get('path')})"
        reason = one_line(s.get("reason"), f"{where}: reason", MAX_REASON)
        if s.get("category") not in CATEGORIES:
            errors.append(f"{where}: category must be one of {', '.join(CATEGORIES)}")
        relates = s.get("relates_to") or []
        if not isinstance(relates, list) or any(
            type(r) is not int or r == n or not 1 <= r <= len(given) for r in relates
        ):
            errors.append(f"{where}: relates_to must hold positions of other stops, 1 to {len(given)}")
            relates = []
        path, side = s.get("path"), s.get("side")
        if side not in (None, "old", "new"):
            errors.append(f'{where}: side must be "old" or "new"')
            continue
        if not isinstance(path, str):
            errors.append(f"{where}: path missing")
            continue
        change = by_path.get((side or "new", path)) or (None if side else by_path.get(("old", path)))
        if not change:
            errors.append(f"{where}: not a changed file" + (f" on the {side} side" if side else ""))
            continue
        # without a side, a path that only exists on the old side is a deleted or renamed file
        side = side or ("new" if ("new", path) in by_path else "old")
        size = len(change.text.get(side, []))
        if s.get("lines") is None:
            first, last = 1, max(size, 1)
        else:
            a, _, b = str(s["lines"]).partition("-")
            if not a.strip().isdecimal() or (b and not b.strip().isdecimal()):
                errors.append(f'{where}: lines must look like "12-40" or "12"')
                continue
            first, last = int(a), int(b or a)
            if not 1 <= first <= last <= size:
                errors.append(f"{where}: lines {first}-{last} are not in the file, which has {size} on the {side} side")
                continue
            if not any(h.touches(side, first, last) for h in change.hunks):
                errors.append(f"{where}: nothing changed in lines {first}-{last} ({side} side)")
                continue
        record = stop_record(change, side, first, last, s.get("category", ""), reason)
        if s.get("lines") is None and change.hunks:  # open the file at its first change
            h = change.hunks[0]
            start = max(h.old_start if side == "old" else h.new_start, 1)
            record["line_start"] = min(start, last)
            record["code"] = change.text[side][record["line_start"] - 1 :][:CODE_LINES]
        if relates:
            record["relates_to"] = relates
        stops.append(record)
    return shape, stops, errors


def trunk(repo: str | None) -> str:
    # the same choice as :DiffviewStack, then the remote's default branch
    for name in ("refs/heads/main", "refs/heads/master", "refs/remotes/origin/HEAD"):
        if review.git("rev-parse", "--verify", "--quiet", name, cwd=repo):
            return name
    sys.exit("reading_list.py: no main or master branch; pass --base")


def resolve(args: argparse.Namespace) -> tuple[str, str, str, str]:
    """(branch, name of the base, SHA of the merge base, SHA of the branch)"""
    branch = args.branch or review.git("symbolic-ref", "--quiet", "--short", "HEAD", cwd=args.repo)
    if not branch:
        sys.exit("reading_list.py: HEAD is detached; name a branch")
    head = review.git("rev-parse", "--verify", "--quiet", f"refs/heads/{branch}", cwd=args.repo)
    if not head:
        sys.exit(f"reading_list.py: no local branch {branch}")
    record = review.read_pr(review.store_path(args.repo), branch)
    below = args.base or (record["base"] if record else None)
    if not below:
        below = trunk(args.repo)
        tips: dict[str, str] = {}
        for line in git("for-each-ref", "--format=%(objectname) %(refname)", "refs/heads", repo=args.repo).splitlines():
            sha, _, name = line.partition(" ")
            tips.setdefault(sha, name)
        for sha in git("rev-list", "--topo-order", f"{below}..{head}", repo=args.repo).split():
            if sha != head and sha in tips:
                below = tips[sha]
                break
    base = review.git("merge-base", below, head, cwd=args.repo)
    if not base:
        sys.exit(f"reading_list.py: {below} and {branch} have no common commit")
    if base == head:
        sys.exit(f"reading_list.py: {branch} has no commits on top of {below}")
    return branch, below.removeprefix("refs/heads/").removeprefix("refs/remotes/"), base, head


def list_path(branch: str, repo: str | None) -> str:
    folder = os.path.join(os.path.dirname(review.store_path(repo)), "lists")
    return os.path.join(folder, urllib.parse.quote(branch, safe="") + ".json")


def place(s: dict) -> str:
    old = " (old side)" if s["side"] == "old" else ""
    return f"{s['path']}:{s['line_start']}-{s['line_end']}{old}"


def jumps(stops: list[dict]) -> list[str]:
    """The stops that don't go down through one file after another. Skimmed ones may jump."""
    found = []
    last: dict[tuple[str, str], tuple[int, int]] = {}  # file and side -> last stop there, its line
    previous = None
    for n, s in enumerate(stops, 1):
        if s["category"] == "skim":
            continue
        here = (s["path"], s["side"])
        if here in last:
            before, line = last[here]
            if s["line_start"] < line:
                found.append(f"stop {n} goes back up from stop {before} in {s['path']}")
            elif previous != s["path"]:
                found.append(f"stop {n} returns to {s['path']}, left after stop {before}")
        last[here] = (n, s["line_start"])
        previous = s["path"]
    return found


def cmd_changes(args: argparse.Namespace) -> None:
    branch, below, base, head = resolve(args)
    print(f"{branch} on {below}; read the diff with: git diff {base[:12]} {head[:12]}")
    for c in read_changes(base, head, args.repo):
        # as if no stop covered anything; blank changed lines need no stop
        ranges = uncovered(c, [])
        print(f"{c.path}" + (f"  ({c.note()})" if c.note() else "") + (f"  {ranges_text(ranges)}" if ranges else ""))


def cmd_save(args: argparse.Namespace) -> None:
    branch, below, base, head = resolve(args)
    try:
        data = json.load(sys.stdin)
    except ValueError as e:
        sys.exit(f"reading_list.py: not JSON: {e}")
    changes = read_changes(base, head, args.repo)
    shape, stops, errors = check(data, changes)
    if errors:
        sys.exit("reading_list.py: nothing saved\n" + "\n".join(f"  {e}" for e in errors))
    rest = omitted(changes, stops)
    result = {"v": 1, "id": "l" + uuid.uuid4().hex[:6], "created": review.now(), "branch": branch,
              "base": base, "head": head, "shape": shape, "stops": stops + rest}
    path = list_path(branch, args.repo)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".list.")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(result, f, ensure_ascii=False)
    os.replace(tmp, path)
    logged = {k: v for k, v in result.items() if k not in ("v", "created")}
    logged["stops"] = [{k: v for k, v in s.items() if k != "code"} for s in result["stops"]]
    review.append_log(review.store_path(args.repo), "list", "agent", {"list": logged})
    print(f"saved: {branch} on {below}, {len(stops)} stops")
    if rest:
        print("not covered by a stop, and shown to the reviewer as left out:")
        print("\n".join(f"  {s['path']}  {s['reason']}" for s in rest))
    back = jumps(stops)
    if back:
        print("jumps around; reorder and save again, or make sure that the reason says why:")
        print("\n".join(f"  {b}" for b in back))


def cmd_show(args: argparse.Namespace) -> None:
    branch = args.branch or review.git("symbolic-ref", "--quiet", "--short", "HEAD", cwd=args.repo) or ""
    try:
        with open(list_path(branch, args.repo), encoding="utf-8") as f:
            data = json.load(f)
    except FileNotFoundError:
        sys.exit(f"reading_list.py: no reading list for {branch or 'a detached HEAD'}")
    tip = review.git("rev-parse", "--verify", "--quiet", f"refs/heads/{branch}", cwd=args.repo)
    print(f"{branch}, written {data['created']} for {data['head'][:8]}"
          + ("" if tip == data["head"] else "; the branch has changed since"))
    print(data["shape"])
    for n, s in enumerate(data["stops"], 1):
        relates = f"  (relates to {', '.join(map(str, s['relates_to']))})" if s.get("relates_to") else ""
        print(f"{'-' if s['category'] == 'omitted' else n} {s['category']}  {place(s)}  {s['reason']}{relates}")


def cmd_visit(args: argparse.Namespace) -> None:
    review.append_log(args.store, "visit", "user", {"visit": {"list": args.list, "stop": args.stop}})


def cmd_log(args: argparse.Namespace) -> None:
    visits: dict[tuple[str, str], list[int]] = {}
    for e in review.log_events("visit", "list", "stop"):
        seen = visits.setdefault((e["project"], e["visit"]["list"]), [])
        if e["visit"]["stop"] not in seen:
            seen.append(e["visit"]["stop"])
    found = False
    for e in review.log_events("list", "id", "branch", "stops"):
        data = e["list"]
        if (args.project and args.project.lower() not in e["project"].lower()) or (args.since and e["at"] < args.since):
            continue
        found = True
        kinds = [s["category"] for s in data["stops"]]
        total, seen = len(kinds) - kinds.count("omitted"), visits.get((e["project"], data["id"]), [])
        read = [n for n in seen if n <= total]
        print(f"{e['at'][:10]} {e['project']} {data['branch']}: read {len(read)} of {total} stops"
              + (f" (in the order {' '.join(map(str, read))})" if read else "")
              + (f"; opened {len(seen) - len(read)} of the {len(kinds) - total} files left out" if len(kinds) > total else ""))
        for n, s in enumerate(data["stops"][:total], 1):
            if read and n not in read:
                print(f"  not read: {n} {s['category']}  {place(s)}  {s['reason']}")
    if not found:
        print(f"no reading lists found in {review.log_dir()}")


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--repo", help="repository directory (default: cwd)")
    sub = p.add_subparsers(dest="cmd", required=True)
    for name, fn in (("changes", cmd_changes), ("save", cmd_save), ("show", cmd_show)):
        sp = sub.add_parser(name)
        sp.set_defaults(fn=fn)
        sp.add_argument("branch", nargs="?")
        if name != "show":
            sp.add_argument("--base", metavar="REV", help="what the PR is compared with")
    lg = sub.add_parser("log")
    lg.set_defaults(fn=cmd_log)
    lg.add_argument("--project", help="part of the project's name, e.g. owner/repo")
    lg.add_argument("--since", metavar="YYYY-MM-DD", help="written on or after this date (UTC)")
    vs = sub.add_parser("visit")
    vs.set_defaults(fn=cmd_visit)
    vs.add_argument("store")
    vs.add_argument("list")
    vs.add_argument("stop", type=int)
    args = p.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()

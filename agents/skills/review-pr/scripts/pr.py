#!/usr/bin/env python3
"""Fetch someone else's PR (GitHub) or MR (GitLab) to review it in Neovim, and store
what an agent finds in it.

    pr.py fetch PR [--only]      get the PR and the open PRs below it in its stack (or
                                 only it) as local branches review/<number>-<branch>;
                                 again to get newer commits. PR: a number or URL
    pr.py list                   the PRs fetched here
    pr.py add BRANCH --model M   store the comments on stdin as findings of an agent
    pr.py remove PR              delete its branch and record; its comments stay

Nothing here writes to GitHub or GitLab: that is post.py. Run it inside the repository, or pass
--repo DIR.

Input of add. Lines are of the file on the branch; with "side": "old", as it was
before, for removed code. Without a path, it is about the whole PR:

    [{"path": "a.py", "lines": "12-14", "body": "What is wrong, for the PR's author."},
     {"body": "There are no tests for the new endpoint."}]

The comments start live: the user approves those to post. They have `author` "agent"
and `agent` {model, run, session?}, where `run` is the same for all those added
together. review.py describes the other fields and the record of a PR.
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import re
import secrets
import subprocess
import sys
import tempfile
import urllib.parse

# the store and the records are shared with address-review
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), "../../address-review/scripts"))
import review  # noqa: E402

PREFIX = "review/"


def run(*cmd: str, repo: str | None) -> str:
    try:
        res = subprocess.run(cmd, cwd=repo, capture_output=True)
    except FileNotFoundError:
        sys.exit(f"pr.py: {cmd[0]} is not installed")
    if res.returncode != 0:
        sys.exit(f"pr.py: {' '.join(cmd[:3])}: {res.stderr.decode(errors='replace').strip()}")
    return res.stdout.decode("utf-8", errors="replace")


# GitHub and GitLab ------------------------------------------------------------
# Both give a PR as {number, url, title, author, state, head, base, sha}, where head
# and base are the names of their branches.


class GitHub:
    FIELDS = "number,url,title,author,state,headRefName,baseRefName,headRefOid,isCrossRepository"

    def __init__(self, project: str, repo: str | None):
        self.project, self.repo = project, repo

    def call(self, *args: str) -> object:
        return json.loads(run("gh", "pr", *args, "-R", self.project, "--json", self.FIELDS, repo=self.repo))

    @staticmethod
    def convert(d: dict) -> dict:
        return {"number": d["number"], "url": d["url"], "title": d["title"], "author": d["author"]["login"],
                "state": d["state"].lower(), "head": d["headRefName"], "base": d["baseRefName"], "sha": d["headRefOid"]}

    def get(self, number: str) -> dict:
        return self.convert(self.call("view", number))

    def with_head(self, branch: str) -> list[dict]:
        """The open PRs of a branch of the project itself, not of a fork."""
        found = self.call("list", "--state", "open", "--head", branch)
        return [self.convert(d) for d in found if not d["isCrossRepository"]]

    def ref(self, number: int) -> str:
        return f"refs/pull/{number}/head"


class GitLab:
    def __init__(self, project: str, repo: str | None):
        host, _, path = project.partition("/")
        self.project = project
        self.host, self.api, self.repo = host, "projects/" + path.replace("/", "%2F") + "/merge_requests", repo

    def call(self, path: str) -> object:
        return json.loads(run("glab", "api", "--hostname", self.host, self.api + path, repo=self.repo))

    @staticmethod
    def convert(d: dict) -> dict:
        return {"number": d["iid"], "url": d["web_url"], "title": d["title"], "author": d["author"]["username"],
                "state": d["state"], "head": d["source_branch"], "base": d["target_branch"], "sha": d["sha"]}

    def get(self, number: str) -> dict:
        return self.convert(self.call("/" + number))

    def with_head(self, branch: str) -> list[dict]:
        found = self.call("?state=opened&source_branch=" + urllib.parse.quote(branch, safe=""))
        return [self.convert(d) for d in found if d["source_project_id"] == d["target_project_id"]]

    def ref(self, number: int) -> str:
        return f"refs/merge-requests/{number}/head"


def find_project(pr: str, repo: str | None) -> tuple[str, GitHub | GitLab, str]:
    """(remote, the service its project is on, number of the PR)"""
    m = re.match(r"https?://([^/]+/.+?)/(?:-/merge_requests|pull)/(\d+)(?:[/?#].*)?$", pr)
    wanted, number = (m[1], m[2]) if m else (None, pr.lstrip("#!"))
    if not number.isdecimal():
        sys.exit(f"pr.py: {pr} is not the number or URL of a PR")
    remotes = {}
    for line in (review.git("config", "--get-regexp", r"^remote\..*\.url$", cwd=repo) or "").splitlines():
        key, _, url = line.partition(" ")
        remotes[key.removeprefix("remote.").removesuffix(".url")] = review.remote_name(url)
    if wanted:
        name = next((n for n, p in remotes.items() if p and p.lower() == wanted.lower()), None)
        if not name:
            sys.exit(f"pr.py: this repository has no remote for {wanted}; run it in a clone of that project")
    else:
        name = "origin"
    project = remotes.get(name)
    if not project:
        sys.exit("pr.py: the remote origin is not on GitHub or GitLab; pass the PR's URL")
    forge = GitHub if "github" in project.split("/")[0] else GitLab
    return name, forge(project, repo), number


# records ----------------------------------------------------------------------


def records(store: str) -> list[dict]:
    paths = glob.glob(os.path.join(glob.escape(os.path.dirname(store)), review.PRS_DIR, "*.json"))
    found = []
    for path in paths:
        with open(path, encoding="utf-8") as f:
            found.append(json.load(f))
    return sorted(found, key=lambda r: (r["url"].rpartition("/")[0], r["number"]))


def save_record(store: str, record: dict) -> None:
    path = review.pr_path(store, record["branch"])
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".pr.")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(record, f, ensure_ascii=False)
    os.replace(tmp, path)


def find_record(store: str, pr: str) -> dict:
    hits = [r for r in records(store) if pr.lstrip("#!") == str(r["number"]) or pr in (r["branch"], r["url"])]
    if len(hits) != 1:
        sys.exit(f"pr.py: {'more than one' if hits else 'no'} fetched PR {pr}")
    return hits[0]


def tip(branch: str, repo: str | None) -> str | None:
    return review.git("rev-parse", "--verify", "--quiet", f"refs/heads/{branch}", cwd=repo)


def check_untouched(record: dict, repo: str | None) -> None:
    """Never drop commits that somebody made on the local branch."""
    sha = tip(record["branch"], repo)
    if sha and sha not in record["heads"]:
        sys.exit(f"pr.py: {record['branch']} has commits that are not from the PR; move them to another branch first")


# commands ---------------------------------------------------------------------


def cmd_fetch(args: argparse.Namespace, store: str) -> None:
    remote, forge, number = find_project(args.pr, args.repo)
    chain = [forge.get(number)]
    trunks = review.trunk_names(args.repo)
    while not args.only and chain[0]["base"] not in trunks:
        below = [p for p in forge.with_head(chain[0]["base"]) if p["number"] not in [c["number"] for c in chain]]
        if not below:
            break
        chain.insert(0, below[0])

    known = {r["url"]: r for r in records(store)}
    new = []
    bottom = f"{remote}/{chain[0]['base']}"
    refs = [f"+refs/heads/{chain[0]['base']}:refs/remotes/{bottom}"]
    for p in chain:
        old = known.get(p["url"])
        branch = old["branch"] if old else f"{PREFIX}{p['number']}-{p['head']}"
        if old:
            check_untouched(old, args.repo)
        elif tip(branch, args.repo):
            sys.exit(f"pr.py: there is already a branch {branch}, which was not fetched by this script")
        refs.append(f"+{forge.ref(p['number'])}:refs/heads/{branch}")
        new.append({"v": 1, "branch": branch, **{k: p[k] for k in ("number", "url", "title", "author")},
                    "base": new[-1]["branch"] if new else bottom, "heads": old["heads"] if old else []})
    run("git", "fetch", "--quiet", "--no-tags", remote, *refs, repo=args.repo)

    starts = []  # of the parts that each are one line of commits: (base, top)
    for p, r in zip(chain, new):
        sha = tip(r["branch"], args.repo)
        before = r["heads"][-1:]
        r["heads"] = [h for h in r["heads"] if h != sha] + [sha]
        save_record(store, r)
        base = review.git("merge-base", r["base"], sha, cwd=args.repo)
        if not base:
            sys.exit(f"pr.py: {r['branch']} and {r['base']} have no common commit")
        state = "" if p["state"] in ("open", "opened") else f", {p['state']}"
        news = f"; new commits since {before[0][:8]}" if before and before != [sha] else ""
        print(f"#{r['number']} {r['title']} (by {r['author']}{state})\n  {r['branch']}{news}")
        print(f"  read its diff with: git diff {base[:12]} {sha[:12]}")
        if starts and base == tip(r["base"], args.repo):
            starts[-1][1] = r["branch"]
        else:
            if starts:
                print(f"  not on the newest commit of {r['base']}, so it opens separately")
            starts.append([r["base"], r["branch"]])
    print("open in Neovim with:")
    for base, top in starts:
        print(f"  :DiffviewStack {base} {top}")


def cmd_list(args: argparse.Namespace, store: str) -> None:
    found = records(store)
    comments = [c for c in review.load_or_warn(store) if c.get("pr") and c.get("status") == "open"]
    for r in found:
        own = [c for c in comments if c["pr"].get("url") == r["url"]]
        approved = sum(1 for c in own if c.get("state") == "approved")
        print(f"#{r['number']} {r['title']} (by {r['author']})  {r['url']}\n  {r['branch']} on {r['base']}; "
              f"comments: {approved} approved, {len(own) - approved} live")
    if not found:
        print("no PRs fetched; get one with: pr.py fetch NUMBER")


def parse_lines(value: object, size: int) -> tuple[int, int] | None:
    m = re.fullmatch(r"\s*(\d+)\s*(?:-\s*(\d+)\s*)?", str(value))
    first, last = (int(m[1]), int(m[2] or m[1])) if m else (0, 0)
    return (first, last) if 1 <= first <= last <= size else None


def cmd_add(args: argparse.Namespace, store: str) -> None:
    record = review.read_pr(store, args.branch)
    if not record:
        sys.exit(f"pr.py: {args.branch} is not the branch of a fetched PR; see pr.py list")
    try:
        given = json.load(sys.stdin)
    except ValueError as e:
        sys.exit(f"pr.py: not JSON: {e}")
    if not isinstance(given, list) or not given:
        sys.exit("pr.py: expected a list with at least one comment")
    head = tip(args.branch, args.repo)
    base = review.git("merge-base", record["base"], head or "", cwd=args.repo)
    if not head or not base:
        sys.exit(f"pr.py: cannot find the commits of {args.branch}; fetch the PR again")
    agent = {"model": args.model, "run": secrets.token_hex(3), "session": os.environ.get("CLAUDE_CODE_SESSION_ID")}
    common = {"status": "open", "state": "live", "author": "agent", "agent": {k: v for k, v in agent.items() if v},
              "created": review.now(), "branch": args.branch, "head_sha": head, "pr": review.pr_field(record)}

    def key(c: dict) -> tuple:
        return tuple(c.get(k) for k in ("branch", "path", "side", "line_start", "line_end", "body"))

    seen = {key(c) for c in review.load_or_warn(store)}
    comments, errors, repeated = [], [], 0
    for n, g in enumerate(given, 1):
        body = g.get("body") if isinstance(g, dict) else None
        if not isinstance(body, str) or not body.strip():
            errors.append(f"comment {n}: no body")
            continue
        c = {"id": "r" + secrets.token_hex(3), **common, "body": body.strip()}
        if g.get("path"):
            side, path = g.get("side") or "new", g["path"]
            if side not in ("old", "new"):
                errors.append(f'comment {n}: side must be "old" or "new"')
                continue
            rev, other = (base, head) if side == "old" else (head, base)
            res = subprocess.run(["git", "show", f"{rev}:{path}"], cwd=args.repo, capture_output=True)
            text = res.stdout.decode("utf-8", errors="replace").removesuffix("\n").split("\n")
            if res.returncode != 0:
                errors.append(f"comment {n}: no file {path} on the {side} side")
                continue
            lines = parse_lines(g.get("lines"), len(text))
            if not lines:
                errors.append(f'comment {n}: lines must look like "12-14" or "12", and {path} has {len(text)}')
                continue
            first, last = lines
            c |= {"rev": rev, "other_rev": other, "side": side, "path": path, "line_start": first, "line_end": last,
                  "code": [line.removesuffix("\r") for line in text[first - 1 : last]]}
        else:
            c["scope"] = "branch"
        if key(c) in seen:
            repeated += 1
            continue
        seen.add(key(c))
        comments.append(c)
    if errors:
        sys.exit("pr.py: nothing saved\n" + "\n".join(f"  {e}" for e in errors))
    for c in comments:
        review.save_change(store, "add", "agent", c, {"comment": c})
        print(f"{c['id']}  {review.where(c)}")
    print(f"saved {len(comments)} comment(s)" + (f"; {repeated} were already there" if repeated else ""))


def cmd_remove(args: argparse.Namespace, store: str) -> None:
    record = find_record(store, args.pr)
    above = [r["branch"] for r in records(store) if r["base"] == record["branch"]]
    if above:
        sys.exit(f"pr.py: {', '.join(above)} is on top of it; remove that first")
    check_untouched(record, args.repo)
    if tip(record["branch"], args.repo):
        run("git", "branch", "--quiet", "-D", record["branch"], repo=args.repo)
    os.remove(review.pr_path(store, record["branch"]))
    print(f"removed {record['branch']}")


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--repo", help="repository directory (default: cwd)")
    sub = p.add_subparsers(dest="cmd", required=True)
    ft = sub.add_parser("fetch")
    ft.set_defaults(fn=cmd_fetch)
    ft.add_argument("pr")
    ft.add_argument("--only", action="store_true", help="without the PRs below it")
    sub.add_parser("list").set_defaults(fn=cmd_list)
    ad = sub.add_parser("add")
    ad.set_defaults(fn=cmd_add)
    ad.add_argument("branch")
    ad.add_argument("--model", required=True, help="the model that wrote the comments")
    rm = sub.add_parser("remove")
    rm.set_defaults(fn=cmd_remove)
    rm.add_argument("pr")
    args = p.parse_args()
    args.fn(args, review.store_path(args.repo))


if __name__ == "__main__":
    try:
        main()
    except OSError as e:
        sys.exit(f"pr.py: {e}")

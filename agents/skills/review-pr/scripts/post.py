#!/usr/bin/env python3
"""Post the approved comments on someone else's PR, as an unsubmitted review.

    post.py PR [--dry-run]       PR: the number, URL or local branch of a fetched PR

Only whoever is logged in to gh or glab sees an unsubmitted review, until they submit
it on GitHub or GitLab. This script never submits one, and deletes nothing there.
GitHub calls it a "pending review", and GitLab's API its comments "draft notes".

What is posted is the text under the last "To post:" in the thread, else the comment.
If an agent wrote it, it begins with "[Agent]". It goes on the line it is about. If the
PR's diff doesn't show that line, or it is about the whole PR, it goes in the summary of
the review on GitHub, and on GitLab in a comment that is on no line.

There is one unsubmitted review of yours per PR; if you have begun one, comments are
added to it. Run it again to post what was approved since, and to update texts that
changed. What you edited there yourself is left alone.

It records in each comment what was posted, `posted`:

    at, id         when, and the ID there: of the comment, or the review if in its summary
    text           as posted
    place          what the text has before the comment itself: a link to the code, or ""
    body, replies  the comment's own text and the number of its replies at that time;
                   if they are still the same, there is nothing new to post
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import urllib.parse

import pr as prs
from pr import review

MARK = "[Agent] "
GAP = "\n\n---\n\n"  # between comments in the summary


# what to post ------------------------------------------------------------------


def final_text(c: dict) -> tuple[str | None, bool, str]:
    """(the text, whether an agent wrote it, or why there is none)"""
    text, by_agent, after = c.get("body") or "", c.get("author") == "agent", -1
    replies = c.get("replies") or []
    for n, r in enumerate(replies):
        if r.get("by") == "agent":
            parts = re.split(r"(?mi)^[ \t*]*To post:[ \t*]*", r.get("body") or "")
            if len(parts) > 1:
                text, by_agent, after = parts[-1], True, n
    if any(r.get("by") == "user" for r in replies[after + 1 :]):
        return None, False, "the user replied after the text to post; propose a new one (reply --discuss)"
    text = text.strip()
    if after >= 0 and text.lower().rstrip(".") in ("", "nothing"):
        return None, False, 'its thread ends in "To post: nothing"'
    return (text, by_agent, "") if text else (None, False, "it has no text")


def compose(place: str, text: str, by_agent: bool) -> str:
    return (MARK if by_agent else "") + place + text.removeprefix(MARK if by_agent else "")


def same(a: str, b: str) -> bool:
    """The sites may change line ends and the space around a text."""
    return a.replace("\r\n", "\n").strip() == b.replace("\r\n", "\n").strip()


# where to post it --------------------------------------------------------------


class Diff:
    """What the PR changes, as the sites show it: with 3 unchanged lines around."""

    def __init__(self, base: str, head: str, repo: str | None):
        self.base, self.head, self.repo = base, head, repo
        fields = prs.run("git", "diff", "--name-status", "-z", "-M", base, head, repo=repo).split("\0")
        self.files = []  # (old path, new path)
        while len(fields) > 1:
            kind, old = fields.pop(0), fields.pop(0)
            self.files.append((old, fields.pop(0) if kind[0] in "RC" else old))

    def lines_of(self, c: dict) -> tuple[int, int] | None:
        """Where the comment's code is now. None if it is gone."""
        first, last, code = c["line_start"], c["line_end"], c.get("code")
        rev = self.base if c.get("side") == "old" else self.head
        if c.get("rev") == rev:
            return first, last
        res = subprocess.run(["git", "show", f"{rev}:{c['path']}"], cwd=self.repo, capture_output=True)
        if res.returncode != 0 or not code:
            return None
        text = [x.removesuffix("\r") for x in res.stdout.decode("utf-8", errors="replace").split("\n")]
        code = [x.removesuffix("\r") for x in code]
        hits = [n for n in range(len(text) - len(code) + 1) if text[n : n + len(code)] == code]
        if not hits:
            return None
        at = min(hits, key=lambda n: abs(n + 1 - first)) + 1
        return at, at + len(code) - 1

    def hunks(self, old: str, new: str) -> list[list[tuple[int | None, int | None]]]:
        """The lines of each hunk, as (line before, line after)."""
        out = prs.run("git", "diff", "--no-color", "--no-ext-diff", "--no-textconv", "-U3", "--inter-hunk-context=0",
                      "--diff-algorithm=myers", "-M", self.base, self.head, "--", *{old, new}, repo=self.repo)
        found: list[list[tuple[int | None, int | None]]] = []
        a = b = 0
        for line in out.split("\n"):
            m = re.match(r"@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@", line)
            if m:
                a, b = int(m[1]), int(m[2])
                found.append([])
            elif found and line[:1] in (" ", "-", "+"):
                found[-1].append((None if line[0] == "+" else a, None if line[0] == "-" else b))
                a, b = a + (line[0] != "+"), b + (line[0] != "-")
        return found

    def place(self, c: dict, first: int, last: int) -> dict | None:
        """{old_path, new_path, start, end}, where start and end are (line before, line
        after). None if the diff doesn't show the lines."""
        side = 0 if c.get("side") == "old" else 1
        for paths in self.files:
            if paths[side] != c["path"]:
                continue
            for hunk in reversed(self.hunks(*paths)):
                shown = [x for x in hunk if x[side] and first <= x[side] <= last]
                if side == 0:  # the removed lines, not the unchanged ones between them
                    shown = [x for x in shown if x[1] is None] or shown
                if shown:
                    return {"old_path": paths[0], "new_path": paths[1], "start": shown[0], "end": shown[-1]}
        return None


# GitHub and GitLab -------------------------------------------------------------
# An unsubmitted review: `notes` has the text of each comment in it by ID, and
# `summary` the text of the review itself, which GitLab doesn't have.


class GitHubReview:
    LINK = "https://{}/blob/{}/{}#L{}-L{}"
    FIND = """query($owner: String!, $name: String!, $number: Int!, $after: String) {
      repository(owner: $owner, name: $name) { pullRequest(number: $number) { id
        reviews(states: PENDING, first: 20) { nodes { id body viewerDidAuthor commit { oid }
          comments(first: 100, after: $after) { nodes { id body } pageInfo { hasNextPage endCursor } } } } } } }"""
    CREATE = """mutation($input: AddPullRequestReviewInput!) {
      addPullRequestReview(input: $input) { pullRequestReview { id } } }"""
    ADD = """mutation($input: AddPullRequestReviewThreadInput!) {
      addPullRequestReviewThread(input: $input) { thread { comments(first: 1) { nodes { id } } } } }"""
    EDIT = """mutation($input: UpdatePullRequestReviewCommentInput!) {
      updatePullRequestReviewComment(input: $input) { pullRequestReviewComment { id } } }"""
    EDIT_SUMMARY = """mutation($input: UpdatePullRequestReviewInput!) {
      updatePullRequestReview(input: $input) { pullRequestReview { id } } }"""

    def __init__(self, forge: prs.GitHub, record: dict, diff: Diff):
        self.host, owner, name = forge.project.split("/")
        self.repo, self.head = forge.repo, diff.head
        self.id, self.summary, self.notes = None, "", {}
        after = None
        while True:
            variables = {"owner": owner, "name": name, "number": record["number"], "after": after}
            pull = self.call(self.FIND, variables)["repository"]["pullRequest"]
            self.pull = pull["id"]
            mine = next((r for r in pull["reviews"]["nodes"] if r["viewerDidAuthor"]), None)
            if not mine:
                return
            self.id, self.summary, self.commit = mine["id"], mine["body"], (mine["commit"] or {}).get("oid")
            self.notes |= {n["id"]: n["body"] for n in mine["comments"]["nodes"]}
            if not mine["comments"]["pageInfo"]["hasNextPage"]:
                break
            after = mine["comments"]["pageInfo"]["endCursor"]
        if self.commit != self.head:
            sys.exit("post.py: you have an unsubmitted review there that was begun on an older commit, so the lines may "
                     "differ. Submit or discard it first")

    def call(self, query: str, variables: dict) -> dict:
        body = json.dumps({"query": query, "variables": variables})
        return json.loads(send(body, "gh", "api", "graphql", "--hostname", self.host, repo=self.repo))["data"]

    def begin(self) -> None:
        if not self.id:  # without an `event`, which would submit it
            made = self.call(self.CREATE, {"input": {"pullRequestId": self.pull, "commitOID": self.head}})
            self.id = made["addPullRequestReview"]["pullRequestReview"]["id"]

    def add(self, text: str, place: dict) -> str | None:
        """Returns its ID, or None if GitHub doesn't take a comment on that line."""
        def line(x: tuple) -> tuple:
            return ("LEFT", x[0]) if x[1] is None else ("RIGHT", x[1])

        self.begin()
        (side, end), (start_side, start) = line(place["end"]), line(place["start"])
        path = place["new_path"]
        given = {"pullRequestReviewId": self.id, "path": path, "body": text, "line": end, "side": side}
        if (start_side, start) != (side, end):
            given |= {"startLine": start, "startSide": start_side}
        thread = self.call(self.ADD, {"input": given})["addPullRequestReviewThread"]["thread"]
        return thread["comments"]["nodes"][0]["id"] if thread else None

    def add_general(self, text: str) -> str:
        self.begin()
        self.set_summary(self.summary + GAP + text if self.summary.strip() else text)
        return self.id

    def set_summary(self, text: str) -> None:
        self.call(self.EDIT_SUMMARY, {"input": {"pullRequestReviewId": self.id, "body": text}})
        self.summary = text

    def edit(self, ident: str, text: str) -> None:
        self.call(self.EDIT, {"input": {"pullRequestReviewCommentId": ident, "body": text}})


class GitLabReview:
    LINK = "https://{}/-/blob/{}/{}#L{}-{}"
    id, summary = None, ""

    def __init__(self, forge: prs.GitLab, record: dict, diff: Diff):
        self.forge, self.path = forge, f"{forge.api}/{record['number']}"
        self.refs = json.loads(self.call("GET", ""))["diff_refs"]
        self.notes, page = {}, 1
        while found := json.loads(self.call("GET", f"/draft_notes?per_page=100&page={page}")):
            self.notes |= {n["id"]: n["note"] for n in found}
            page += 1

    def call(self, method: str, path: str, **body: object) -> str:
        cmd = ["glab", "api", "--hostname", self.forge.host, "-X", method, self.path + path]
        if not body:
            return prs.run(*cmd, repo=self.forge.repo)
        return send(json.dumps(body), *cmd, "-H", "Content-Type: application/json", repo=self.forge.repo)

    def add(self, text: str, place: dict) -> int:
        """On the last line: the API has ranges, but not documented well enough to use."""
        old, new = place["end"]
        position = {"position_type": "text", **self.refs, "old_path": place["old_path"], "new_path": place["new_path"],
                    **({"old_line": old} if old else {}), **({"new_line": new} if new else {})}
        return json.loads(self.call("POST", "/draft_notes", note=text, position=position))["id"]

    def add_general(self, text: str) -> int:
        return json.loads(self.call("POST", "/draft_notes", note=text))["id"]

    def edit(self, ident: int, text: str) -> None:
        self.call("PUT", f"/draft_notes/{ident}", note=text)


def send(body: str, *cmd: str, repo: str | None) -> str:
    res = subprocess.run([*cmd, "--input", "-"], cwd=repo, input=body.encode(), capture_output=True)
    if res.returncode != 0:
        why = (res.stderr + b"\n" + res.stdout).decode(errors="replace").strip()
        sys.exit(f"post.py: stopped: {cmd[0]}: {why}\nWhat was posted before this is recorded; run it again to go on")
    return res.stdout.decode("utf-8", errors="replace")


# command -----------------------------------------------------------------------


class Poster:
    def __init__(self, store: str, there: GitHubReview | GitLabReview, diff: Diff, project: str, dry: bool):
        self.store, self.there, self.diff, self.project, self.dry = store, there, diff, project, dry
        self.skipped: list[str] = []

    def skip(self, c: dict, why: str) -> None:
        self.skipped.append(f"{c['id']}  {review.where(c)}: {why}")

    def done(self, c: dict, what: str, ident: str | int | None, place: str, text: str) -> None:
        print(f"{c['id']}  {review.where(c)}: {what}")
        if self.dry:
            print("\n".join(f"  | {line}" for line in text.splitlines()))
            return
        posted = {"at": review.now(), "id": ident, "text": text, "place": place,
                  "body": c.get("body"), "replies": len(c.get("replies") or [])}
        review.save_change(self.store, "post", "agent", c, {"set": {"posted": posted}})

    def post(self, c: dict) -> None:
        text, by_agent, why = final_text(c)
        if text is None:
            self.skip(c, why)
        elif c.get("posted"):
            self.update(c, text, by_agent)
        else:
            self.add(c, text, by_agent)

    def add(self, c: dict, text: str, by_agent: bool) -> None:
        there, place, link = self.there, None, ""
        if c.get("path"):
            lines = self.diff.lines_of(c)
            if not lines:
                self.skip(c, "its code is no longer in the PR; check whether the comment still holds")
                return
            place = self.diff.place(c, *lines)
            rev = self.diff.base if c.get("side") == "old" else self.diff.head
            span = f"{lines[0]}-{lines[1]}" if lines[1] > lines[0] else str(lines[0])
            url = there.LINK.format(self.project, rev, urllib.parse.quote(c["path"]), *lines)
            link = f"[{c['path']}:{span}]({url}): "
        # a run that was cut off may have posted it and not recorded that
        if place:
            full = compose("", text, by_agent)
            ident = next((i for i, body in there.notes.items() if same(body, full)), None)
            if ident:
                there.notes.pop(ident)
                self.done(c, "was already there", ident, "", full)
                return
            if self.dry or (ident := there.add(full, place)):
                self.done(c, "on its line", ident, "", full)
                return
        full = compose(link, text, by_agent)
        if full in there.summary:
            self.done(c, "was already there", there.id, link, full)
            return
        ident = None if self.dry else there.add_general(full)
        self.done(c, "not on a line: in the summary" if isinstance(there, GitHubReview) else "not on a line", ident, link,
                  full)

    def update(self, c: dict, text: str, by_agent: bool) -> None:
        there, old = self.there, c["posted"]
        full = compose(old["place"], text, by_agent)
        in_summary = there.id is not None and old["id"] == there.id
        changed = not same(full, old["text"])
        if not in_summary and old["id"] not in there.notes:
            if changed:
                self.skip(c, "its text changed, but you submitted or deleted the posted one")
            return
        if not changed:
            if not review.is_posted(c) and not self.dry:
                self.done(c, "its text is the same", old["id"], old["place"], old["text"])
            return
        found = old["text"] in there.summary if in_summary else same(there.notes[old["id"]], old["text"])
        if not found:
            self.skip(c, "its text changed, but you edited the posted one there; that is left as it is")
            return
        if not self.dry and in_summary:
            there.set_summary(there.summary.replace(old["text"], full, 1))
        elif not self.dry:
            there.edit(old["id"], full)
        self.done(c, "updated", old["id"], old["place"], full)


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--repo", help="repository directory (default: cwd)")
    p.add_argument("pr")
    p.add_argument("--dry-run", action="store_true", help="show what would be posted")
    args = p.parse_args()
    store = review.store_path(args.repo)
    record = prs.find_record(store, args.pr)
    _, forge, number = prs.find_project(record["url"], args.repo)
    now = forge.get(number)
    if now["state"] not in ("open", "opened"):
        sys.exit(f"post.py: the PR is {now['state']}")
    head = record["heads"][-1]
    if now["sha"] != head:
        sys.exit(f"post.py: the PR has newer commits; run pr.py fetch {number} first")
    base = review.git("merge-base", record["base"], head, cwd=args.repo)
    if not base:
        sys.exit(f"post.py: cannot find the commits of {record['branch']}; fetch the PR again")

    comments = [c for c in review.load_or_warn(store) if (c.get("pr") or {}).get("url") == record["url"]]
    approved = [c for c in comments if c.get("status") == "open" and c.get("state") == "approved"]
    diff = Diff(base, head, args.repo)
    there = (GitHubReview if isinstance(forge, prs.GitHub) else GitLabReview)(forge, record, diff)
    poster = Poster(store, there, diff, forge.project, args.dry_run)
    # a comment that is posted already must not be taken for one that isn't recorded
    known = {c["posted"]["id"] for c in comments if c.get("posted")}
    mine = there.notes
    there.notes = {i: body for i, body in mine.items() if i not in known}
    for c in [c for c in approved if not c.get("posted")]:
        poster.post(c)
    there.notes = mine
    for c in [c for c in approved if c.get("posted")]:
        poster.post(c)

    for c in comments:  # approved and posted, and then withdrawn
        if c.get("posted") and c not in approved and (c["posted"]["id"] in mine or c["posted"]["id"] == there.id):
            poster.skip(c, "no longer approved, but still in your unsubmitted review; delete it there if it should go")
    if poster.skipped:
        print("for you to look at:")
        print("\n".join(f"  {line}" for line in poster.skipped))
    waiting = sum(1 for c in approved if review.is_posted(c))
    if args.dry_run:
        print("nothing was posted (--dry-run)")
    else:
        print(f"{waiting} of {len(approved)} approved comments are posted. Only you see those in an unsubmitted review, "
              f"until you submit it at {record['url']}")


if __name__ == "__main__":
    try:
        main()
    except OSError as e:
        sys.exit(f"post.py: {e}")

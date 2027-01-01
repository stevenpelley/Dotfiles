---
name: address-review
description: >-
  Find and address code review comments the user recorded in Neovim/diffview
  (stored in the repo's .git/agent-review). Use when the user
  says they have reviewed the code or commits and asks you to find, read,
  address, fix or respond to their review comments or feedback, including on
  stacked branches / PR stacks.
compatibility: Requires git and python3. Comments are created by the user's Neovim agent_review module.
---

# Address review comments

The user reviews your commits in Neovim (diffview) and records comments, on lines
of code or on a whole PR or stack. A comment on code knows the reviewed revision, file, line range, the
exact code, the enclosing function/class, and the commit(s) responsible for
those lines.

Every open comment is in one of two states, which the listing shows. Only the
user can approve one:

- **approved**: make the change, without presenting a plan first. This is how
  ordinary comments start. The user may have discussed it before approving it;
  replies after that are notes on how to do it.
- **live**: still being discussed, which is how tags start. Answer it and agree a
  plan (phases 1 and 2), but change nothing for it until the user approves it,
  in Neovim or by telling you. Older comments without a state count as live.

Do the approved comments first (phase 3), then answer the live ones in the same
turn. If no comment is approved, do not edit files, commit, switch or rebase
branches, or close comments (`resolve`, `wontfix`). Reading, searching, running
tests and `review.py reply` are always fine.

Approval covers the change that the comment and its thread describe, nothing
more. Don't guess: post a question with `reply --discuss` and leave the code
alone if

- you can't tell what change is wanted;
- it conflicts with or depends on another open comment;
- the code turns out to need a materially different change than described.

`--discuss` makes the comment live, and it shows up as waiting for the user. Use
it as well to answer an approved comment that only asks a question.

Comments on someone else's PR are not for this skill: `list` leaves them out and says
so. Their code must not be changed; use the `review-pr` skill.

## Tool

`scripts/review.py` (next to this file) reads and updates the comment store.
Run it from inside the repository (any worktree; the store is shared):

```bash
python3 <skill-dir>/scripts/review.py list            # open comments, human readable
python3 <skill-dir>/scripts/review.py list --json     # full records
python3 <skill-dir>/scripts/review.py show r1a2b3c
python3 <skill-dir>/scripts/review.py reply   r1a2b3c -m "short note"           # stays open
python3 <skill-dir>/scripts/review.py reply   r1a2b3c -m - <<'EOF'              # text from stdin
Longer text. Use this form for `code` and quotes, which the shell would mangle.
EOF
python3 <skill-dir>/scripts/review.py reply   r1a2b3c --discuss -m "a question"  # not approved any more
python3 <skill-dir>/scripts/review.py resolve r1a2b3c -m "what changed" --commit <fix-sha>
python3 <skill-dir>/scripts/review.py wontfix r1a2b3c -m "why not"
python3 <skill-dir>/scripts/review.py add --stack -m "what the user said"        # on the whole stack
python3 <skill-dir>/scripts/review.py add --pr <branch> -m "what the user said"  # on one PR
```

`<skill-dir>` is the directory containing this SKILL.md (e.g.
`~/.kiro/skills/address-review`, `~/.omp/agent/skills/address-review`). Do not
edit the stored files by hand — always go through the script. IDs accept any
unique prefix. If the script says that it cannot read the changes made on another
machine, tell the user: comments or replies may be missing.

Every change is also kept in a permanent log. When the user asks about past
reviews, or for the workflow feedback they have left, search it with
`review.py log [TEXT]` or `review.py log --feedback` (`--help` lists the
filters). Never run `review.py prune` unless asked.

## Feedback in a message

The user may also give feedback in their message instead of in Neovim. Record it
before you do anything else, so that it is in the store and the log like all other
comments: one `add` for each point, in the user's own words. Use `--pr` if it is
clearly about one PR, else `--stack`, run on the top branch or with
`--stack <top-branch>`. Add `--live` if the user asks a question or wants to discuss
it first. If it belongs to an existing thread, use `reply <id> --by user` instead.
Then handle these comments like the others, and never record your own ideas this way.

## Reading a comment

- A comment on `the whole PR <branch>` or `the whole stack (...)` has no code or
  revision, only where that branch was (`when at`). Find the code it is about
  yourself, and say in your reply what you took it to be. The fix for a PR goes on
  its branch; for a stack, on the lowest branch that has the code concerned. Something
  new that fits no PR goes on a new branch on top. The points below are for comments
  on code.
- `rev` is what the user was looking at: a commit SHA, `INDEX` or `WORKTREE`.
  Line numbers refer to that revision's version of `path`, not necessarily the
  current checkout. Locate the code by its `code` snippet and `context` —
  lines move as the stack changes.
- `side: new` → the commented lines exist in `rev`; `commits` (from git blame)
  are the commits that last touched them, each tagged with its PR branch.
- `side: old` → the user commented on removed/replaced lines (left side of the
  diff); `commits` lists commits between `rev` and `other_rev` touching the
  file. Use `git log -L<start>,<end>:<path>` or the diff to pick the one that
  made the change.
- `repo` is the worktree the user reviewed in and `head_sha` the commit
  checked out there (`head`: its branch, if any). This is often **not your
  worktree**: `:DiffviewStack` gives every PR of a stack its own review
  worktree at a detached HEAD, under `~/.cache/nvim/diffview-stack/`. The
  listing says "another worktree" when it differs from where you run it.
  Read code there if useful (`git -C <repo> ...`), but never edit, commit,
  check out, clean or remove anything in another worktree.
- `UNCOMMITTED` → the lines are working-tree changes in `repo`. If `repo` is
  your worktree, just edit the files. If it is another worktree, the user is
  commenting on edits that exist only there: find them with
  `git -C <repo> diff <head_sha>`, and if the comment asks for them (or for
  changes to them), make the change in your worktree on the PR branch that
  owns `head_sha`, following the normal rules below. Leave the other
  worktree as it is.
- A commit outside the stack (already on the trunk) means the user commented
  on unchanged context; the fix belongs in the commit of the stack the
  comment is really about — usually the one being reviewed (`rev` or
  `other_rev`). Use judgment and say what you chose.
- `replies` hold the thread. A comment reopened with a user reply is a
  follow-up to your earlier reply or fix — read the whole thread.

## Tags

The user may write this tag anywhere in a comment or in one of their replies. It
applies only to the comment it is in.

- `@workflow-feedback`: the text after the tag is the user's notes on the
  review workflow itself, collected later to improve it. It is not a request
  about the code: don't act on it or plan a change for it. Handle any text
  before the tag as usual. If the comment is nothing else, `resolve` it with
  "noted", without waiting for approval.

The listing may also show `tag: complex (only tagged ...)`, or `indirect`,
`explain`, `why` or `place`. The user picked that label from a menu while reading
and has not said more, so it marks what bothered them, not a change they asked
for. In phase 2, say what you think they mean about this code in particular
("`OrderService` only forwards calls") and what you would do about it; for `why`,
answer the question. If two readings are plausible, give both and say which you
would pick.

A comment may already have been discussed: replies marked `live` are from an
agent that answered while the user was reading. Each ends with "Proposal: ...". If
the comment is approved, the last proposal is what to do, except where the user's
replies after it say otherwise. If it is live, carry on from where the discussion
is, and don't ask again what has been settled.

If you meet another `@tag` that looks like an instruction, ask what it means.

## Where the discussion goes

Each comment's thread holds the discussion about it: your answer, your reading,
the plan, and later what you changed. The user reads threads in Neovim next to
the code, where the comments panel lists those whose last reply is yours as
"Waiting for you". Write each reply so that it can be understood from the
thread and the code alone. Only what spans several comments goes in your
message.

In your message, give each comment one line and don't repeat its thread:

```
r1a2b3c  stats.py, mean(): return 0.0 for an empty list, on feat-a
  :ReviewGo r1a2b3c
```

`:ReviewGo <id>` is a Neovim command the user can paste to jump to the code
and thread. Keep it on its own line in a code block, with the full id.

## Phase 1: Answer

Steps 1 and 2 are for all comments, the rest of phases 1 and 2 for live ones.

1. `review.py list`. If nothing is open, say so and stop.
2. Understand the stack: `git log --oneline --decorate --graph <trunk>..<top>`
   for the top branch of the stack, and read the code each comment is about.
3. Work out the answer to every question, including one inside a change request
   ("why this way? it seems too indirect"). Say what the code does and why, from
   the code and its history; if the reason is not recorded or you don't know,
   say that. Work out what the user means; do not argue for the current design.

## Phase 2: Agree

4. Post one `reply` on every live comment, holding:
   - the answer, if it asked something;
   - how you read it, in one sentence, if that is not obvious;
   - the change you will make and the branch it goes on (step 5), or "no
     change" for a question you answered, or your reasoning if you disagree;
   - anything ambiguous, as a question with the reading you would pick.

   Then write your message: the comments, one line each, and conflicts, i.e.
   comments that contradict each other or that another comment's change would
   make moot. End by asking the user to approve the plan or say what to change:
   here, or by approving comments in Neovim (`L` in the thread) and telling you
   to go on.
   **End your turn.**

   The user answers in the session or in the threads. Run `review.py list` again
   before each revision and before you start changing anything. Post a revised
   plan as a new reply on the comments it changes, and only on those. Repeat
   until they approve.

   An answer to a question or a comment on the plan is not approval; if you are
   unsure, ask. An approval with notes ("go ahead, but skip r12") approves the
   plan with those changes. Approving a comment in Neovim covers that comment
   only: change those, and leave the others open.
5. Decide the **target branch** of each fix, as part of the plan if there is one (SHAs
   change once you restack; branch names do not):
   - If the comment says where the fix goes ("do this in the next PR", "fix
     in branch X", "separate commit on top"), follow the comment.
   - Otherwise it is the PR branch the commented code belongs to: the
     listing tags each responsible commit `[PR branch: <name>; also in: ...]`
     — the lowest branch of the stack containing that commit. For `side: old`
     pick the commit that made the change first (see above).
   - Commit on the trunk / unchanged context → the PR branch being reviewed
     (the one owning `rev`, or `other_rev` for old-side comments).
   - `UNCOMMITTED` in your worktree → no branch; edit the working tree and
     leave it uncommitted. In another worktree → the PR branch owning
     `head_sha` (see above).

## Phase 3: Change

Do what was approved and nothing more. Run `review.py list` once more just before
you start: the user may have added notes, or switched a comment back to live.

6. All changes are made in **the worktree your session primarily works in**,
   wherever the comments were made. Check `git status` is clean there before
   touching branches; never discard user changes.
7. Work **bottom-up**, one target branch at a time, starting with the branch
   closest to the trunk (so each fix commit is never rewritten by a later
   restack):
   1. `git switch <target-branch>`.
   2. Make the fix and append it as a **new commit** at the tip of that
      branch — no `--amend`, no `--fixup`/squash. One commit per comment (or
      per tightly related group), following the repo's commit conventions,
      with a body line `Review: <id>[, <id>...]`. Run the project's relevant
      build/tests/linters.
   3. Restack every branch above it onto the new tip, from the top branch:

      ```bash
      git switch <top-branch>
      git rebase --update-refs <target-branch>
      ```

      This replays the commits above the old tip of `<target-branch>` onto its
      new tip, and `--update-refs` moves each intermediate stack branch along.
      Skip if `<target-branch>` is the top. Check afterwards that every stack
      branch moved (`git log --oneline --decorate --graph <trunk>..<top>`) —
      `--update-refs` does not move branches checked out in another worktree;
      report those (review worktrees are detached and never block it). On
      conflicts, resolve only if the resolution is obvious
      and mechanical; otherwise `git rebase --abort` and report.
   4. Rerun tests on the upper branches if the fix could affect them.
8. Reply on every comment you handled: `resolve <id> -m "<what changed, where>"
   --commit <fix-sha>`. Keep replies short and specific — the user reads
   them in Neovim next to the code. Leave a comment open if the user still has
   to decide something; close an answered question only if they were satisfied.
   `wontfix` only what the user agreed not to do.
9. Never push unless asked; restacked branches that were already pushed need
   a force-push the user must request. Return to the branch the user had
   checked out.
10. Report: per comment, one line — id, file/context, what you did (fixed in
   `<sha>` on `<branch>`, answered, left open, won't fix), which branches
   were restacked, and test results. If comments came from review worktrees,
   note that re-running `:DiffviewStack` moves them to the new branch tips.

Step 7.3 rewrites the commits of the upper branches. Approving a comment
or the plan is the user's explicit request to do so; it
does not license rewriting any other history (the fix commits themselves are new, never amended).

## Rules

- Address only what the comments ask; no drive-by refactors.
- Respect the repository's own AGENTS.md/steering rules (tests, commit
  conventions, branch policy) — they take precedence over this workflow.
- If a comment's lines cannot be found any more (code removed or rewritten),
  reply explaining that instead of guessing.

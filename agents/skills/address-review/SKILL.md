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

The user reviews your commits in Neovim (diffview) and records line-anchored
comments. Each comment knows the reviewed revision, file, line range, the
exact code, the enclosing function/class, and the commit(s) responsible for
those lines.

This is a conversation in three phases, and nothing is edited before the
third, except for comments tagged `@no-approval` (see Tags):

1. **Answer**: respond to every question.
2. **Agree**: show how you read each comment and what you plan to change, and
   discuss it until the user approves.
3. **Change**: fix each comment with a new commit on the PR branch it belongs
   to, restack the branches above it, reply to each comment, and report back.

Being asked to "address the comments" starts phase 1. It is not approval.
Until the user approves the plan, do not edit files, commit, switch or rebase
branches, or close comments (`resolve`, `wontfix`). Reading, searching, running
tests and `review.py reply` are fine.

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
python3 <skill-dir>/scripts/review.py resolve r1a2b3c -m "what changed" --commit <fix-sha>
python3 <skill-dir>/scripts/review.py wontfix r1a2b3c -m "why not"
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

## Reading a comment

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

The user marks comments with these tags, anywhere in a comment or in one of
their replies. A tag applies only to the comment it is in.

- `@no-approval`: make this change without discussing it or waiting for
  approval. Do these first, following phase 3, then go through phases 1 and 2
  for the other comments in the same turn. If you can't tell what change is
  wanted, or it conflicts with or depends on another open comment, don't
  guess: treat it as an ordinary comment and say why.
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

A tag may already have been discussed: replies marked `live` are from an agent
that answered while the user was reading. If the thread ends with "Agreed: ...",
that sentence is the comment: plan from it, and don't ask about its meaning
again. It settles what the user wants, but is not approval to change the code.
If the discussion stopped before that, carry on from where it is.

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

1. `review.py list`. If nothing is open, say so and stop.
2. Understand the stack: `git log --oneline --decorate --graph <trunk>..<top>`
   for the top branch of the stack, and read the code each comment is about.
3. Work out the answer to every question, including one inside a change request
   ("why this way? it seems too indirect"). Say what the code does and why, from
   the code and its history; if the reason is not recorded or you don't know,
   say that. Work out what the user means; do not argue for the current design.

## Phase 2: Agree

4. Post one `reply` on every open comment, holding:
   - the answer, if it asked something;
   - how you read it, in one sentence, if that is not obvious;
   - the change you will make and the branch it goes on (step 5), or "no
     change" for a question you answered, or your reasoning if you disagree;
   - anything ambiguous, as a question with the reading you would pick.

   Then write your message: the comments, one line each, and conflicts, i.e.
   comments that contradict each other or that another comment's change would
   make moot. End by asking the user to approve the plan or say what to change.
   **End your turn.**

   The user answers in the session or in the threads. Run `review.py list` again
   before each revision and before you start changing anything. Post a revised
   plan as a new reply on the comments it changes, and only on those. Repeat
   until they approve.

   An answer to a question or a comment on the plan is not approval; if you are
   unsure, ask. An approval with notes ("go ahead, but skip r12") approves the
   plan with those changes. An approval in a thread covers that comment only:
   change those, and leave the others open.
5. Decide the **target branch** of each fix as part of the plan (SHAs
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

Do what was agreed (or what the `@no-approval` comment says) and nothing more.
If the code turns out to need a materially different change, stop and take
that comment to phase 2.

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

Step 7.3 rewrites the commits of the upper branches. Approving the plan, or
tagging a comment `@no-approval`, is the user's explicit request to do so; it
does not license rewriting any other history (the fix commits themselves are new, never amended).

## Rules

- Address only what the comments ask; no drive-by refactors.
- Respect the repository's own AGENTS.md/steering rules (tests, commit
  conventions, branch policy) — they take precedence over this workflow.
- If a comment's lines cannot be found any more (code removed or rewritten),
  reply explaining that instead of guessing.

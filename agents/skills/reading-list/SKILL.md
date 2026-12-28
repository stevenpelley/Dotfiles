---
name: reading-list
description: >-
  Write a reading list for the user's code review: the changes of a branch or
  PR stack in the order to read them, shown in the user's Neovim. Use when the
  user asks for a reading list or reading order, asks where to start reading a
  change, or asks you to prepare commits, a branch or a PR stack for their review.
compatibility: Requires git and python3. Shown by the user's Neovim agent_review module.
---

# Write a reading list

The user reviews each PR branch as one diff in Neovim. A reading list takes them
through it stop by stop, in the order that finds the serious objections first. It
says where to look and why. It does not review or defend the code.

Write one list for each branch of the stack, bottom first, unless the user names
one. Lists are stored inside `.git`; don't change any code or commit.

## Steps

1. Find the branches: `git log --oneline --decorate --graph <trunk>..<top>`.
2. For each branch, list what changed, by file and line range:

   ```bash
   python3 <skill-dir>/scripts/reading_list.py changes <branch>
   ```

   It prints the commits it compares. The base is the branch below; pass `--base`
   here and to `save` if the PR has another one.
3. Read that diff, and enough of the code around it to know how the parts relate.
   Do this even if you wrote the code: the diff may hold things you forgot.
4. Save the list:

   ```bash
   python3 <skill-dir>/scripts/reading_list.py save <branch> <<'EOF'
   {"shape": "Adds an Order type, a repository that stores it, and a checkout step that uses both.",
    "stops": [
      {"path": "order.py", "lines": "12-40", "category": "types",
       "reason": "Order has a status and a cancelled flag, which can disagree"},
      {"path": "order_repo.py", "lines": "8-31", "category": "data",
       "reason": "save() overwrites the row without checking its version", "relates_to": [1]},
      {"path": "old_orders.py", "category": "skim", "reason": "deleted; nothing imports it any more"}]}
   EOF
   ```

   If anything is wrong, it says what, and saves nothing. Otherwise it prints the
   changes that no stop covers. The user sees those too, as "Left out by the
   agent". Add a stop for any that deserve one and save again; leaving out the
   rest is fine.
5. Tell the user which branches have a list, in one line each, and to open them
   with `:DiffviewStack`, then `<leader>ro`. Don't repeat the lists.

`<skill-dir>` is the directory containing this SKILL.md.

## Choosing stops

- **Order:** first whatever could make the rest not worth reading, such as a
  design choice, a new type or an interface. Then usually data access, logic and
  tests. Put a stop earlier if you doubt it, or if the user is likely to object.
- **Size:** a stop is one thing to judge: a function, a type, a hunk. Split a
  large new file into the parts that matter. Give `lines` for the file as it is on
  the branch, or, with `"side": "old"`, as it was before, for removed code.
- **Whole files:** leave out `lines` only for files to skim, or that are one stop
  anyway.
- **Number:** usually 5 to 15 for a branch, fewer for a small one.
- `category`: `types` (types, interfaces, schemas), `data` (database and storage
  access), `logic`, `tests`, or `skim` (renames, moves, generated or mechanical
  changes), which goes last.
- `reason`: at most 15 words on what to judge there, not what the diff already
  shows. "Retries on every error, also ones that cannot succeed", not "adds retry
  logic". Name the weak spots you know of, including shortcuts you took.
- `relates_to`: positions of the stops needed to understand this one, or that
  would change with it.
- `shape`: at most 3 sentences on the types and layers the branch adds or removes,
  readable in a minute by someone who has not seen the code.

## Afterwards

A list belongs to the commit it was written for. If the branch changes, Neovim
still finds the stops by their code, but says that the list is old. Write a new
one when the user asks.

When the user asks how useful the lists are, `reading_list.py log` shows which
stops of each list they opened, and in what order.

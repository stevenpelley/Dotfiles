#!/usr/bin/env python3
"""Claude Code hook: no edits during address-review until the user approves.

The address-review skill answers the reviewer's comments and presents a plan
before it changes anything. This hook enforces that, because an agent can run
past "wait for approval". install.sh (link_claude_review_gate) registers it in
~/.claude/settings.json for two events:

  UserPromptSubmit  "/address-review"          arms the gate
                    "approve plan"             opens it (first line of the
                                               prompt; more lines are notes)
                    "cancel review"            removes it
  PreToolUse        Skill address-review       arms it (the model started it)
                    Edit, Write, Bash, ...     refused while armed, if they
                                               would change a git repository

State is one file per session, so other sessions are unaffected and a resumed
session is still gated. It can't live in the skill's own frontmatter hooks:
those are lost when a session is resumed (Claude Code 2.1.353).

This stops an over-eager agent, not a hostile one. Bash commands are checked by
what they look like: build tools, formatters and scripts that write files pass.
A forked session has a new ID and starts without the gate.

Exit 0 lets the call proceed; exit 2 refuses it, with stderr shown to the agent.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import sys
import time

SKILL = "address-review"  # or <plugin>:address-review
EDIT_TOOLS = ("Edit", "MultiEdit", "Write", "NotebookEdit")
KEEP_DAYS = 30

BLOCKED = (
    "address-review gate: {what} is refused until the reviewer approves the plan. "
    "Don't work around this. Answer their questions, present the plan, and end your "
    "turn; the reviewer replies `approve plan` to open the gate."
)


# state ------------------------------------------------------------------------


def state_dir() -> str:
    base = os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state")
    return os.path.join(base, "review-gate")


def state_file(session: str) -> str:
    return os.path.join(state_dir(), re.sub(r"[^A-Za-z0-9_-]", "_", session))


def read_state(session: str) -> str | None:
    try:
        with open(state_file(session), encoding="utf-8") as f:
            return f.read().strip()
    except FileNotFoundError:
        return None


def write_state(session: str, state: str) -> None:
    os.makedirs(state_dir(), exist_ok=True)
    with open(state_file(session), "w", encoding="utf-8") as f:
        f.write(state + "\n")


def prune() -> None:
    for e in os.scandir(state_dir()):
        if e.is_file() and time.time() - e.stat().st_mtime > KEEP_DAYS * 86400:
            os.unlink(e.path)


# which files are protected ------------------------------------------------------


def protected(path: str, cwd: str) -> bool:
    """Inside a git repository, or the gate's own files. Temporary files and
    the agent's notes elsewhere stay writable."""
    if re.search(r"[$`*?]", path):
        return True  # the shell expands it; assume the worst
    full = os.path.realpath(os.path.join(cwd, os.path.expanduser(path)))
    if full.startswith(os.path.realpath(state_dir())) or re.search(r"/\.claude/settings[^/]*\.json$", full):
        return True
    d = full
    while True:
        if os.path.exists(os.path.join(d, ".git")) or os.path.basename(d) == ".git":
            return True
        parent = os.path.dirname(d)
        if parent == d:
            return False
        d = parent


# Bash ---------------------------------------------------------------------------

GIT_READS = set(
    "annotate archive blame cat-file check-attr check-ignore cherry count-objects describe diff "
    "diff-index diff-tree fetch for-each-ref grep help log ls-files ls-remote ls-tree merge-base "
    "name-rev range-diff rev-list rev-parse shortlog show show-branch show-ref status var version "
    "whatchanged".split()
)
GIT_VALUE_OPTIONS = ("-C", "-c", "--git-dir", "--work-tree", "--namespace")
WRITERS = {  # command -> which arguments it writes
    **dict.fromkeys(("cp", "install", "ln", "rsync"), "last"),
    **dict.fromkeys(("chmod", "chown", "dd", "mkdir", "mv", "patch", "rm", "rmdir", "tee", "touch", "truncate", "unlink"), "any"),
}
INTERPRETERS = re.compile(r"^(python[\d.]*|node|ruby|perl|deno|bun)$")
INLINE_WRITES = re.compile(
    r"write_text|write_bytes|writeFile|\bopen\([^)]*,\s*(mode=)?['\"][^'\"]*[wax+]|"
    r"File\.write|shutil\.|os\.(remove|rename|replace|unlink)"
)
WRAPPERS = ("sudo", "env", "command", "time", "nohup", "nice", "exec", "xargs", "then", "do", "else", "if", "while", "!", "{")


def git_writes(args: list[str]) -> str | None:
    i = 0
    while i < len(args) and args[i].startswith("-"):
        i += 2 if args[i] in GIT_VALUE_OPTIONS else 1
    if i >= len(args):
        return None
    sub, rest = args[i], args[i + 1 :]
    words = [a for a in rest if not a.startswith("-")]
    flags = {a.split("=")[0] for a in rest if a.startswith("-")}
    if sub in GIT_READS:
        return None
    if sub in ("branch", "tag"):
        listing = {"--list", "-l", "--contains", "--no-contains", "--merged", "--no-merged", "--points-at"}
        reads = bool(flags & listing) or not words
        changes = {"-d", "-D", "-m", "-M", "-c", "-C", "-f", "-u", "--delete", "--move", "--copy", "--force",
                   "--set-upstream-to", "--unset-upstream", "--edit-description"}
        reads = reads and not flags & changes
    elif sub in ("worktree", "stash", "notes", "submodule", "bisect", "reflog", "remote"):
        first = words[0] if words else {"stash": "push", "reflog": "show"}.get(sub, "list")
        reads = first in ("list", "show", "status", "log", "get-url")
    elif sub == "config":
        reads = bool(flags & {"--get", "--get-all", "--get-regexp", "--list", "-l"}) or words[:1] in (["get"], ["list"])
    elif sub == "symbolic-ref":
        reads = len(words) == 1 and not flags & {"-d", "--delete"}
    else:
        reads = False
    return None if reads else "git " + sub


def command_writes(words: list[str], cwd: str, raw: str) -> str | None:
    """What one simple command would change, or None."""
    while words and (words[0] in WRAPPERS or re.match(r"^[A-Za-z_]\w*=", words[0])):
        words = words[1:]
        while words and words[0].startswith("-"):
            words = words[1:]
    if not words:
        return None
    cmd, args = os.path.basename(words[0]), words[1:]
    if cmd == "timeout":
        rest = [i for i, a in enumerate(args) if not a.startswith("-")]
        return command_writes(args[rest[0] + 1 :], cwd, raw) if rest else None
    if cmd in ("sh", "bash", "zsh"):
        for i, a in enumerate(args[:-1]):
            if re.match(r"^-\w*c$", a):
                return bash_writes(args[i + 1], cwd)
        return None
    if cmd == "git":
        return git_writes(args)
    # answering a comment is phase 1; closing one is not
    if any(os.path.basename(w) == "review.py" for w in words):
        closing = {"resolve", "wontfix", "prune"} & set(args[:4])
        return "review.py " + closing.pop() if closing else None
    if cmd in ("sed", "perl") and any(re.match(r"^(-[a-zA-Z]*i|--in-place)", a) for a in args):
        return cmd + " -i"
    if INTERPRETERS.match(cmd):
        return "a script that writes files" if INLINE_WRITES.search(raw) else None
    if cmd in WRITERS:
        paths = [a.split("=", 1)[-1] if cmd == "dd" else a for a in args if not a.startswith("-")]
        if WRITERS[cmd] == "last":
            paths = paths[-1:]
        if cmd == "patch" or any(protected(p, cwd) for p in paths):
            return cmd
    return None


def bash_writes(command: str, cwd: str) -> str | None:
    """What a shell command would change in a repository, or None."""
    lex = shlex.shlex(command.replace("\\\n", " "), posix=True, punctuation_chars=";&|()<>\n")
    lex.whitespace = " \t\r"
    lex.whitespace_split = True
    lex.commenters = ""
    try:
        tokens = list(lex)
    except ValueError:  # unbalanced quotes, e.g. in a comment or a heredoc
        m = re.search(r"\bgit\s+(add|am|apply|checkout|cherry-pick|clean|commit|merge|mv|pull|push|rebase|reset|restore|"
                      r"revert|rm|switch)\b|\bsed\s+(-\S+\s+)*-i", command)
        if m:
            return m.group(0)
        return "a script that writes files" if INLINE_WRITES.search(command) else None

    words: list[str] = []
    i = 0
    while i < len(tokens):
        t = tokens[i]
        if t and not t.strip(";&|()<>\n"):
            if ">" in t and "(" not in t:  # a redirect; its target is the next word
                target = tokens[i + 1] if i + 1 < len(tokens) else ""
                to_fd = t.endswith("&") and re.match(r"^(\d+|-)$", target)
                if not to_fd and not target.startswith("/dev/") and protected(target, cwd):
                    return "writing to " + target
                i += 2
                continue
            if "<" in t:
                i += 2
                continue
            what = command_writes(words, cwd, command)
            if what:
                return what
            words = []
        else:
            words.append(t)
        i += 1
    return command_writes(words, cwd, command)


# events -------------------------------------------------------------------------


def is_skill(name: str) -> bool:
    return name.split(":")[-1] == SKILL


def on_prompt(session: str, prompt: str) -> None:
    lines = prompt.strip().splitlines()
    first = lines[0].strip() if lines else ""
    said = first.lower().strip("`.! ")
    if first.startswith("/") and is_skill(first[1:].split()[0] if first[1:].split() else ""):
        write_state(session, "armed")
        prune()
    elif read_state(session) is None:
        return
    elif said == "approve plan":
        write_state(session, "approved")
        # stdout is added to the agent's context
        print("address-review gate: the reviewer approved the plan. Edits are open; make the changes now.")
    elif said == "cancel review":
        os.unlink(state_file(session))
        print("address-review gate: the reviewer cancelled the review. The gate is removed.")


def refusal(tool: str, tool_input: dict, cwd: str) -> str | None:
    if tool in EDIT_TOOLS:
        path = tool_input.get("file_path") or tool_input.get("notebook_path") or "."
        return f"{tool} on {path}" if protected(path, cwd) else None
    if tool == "Bash":
        return bash_writes(tool_input.get("command") or "", cwd)
    return None


def main() -> int:
    d = json.load(sys.stdin)
    session = d.get("session_id") or ""
    if not session:
        return 0
    if d.get("hook_event_name") == "UserPromptSubmit":
        on_prompt(session, d.get("prompt") or "")
        return 0
    tool, tool_input = d.get("tool_name") or "", d.get("tool_input") or {}
    if tool == "Skill" and is_skill(tool_input.get("skill") or ""):
        write_state(session, "armed")
        return 0
    if read_state(session) != "armed":
        return 0
    try:
        what = refusal(tool, tool_input, d.get("cwd") or os.getcwd())
    except Exception as e:  # armed: refuse rather than let a bug open the gate
        what = f"{tool} (the gate could not check it: {e!r})"
    if what:
        print(BLOCKED.format(what=what), file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())

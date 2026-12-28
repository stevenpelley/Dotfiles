#!/usr/bin/env python3
"""Tests for review-gate.py: python3 agents/claude/test_review_gate.py"""

import json
import os
import subprocess
import sys
import tempfile
import unittest

HOOK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "review-gate.py")

ALLOWED = """\
git status --short && git log --oneline main..HEAD
git -C /somewhere --no-pager diff HEAD~1 -- a.py | head -50
git branch --contains HEAD --format='%(refname:short)'
git worktree list; git stash list; git remote -v; git config --get user.name
python3 ~/.claude/skills/address-review/scripts/review.py list 2>/dev/null
python3 review.py reply r1a2b3 -m "I would git commit this > here, and rm the layer; don't you agree?"
grep -rn "sed -i" . 2>&1 | sort > /dev/null
sed -n '1,20p' a.py
cp a.py {tmp}/copy.py
git diff > {tmp}/d.patch
python3 -c "import a; print(a.x)"
cat <<'EOF'
rg -n 'a -> b' src
pytest -q tests""".splitlines()

REFUSED = """\
git commit -am wip
git -C . switch other
cd sub && git rebase main
git stash
git branch -D old
git branch new
git push origin HEAD
git worktree add ../x
sed -i s/a/b/ a.py
sed -Ei.bak s/a/b/ a.py
perl -pi -e s/a/b/ a.py
echo x > a.py
echo x >> sub/new.py
cat b 2>&1 >a.py
printf x | tee a.py
FOO=1 rm a.py
sudo rm -f a.py
mv a.py {tmp}/gone.py
cp {tmp}/x a.py
bash -c "git commit -m x"
timeout 5 git commit -m x
patch -p1
for f in a.py; do rm $f; done
python3 -c "open('a.py', 'w').write('x')"
python3 review.py resolve r1 -m done --commit abc
git commit -m "it's"  # don't""".splitlines() + [
    "cat > a.py <<'EOF'\nx = 1\nEOF",
    "git status\ngit commit -m x",
    "python3 - <<'EOF'\nfrom pathlib import Path\nPath('a.py').write_text('x')\nEOF",
]


class GateTest(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.tmp = os.path.join(t.name, "tmp")
        self.repo = os.path.join(t.name, "repo")
        os.makedirs(self.tmp)
        os.makedirs(os.path.join(self.repo, "sub"))
        subprocess.run(["git", "init", "-q", self.repo], check=True)
        self.env = {**os.environ, "XDG_STATE_HOME": os.path.join(t.name, "state")}

    def hook(self, session="s1", **event):
        event = {"session_id": session, "cwd": self.repo, **event}
        return subprocess.run([sys.executable, HOOK], input=json.dumps(event), env=self.env, capture_output=True, text=True)

    def say(self, prompt, **kw):
        r = self.hook(hook_event_name="UserPromptSubmit", prompt=prompt, **kw)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout

    def use(self, tool, session="s1", **tool_input):
        r = self.hook(session, hook_event_name="PreToolUse", tool_name=tool, tool_input=tool_input)
        self.assertIn(r.returncode, (0, 2), r.stderr)
        self.assertEqual(r.returncode == 2, "refused until" in r.stderr, r.stderr)
        return r.returncode == 0

    def edit(self, **kw):
        return self.use("Edit", file_path=os.path.join(self.repo, "a.py"), **kw)

    def test_off_by_default(self):
        self.assertTrue(self.edit())
        self.assertEqual(self.say("approve plan"), "")
        self.assertTrue(self.use("Bash", command="git commit -m x"))

    def test_typed_skill_then_approve(self):
        self.say("/address-review the top PR only")
        self.assertFalse(self.edit())
        for p in ("go ahead", "I approve plan B", "don't approve plan", "ok\napprove plan"):
            self.say(p)
            self.assertFalse(self.edit(), p)
        self.assertIn("approved", self.say("Approve plan.\nbut skip r12"))
        self.assertTrue(self.edit())
        self.say("/address-review")
        self.assertFalse(self.edit())

    def test_model_started_and_plugin_names(self):
        for i, name in enumerate(("address-review", "dotfiles:address-review")):
            self.assertTrue(self.use("Skill", session=f"m{i}", skill=name))
            self.assertFalse(self.edit(session=f"m{i}"))
            self.say(f"/{name}", session=f"t{i}")
            self.assertFalse(self.edit(session=f"t{i}"))
        self.use("Skill", session="other", skill="aws-mcp")
        self.say("/address-review-notes", session="other")
        self.assertTrue(self.edit(session="other"))

    def test_cancel_and_other_sessions(self):
        self.say("/address-review")
        self.assertTrue(self.edit(session="s2"))
        self.say("cancel review")
        self.assertTrue(self.edit())

    def test_files_outside_repositories(self):
        self.say("/address-review")
        self.assertTrue(self.use("Write", file_path=os.path.join(self.tmp, "plan.md")))
        self.assertFalse(self.use("Write", file_path=os.path.join(self.repo, "new", "deep.py")))
        self.assertFalse(self.use("NotebookEdit", notebook_path=os.path.join(self.repo, "n.ipynb")))
        gate = os.path.join(self.env["XDG_STATE_HOME"], "review-gate", "s1")
        self.assertFalse(self.use("Write", file_path=gate))
        self.assertFalse(self.use("Bash", command=f"echo approved > {gate}"))

    def test_bash(self):
        self.say("/address-review")
        for c in ALLOWED:
            self.assertTrue(self.use("Bash", command=c.replace("{tmp}", self.tmp)), c)
        for c in REFUSED:
            self.assertFalse(self.use("Bash", command=c.replace("{tmp}", self.tmp)), c)
        self.say("approve plan")
        self.assertTrue(self.use("Bash", command="git commit -am wip"))


if __name__ == "__main__":
    unittest.main()

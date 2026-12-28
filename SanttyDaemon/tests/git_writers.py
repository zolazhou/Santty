from repo import Repo

with Repo() as d:
    d.script("claude", r"""
cat > "$HOME/preview"
case "$*" in
  *--no-session-persistence*) echo "unknown option '--no-session-persistence'" >&2; exit 2;;
esac
echo '{"structured_output":{"subject":"feat(git): Add preview.","branch":"Git Preview","body":"- support editing"}}'
""")
    d.script("pi", r"""
cat >/dev/null
echo 'Reply: {"subject":"fix: API support","body":"- test"}'
""")
    d.script("codex", r"""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --output-last-message) out="$2"; shift;;
        --output-schema) test -s "$2"; shift;;
    esac
    shift
done
cat > "$HOME/prompt"
if grep -q "source control change request" "$HOME/prompt"; then
    echo '{"title":"Add feature","body":"## Summary"}' > "$out"
else
    echo '{"subject":"feat: Add feature file.","body":"- feature","branch":"add-feature-file"}' > "$out"
fi
""")
    d.script("gh", r"""
case "$1 $2" in
    "pr list")
        if [ -f "$HOME/existing" ]; then
            echo '[{"number":42,"title":"Add feature","url":"https://example.invalid/pull/42","baseRefName":"main","headRefName":"add-feature-file"}]'
        else
            echo '[]'
        fi;;
    "pr create")
        grep -q Summary "$(shift 9; echo "$1")"
        echo "https://example.invalid/pull/42"
        echo created >> "$HOME/count";;
    *) exit 2;;
esac
""")
    d.script("glab", r"""
case "$1 $2" in
    "mr list") echo '[]';;
    "mr create") echo "https://example.invalid/merge_requests/7";;
    *) exit 2;;
esac
""")
    d.a = d.start()
    d.git("init", "--bare", "-b", "main", str(d.home / "github.git"))
    d.git("remote", "add", "origin", str(d.home / "github.git"))
    d.seed({"file": "initial\n", "AGENTS.md": "rules", "CLAUDE.md": "rules",
            ".github/pull_request_template.md": "template check"})
    d.git("push", "-u", "origin", "main")
    d.write({"file": "updated\n", "untracked": "untracked\n"})
    before = d.snapshot()
    params = dict(workingDirectory=str(d.root), includeBranch=True,
                  settings=dict(d.settings, writerCLI="claude", styleMode="repo_conventions"))
    generated = d.a.call("git.generateCommitMessage", params)
    assert generated["writerUsed"] == "Claude CLI"
    assert generated["branch"] == "git-preview"
    assert generated["commitMessage"] == "feat(git): Add preview\n\n- support editing"
    prompt = (d.home / "preview").read_text()
    assert "chore: seed docs" in prompt and "Local AGENTS.md" in prompt
    assert "Local CLAUDE.md" not in prompt and "+untracked" in prompt
    assert before == d.snapshot()
    params.update(settings=dict(d.settings, writerCLI="auto"), preferredProviderID="pi")
    assert d.a.call("git.generateCommitMessage", params)["writerUsed"] == "Pi CLI"
    assert "base branch" in d.run(True, action="commit_push_pr")
    result = d.run(action="commit_push_pr", featureBranch=True, expectedBranch="main")
    assert result["branch"]["name"] == "add-feature-file"
    assert result["commit"]["subject"] == "feat: add feature file"
    assert result["push"]["status"] == "pushed"
    assert result["pr"]["number"] == 42 and result["pr"]["status"] == "created"
    assert "template check" in (d.home / "prompt").read_text()
    assert d.events[0]["phases"] == ["branch", "commit", "push", "pr"]
    assert d.git("rev-parse", "origin/add-feature-file") == result["commit"]["commitSha"]
    (d.home / "existing").touch()
    assert d.status(True)["existingPullRequest"]["number"] == 42
    assert d.run(action="commit_push_pr")["pr"]["status"] == "opened_existing"
    assert (d.home / "count").read_text() == "created\n"
    (d.home / "github.git").rename(d.home / "gitlab.git")
    d.git("remote", "set-url", "origin", str(d.home / "gitlab.git"))
    d.write({"feature": "change\n"})
    result = d.run(action="commit_push_pr", commitMessage="next", featureBranch=True,
                   customBranchName="add-feature-file")
    assert result["branch"]["name"] == "add-feature-file-2"
    assert result["pr"]["number"] == 7 and result["pr"]["hostKind"] == "gitlab"
    d.script("work/.git/hooks/pre-push", "echo reject-push >&2; exit 1")
    d.write({"feature": "one more\n"})
    assert "reject-push" in d.run(True, action="commit_push", commitMessage="keep")
    assert d.git("log", "-1", "--format=%s") == "keep"
    assert d.status()["aheadCount"] == 1
    (d.root / ".git/hooks/pre-push").unlink()
    result = d.run(action="commit_push")
    assert result["commit"]["status"] == "skipped_no_changes"
    assert result["push"]["status"] == "pushed"

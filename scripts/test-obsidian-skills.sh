#!/usr/bin/env bash
# Exercise scripts/obsidian-skills against a throwaway vault and a local fixture upstream:
# a git repo with two tagged commits, a LICENSE, and an upper-case reference file. Nothing
# reaches the network.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
work=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$work"' EXIT
upstream="$work/upstream"
vault="$work/vault"
fail=0
git_() { git -C "$upstream" -c user.name=t -c user.email=t@example.test -c maintenance.auto=false -c gc.auto=0 "$@"; }

mkdir -p "$upstream/plugins/obsidian/skills/alpha/references" "$upstream/plugins/obsidian/skills/beta"
git init --quiet "$upstream"
printf 'MIT fixture license\n' > "$upstream/LICENSE"
printf -- '---\nname: alpha\ndescription: fixture\n---\nSee [BIG_REF.md](references/BIG_REF.md).\n' \
  > "$upstream/plugins/obsidian/skills/alpha/SKILL.md"
printf '# Big ref\n' > "$upstream/plugins/obsidian/skills/alpha/references/BIG_REF.md"
printf -- '---\nname: beta\ndescription: fixture\n---\nbeta v1\n' > "$upstream/plugins/obsidian/skills/beta/SKILL.md"
git_ add -A && git_ commit --quiet -m one && git_ tag 1.0.0
c1=$(git_ rev-parse HEAD)
rm -r "$upstream/plugins/obsidian/skills/beta"
printf '# Big ref v2\n' > "$upstream/plugins/obsidian/skills/alpha/references/BIG_REF.md"
git_ add -A && git_ commit --quiet -m two && git_ tag -a 2.0.0 -m two
c2=$(git_ rev-parse HEAD)

mkdir -p "$vault/scripts"
cp scripts/obsidian-skills scripts/vaultconf.py scripts/venv-python "$vault/scripts/"
printf 'template = true\nname = ""\ntitle = ""\nscope = ""\nroot_env = ""\n\n[redaction]\ndeny = []\n' > "$vault/vault.toml"
printf '{\n  "source": "https://example.test/obsidian-skills.git",\n  "ref": "1.0.0",\n  "commit": "%s",\n  "subdir": "plugins/obsidian/skills",\n  "files": {}\n}\n' "$c1" \
  > "$vault/scripts/obsidian-skills.lock.json"
run() { python3 "$vault/scripts/obsidian-skills" "$@"; }

echo "--- check passes and says how to add them when nothing is vendored"
out=$(run --check); rc=$?
[ "$rc" -eq 0 ] || { echo "FAIL: empty check exit $rc"; fail=1; }
grep -q 'not vendored' <<<"$out" || { echo "FAIL: empty check did not say not vendored: $out"; fail=1; }

echo "--- a copy renames upper-case files, rewrites the links, and adds LICENSE"
out=$(run --source "$upstream"); rc=$?
[ "$rc" -eq 0 ] || { echo "FAIL: copy exit $rc: $out"; fail=1; }
[ -f "$vault/skills/alpha/references/big-ref.md" ] || { echo "FAIL: reference not renamed"; fail=1; }
[ ! -e "$vault/skills/alpha/references/BIG_REF.md" ] || { echo "FAIL: upper-case name kept"; fail=1; }
grep -qF '[big-ref.md](references/big-ref.md)' "$vault/skills/alpha/SKILL.md" || { echo "FAIL: link not rewritten"; fail=1; }
cmp -s "$upstream/LICENSE" "$vault/skills/beta/LICENSE" || { echo "FAIL: LICENSE not copied"; fail=1; }
grep -q '"source": "https://example.test/obsidian-skills.git"' "$vault/scripts/obsidian-skills.lock.json" \
  || { echo "FAIL: --source was written into the lock"; fail=1; }
run --check >/dev/null || { echo "FAIL: check after copy"; fail=1; }

echo "--- a second copy changes nothing"
out=$(run --source "$upstream")
grep -q ' 0 change(s)' <<<"$out" || { echo "FAIL: second copy changed files: $out"; fail=1; }

echo "--- check fails on a hand edit and on an extra file, naming each"
printf 'edited\n' >> "$vault/skills/beta/SKILL.md"
printf 'x\n' > "$vault/skills/alpha/extra.md"
out=$(run --check); rc=$?
[ "$rc" -eq 1 ] || { echo "FAIL: drift check exit $rc"; fail=1; }
grep -qF 'skills/beta/SKILL.md: differs' <<<"$out" || { echo "FAIL: edit not named: $out"; fail=1; }
grep -qF 'skills/alpha/extra.md: not in the pinned copy' <<<"$out" || { echo "FAIL: extra not named: $out"; fail=1; }
rm "$vault/skills/alpha/extra.md"
run --source "$upstream" >/dev/null && run --check >/dev/null || { echo "FAIL: copy did not restore the edit"; fail=1; }

echo "--- moving the pin needs both flags and a tag that resolves to the commit"
run --ref 2.0.0 >/dev/null 2>&1; [ $? -eq 2 ] || { echo "FAIL: --ref without --commit accepted"; fail=1; }
run --ref 2.0.0 --commit "$c1" --source "$upstream" >/dev/null 2>&1; [ $? -eq 2 ] || { echo "FAIL: mismatched commit accepted"; fail=1; }
run --ref 2.0.0 --commit "$c2" --source "$upstream" >/dev/null 2>&1 || { echo "FAIL: annotated tag pin refused"; fail=1; }
[ ! -e "$vault/skills/beta" ] || { echo "FAIL: dropped skill not removed"; fail=1; }
grep -q 'v2' "$vault/skills/alpha/references/big-ref.md" || { echo "FAIL: new pin not copied"; fail=1; }
grep -q "\"commit\": \"$c2\"" "$vault/scripts/obsidian-skills.lock.json" || { echo "FAIL: lock not moved"; fail=1; }
run --check >/dev/null || { echo "FAIL: check after moving the pin"; fail=1; }

echo "--- a file the lock does not list survives a copy that drops its skill"
mkdir -p "$vault/skills/mine" && printf 'mine\n' > "$vault/skills/mine/SKILL.md"
run --source "$upstream" >/dev/null
[ -f "$vault/skills/mine/SKILL.md" ] || { echo "FAIL: unlisted skill removed"; fail=1; }

echo "--- a new pin never overwrites a file the old lock did not list"
mkdir -p "$upstream/plugins/obsidian/skills/mine"
printf -- '---\nname: mine\ndescription: upstream\n---\n' > "$upstream/plugins/obsidian/skills/mine/SKILL.md"
git_ add -A && git_ commit --quiet -m three && git_ tag 3.0.0
c3=$(git_ rev-parse HEAD)
out=$(run --ref 3.0.0 --commit "$c3" --source "$upstream" 2>&1); rc=$?
[ "$rc" -eq 2 ] || { echo "FAIL: clash not refused (exit $rc)"; fail=1; }
grep -qF 'skills/mine/SKILL.md' <<<"$out" || { echo "FAIL: clash not named: $out"; fail=1; }
grep -qx 'mine' "$vault/skills/mine/SKILL.md" || { echo "FAIL: vault-owned file overwritten"; fail=1; }
grep -q "\"commit\": \"$c2\"" "$vault/scripts/obsidian-skills.lock.json" || { echo "FAIL: lock moved despite refusal"; fail=1; }
rm -r "$vault/skills/mine"

echo "--- an extra file gets its own advice"
printf 'x\n' > "$vault/skills/alpha/extra.md"
out=$(run --check)
grep -q 'Move or delete the extra files' <<<"$out" || { echo "FAIL: extra-file advice missing: $out"; fail=1; }
! grep -q 'restore the pinned copy' <<<"$out" || { echo "FAIL: restore advice for an extra-only failure"; fail=1; }
rm "$vault/skills/alpha/extra.md"

echo "--- a renamed directory is rewritten in links; colliding names are refused"
mkdir -p "$upstream/plugins/obsidian/skills/alpha/references/API_GUIDE"
printf '# intro\n' > "$upstream/plugins/obsidian/skills/alpha/references/API_GUIDE/intro.md"
printf -- '---\nname: alpha\ndescription: fixture\n---\nSee [BIG_REF.md](references/BIG_REF.md) and references/API_GUIDE/intro.md.\n' \
  > "$upstream/plugins/obsidian/skills/alpha/SKILL.md"
git_ add -A && git_ commit --quiet -m four && git_ tag 4.0.0
c4=$(git_ rev-parse HEAD)
run --ref 4.0.0 --commit "$c4" --source "$upstream" >/dev/null 2>&1 || { echo "FAIL: pin 4.0.0"; fail=1; }
grep -qF 'references/api-guide/intro.md' "$vault/skills/alpha/SKILL.md" || { echo "FAIL: directory rename not rewritten"; fail=1; }
printf '# dup\n' > "$upstream/plugins/obsidian/skills/alpha/references/big-ref.md"
git_ add -A && git_ commit --quiet -m five && git_ tag 5.0.0
c5=$(git_ rev-parse HEAD)
out=$(run --ref 5.0.0 --commit "$c5" --source "$upstream" 2>&1); rc=$?
[ "$rc" -eq 2 ] || { echo "FAIL: colliding names not refused (exit $rc)"; fail=1; }
grep -q 'another file already uses' <<<"$out" || { echo "FAIL: collision not named: $out"; fail=1; }

echo "--- an unreachable source exits 3; a symlinked skills/ is refused"
run --ref 2.0.0 --commit "$c2" --source "$work/missing" >/dev/null 2>&1; [ $? -eq 3 ] || { echo "FAIL: missing source not exit 3"; fail=1; }
mv "$vault/skills" "$work/elsewhere" && ln -s "$work/elsewhere" "$vault/skills"
printf 'x\n' >> "$work/elsewhere/alpha/SKILL.md"
run --source "$upstream" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] || { echo "FAIL: write through a symlinked skills/ accepted"; fail=1; }
grep -q 'x$' "$work/elsewhere/alpha/SKILL.md" || { echo "FAIL: file behind the symlink was rewritten"; fail=1; }

if [ "$fail" -eq 0 ]; then echo "PASS: obsidian-skills"; else echo "FAIL: obsidian-skills"; fi
exit "$fail"

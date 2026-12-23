#!/usr/bin/env bats

load test_helper

_setup_git_metadata_lib() {
  SCRIPT_DIR="$SCRIPTS"
  export SKILL_DIR="$TEST_SKILL_DIR"
  # shellcheck source=/dev/null
  source "$SCRIPTS/lib/reviewer-git-metadata.sh"
  # shellcheck source=/dev/null
  source "$SCRIPTS/drivers/types/codex/_spawn-fs-roots.sh"
}

_new_worktree_repo() {
  command -v git >/dev/null 2>&1 || skip "git not available"
  local base
  base="$(cd "$(mktemp -d "$TEST_SKILL_DIR/wtrepo-XXXX")" && pwd -P)"
  local main="$base/main"
  mkdir -p "$main"
  git -C "$main" init -q
  git -C "$main" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  git -C "$main" worktree add -q "$base/wt"
  printf '%s' "$base"
}

@test "git metadata: worktree path with spaces passes provenance when allowlisted" {
  _setup_git_metadata_lib
  command -v git >/dev/null 2>&1 || skip "git not available"
  local main wt common base
  base="$TEST_SKILL_DIR/wt with spaces"
  main="$base/main root"
  mkdir -p "$main"
  git -C "$main" init -q
  git -C "$main" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  git -C "$main" worktree add -q -b wt-space "$base/linked wt"
  wt="$base/linked wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  printf '%s\n' "$common" >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  [ "$status" -eq 0 ]
  [[ "$output" == *"\"$common/refs\"=\"read\""* ]]
}

@test "git metadata: relative gitdir backlink with worktree.useRelativePaths" {
  _setup_git_metadata_lib
  command -v git >/dev/null 2>&1 || skip "git not available"
  local base main wt common
  base="$(_new_worktree_repo)"
  main="$base/main"
  git -C "$main" config extensions.worktreeConfig true
  git -C "$main" config worktree.useRelativePaths true
  git -C "$main" worktree add -q -b wt-rel "$base/wt-rel" 2>/dev/null || skip "git too old for useRelativePaths worktree"
  wt="$base/wt-rel"
  local adm back
  adm="$(git -C "$wt" rev-parse --absolute-git-dir)"
  back="$(sed -n '1p' "$adm/gitdir" | tr -d '\r')"
  [[ "$back" != /* ]] || skip "git emitted absolute gitdir backlink on this platform"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  printf '%s\n' "$common" >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  [ "$status" -eq 0 ]
  [[ "$output" == *"\"$common/refs\"=\"read\""* ]]
}

@test "git metadata: inherited GIT_OBJECT_DIRECTORY does not break discovery" {
  _setup_git_metadata_lib
  local base wt common
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  printf '%s\n' "$common" >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  export GIT_OBJECT_DIRECTORY=/nonexistent/objdir
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  unset GIT_OBJECT_DIRECTORY
  [ "$status" -eq 0 ]
  [[ "$output" == *"\"$common/refs\"=\"read\""* ]]
}

@test "git metadata: allowlist path with symlink ancestor yields no grants" {
  _setup_git_metadata_lib
  local base wt common realdir linkpath
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  realdir="$TEST_SKILL_DIR/allow-real-inner"
  mkdir -p "$realdir"
  printf '%s\n' "$common" >"$realdir/codex_reviewer_git_stores"
  linkpath="$HOME/.agmsg/config"
  mv "$linkpath" "$linkpath.real"
  ln -sf "$realdir" "$linkpath"
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  [ "$status" -eq 0 ]
  [[ "$output" != *"=\"read\""* ]]
}

@test "git metadata: descendant read grant does not suppress parent refs grant" {
  _setup_git_metadata_lib
  local base wt common tag
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  printf '%s\n' "$common" >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  tag="$common/refs/tags"
  run agmsg_reviewer_git_metadata_roots "$wt" ", \"$tag\"=\"read\""
  [ "$status" -eq 0 ]
  [[ "$output" == *"\"$common/refs\"=\"read\""* ]]
}

@test "git metadata: objects directory symlink alias is not granted" {
  _setup_git_metadata_lib
  local base wt common dummy real_objects
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  printf '%s\n' "$common" >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  dummy="$TEST_SKILL_DIR/objects-dummy-93"
  mkdir -p "$dummy"
  printf 'fixture\n' >"$dummy/probe"
  real_objects="$common/objects"
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  [ "$status" -eq 0 ]
  [[ "$output" == *"\"$real_objects\"=\"read\""* ]]
  mv "$real_objects" "${real_objects}.real"
  ln -sf "$dummy" "$real_objects"
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  rm -f "$real_objects"
  mv "${real_objects}.real" "$real_objects"
  [ "$status" -eq 0 ]
  [[ "$output" == *"\"$common/refs\"=\"read\""* ]]
  [[ "$output" != *"\"$dummy\"=\"read\""* ]]
  [[ "$output" != *"\"$common/objects\"=\"read\""* ]]
}

@test "git metadata: packed-refs file symlink alias is not granted" {
  _setup_git_metadata_lib
  local base wt common dummy target
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  printf '%s\n' "$common" >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  dummy="$TEST_SKILL_DIR/packed-dummy-93"
  printf 'deadbeef ref\n' >"$dummy"
  target="$common/packed-refs"
  git -C "$wt" pack-refs --all
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  [ "$status" -eq 0 ]
  [[ "$output" == *"\"$target\"=\"read\""* ]]
  mv "$target" "${target}.real"
  ln -sf "$dummy" "$target"
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  rm -f "$target"
  mv "${target}.real" "$target"
  [ "$status" -eq 0 ]
  [[ "$output" == *"\"$common/refs\"=\"read\""* ]]
  [[ "$output" != *"\"$dummy\"=\"read\""* ]]
  [[ "$output" != *"\"$target\"=\"read\""* ]]
}

@test "git metadata: an allowlist below a writable ancestor is rejected" {
  _setup_git_metadata_lib
  local base wt common
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  export HOME="$TEST_SKILL_DIR/write root"
  mkdir -p "$HOME/.agmsg/config"
  printf '%s\n' "$common" >"$(agmsg_reviewer_git_stores_file)"
  run agmsg_reviewer_git_metadata_roots "$wt" "" "$HOME/.agmsg/.."
  [ "$status" -eq 0 ]
  [[ "$output" == *"allowlist under reviewer write root"* ]]
  [[ "$output" != *"=\"read\""* ]]
}

@test "git metadata: inherited GIT_COMMON_DIR does not break discovery" {
  _setup_git_metadata_lib
  local base wt common
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  printf '%s\n' "$common" >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  export GIT_COMMON_DIR=/nonexistent/wrong
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  unset GIT_COMMON_DIR
  [ "$status" -eq 0 ]
  [[ "$output" == *"\"$common/refs\"=\"read\""* ]]
}

@test "git metadata: symlinked allowlist yields no grants" {
  _setup_git_metadata_lib
  local base wt common target
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  target="$TEST_SKILL_DIR/allow-target-93"
  printf '%s\n' "$common" >"$target"
  ln -sf "$target" "$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  [ "$status" -eq 0 ]
  [[ "$output" != *"=\"read\""* ]]
  rm -f "$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  : >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
}

@test "git metadata: reftable layout emits no roots" {
  _setup_git_metadata_lib
  local base wt common
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  printf '%s\n' "$common" >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  mkdir -p "$common/reftable"
  touch "$common/reftable/tables.list"
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  [ "$status" -eq 0 ]
  [[ "$output" != *"=\"read\""* ]]
}

@test "git metadata: allowlist file path is not under skill db" {
  _setup_git_metadata_lib
  local f; f="$(agmsg_reviewer_git_stores_file)"
  [ "$f" = "$HOME/.agmsg/config/codex_reviewer_git_stores" ]
}

@test "git metadata: no roots for plain repo without allowlist" {
  _setup_git_metadata_lib
  local base repo
  base="$(_new_worktree_repo)"
  repo="$base/main"
  : >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  run agmsg_reviewer_git_metadata_roots "$repo" ""
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "git metadata: no roots for linked worktree when allowlist empty" {
  _setup_git_metadata_lib
  local base wt
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  : >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  [ "$status" -eq 0 ]
  [[ "$output" != *"=\"read\""* ]]
}

@test "git metadata: only the literal canonical store is accepted" {
  _setup_git_metadata_lib
  local base wt common
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  ln -s "$common" "$base/alias"
  printf '%s\n' "$base/alias" 'main/.git' "$base/main/../main/.git" \
    >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  cd "$base"
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  [ "$status" -eq 0 ]
  [[ "$output" != *"=\"read\""* ]]
  printf '%s\n' "$common" >>"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  [[ "$output" == *"\"$common/refs\"=\"read\""* ]]
}

@test "git metadata: linked worktree with allowlisted common store emits MIN paths" {
  _setup_git_metadata_lib
  local base wt common
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  printf '%s\n' "$common" >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  [ "$status" -eq 0 ]
  [[ "$output" == *"\"$common/refs\"=\"read\""* ]]
  [[ "$output" == *"\"$common/objects\"=\"read\""* ]]
  [[ "$output" == *"\"$common/config\"=\"read\""* ]]
  local adm; adm="$(git -C "$wt" rev-parse --absolute-git-dir)"
  [[ "$output" == *"\"$adm\"=\"read\""* ]]
}

@test "git metadata: db config.yaml changes do not affect allowlist" {
  _setup_git_metadata_lib
  local base wt common
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  printf '%s\n' "$common" >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  bash "$SCRIPTS/config.sh" set spawn.codex_reviewer true
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  [ "$status" -eq 0 ]
  [[ "$output" == *"\"$common/refs\"=\"read\""* ]]
  : >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  run agmsg_reviewer_git_metadata_roots "$wt" ""
  [[ "$output" != *"=\"read\""* ]]
}

@test "spawn: reviewer worktree include git metadata roots when allowlisted" {
  command -v git >/dev/null 2>&1 || skip "git not available"
  local base wt common adm
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  adm="$(git -C "$wt" rev-parse --absolute-git-dir)"
  printf '%s\n' "$common" >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  bash "$SCRIPTS/join.sh" myteam gt codex "$wt"
  _make_fake_bridge
  printf '%s\n' "$common" >"$HOME/.agmsg/config/codex_reviewer_git_stores"
  bash "$SCRIPTS/config.sh" set spawn.codex_gh_config_dir.gt "$adm"
  run env AGMSG_CODEX_BRIDGE_CMD="$STUB_BIN/fake-bridge.sh" \
    bash "$SCRIPTS/spawn.sh" codex gt --project "$wt" --headless --reviewer
  [ "$status" -eq 0 ]
  wait_until 10 _capture_nonempty
  run cat "$CAPTURE"
  [[ "$output" == *"\"$common/refs\"=\"read\""* ]]
  [[ "$output" == *"\"$adm\"=\"read\""* ]]
  [[ "$output" != *"\"$adm\"=\"read\""*"\"$adm\"=\"read\""* ]]
  [[ "$output" == *"shell_environment_policy.set.GH_CONFIG_DIR=\"$adm\""* ]]
  [[ "$output" != *"default_permissions=agmsg-implementer"* ]]
}

@test "spawn: reviewer ignores inherited allowlist overrides" {
  local base wt common
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  printf '%s\n' "$common" >"$TEST_SKILL_DIR/override"
  bash "$SCRIPTS/join.sh" myteam gt codex "$wt"
  _make_fake_bridge
  run env AGMSG_BATS_TEST=1 AGMSG_CODEX_REVIEWER_GIT_STORES_FILE="$TEST_SKILL_DIR/override" \
    AGMSG_CODEX_BRIDGE_CMD="$STUB_BIN/fake-bridge.sh" \
    bash "$SCRIPTS/spawn.sh" codex gt --project "$wt" --headless --reviewer
  [ "$status" -eq 0 ]
  wait_until 10 _capture_nonempty
  run cat "$CAPTURE"
  [[ "$output" != *"\"$common/refs\"=\"read\""* ]]
}

@test "spawn: reviewer rejects an allowlist below TMPDIR" {
  local base wt common
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  printf '%s\n' "$common" >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  bash "$SCRIPTS/join.sh" myteam gt codex "$wt"
  _make_fake_bridge
  run env TMPDIR="$HOME/.agmsg" AGMSG_CODEX_BRIDGE_CMD="$STUB_BIN/fake-bridge.sh" \
    bash "$SCRIPTS/spawn.sh" codex gt --project "$wt" --headless --reviewer
  [ "$status" -eq 0 ]
  [[ "$output" == *"allowlist under reviewer write root"* ]]
  wait_until 10 _capture_nonempty
  run cat "$CAPTURE"
  [[ "$output" != *"\"$common/refs\"=\"read\""* ]]
}

@test "spawn: reviewer keeps Git metadata when GH profile fails its probe" {
  local base wt common adm
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  adm="$(git -C "$wt" rev-parse --absolute-git-dir)"
  printf '%s\n' "$common" >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  bash "$SCRIPTS/join.sh" myteam gt codex "$wt"
  _make_fake_bridge
  mkdir "$base/gh-fails-probe"
  bash "$SCRIPTS/config.sh" set spawn.codex_gh_config_dir.gt "$base/gh-fails-probe"
  run env AGMSG_CODEX_BRIDGE_CMD="$STUB_BIN/fake-bridge.sh" \
    bash "$SCRIPTS/spawn.sh" codex gt --project "$wt" --headless --reviewer
  [ "$status" -eq 0 ]
  [[ "$output" == *"GH config injection disabled"* ]]
  wait_until 10 _capture_nonempty
  run cat "$CAPTURE"
  [[ "$output" == *"\"$adm\"=\"read\""* ]]
  [[ "$output" != *"GH_CONFIG_DIR"* ]]
}

@test "git metadata: real codex sandbox grants git on allowlisted worktree" {
  _setup_git_metadata_lib
  command -v git >/dev/null 2>&1 || skip "git not available"
  local codex_bin path_without_stub
  path_without_stub="$(echo "$PATH" | tr : '\n' | grep -Fv "$STUB_BIN" | paste -sd: -)"
  codex_bin="$(PATH="$path_without_stub" type -P codex 2>/dev/null || true)"
  [[ "$codex_bin" == /* ]] || skip "real codex not available"
  [[ "$codex_bin" != "$STUB_BIN/codex" ]] || skip "only codex stub on PATH"
  local base wt common fs allowlist probe
  base="$(_new_worktree_repo)"
  wt="$base/wt"
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)"
  allowlist="$(agmsg_reviewer_git_stores_file)"
  printf '%s\n' "$common" >"$allowlist"
  printf 'main-only\n' >"$base/main/probe"
  git -C "$base/main" worktree add -q "$base/sibling"
  printf 'sibling-only\n' >"$base/sibling/probe"
  printf 'staged\n' >"$wt/new"
  git -C "$wt" add new
  bash "$SCRIPTS/join.sh" myteam gt codex "$wt"
  _make_fake_bridge
  run env AGMSG_CODEX_BRIDGE_CMD="$STUB_BIN/fake-bridge.sh" \
    bash "$SCRIPTS/spawn.sh" codex gt --project "$wt" --headless --reviewer
  [ "$status" -eq 0 ]
  wait_until 10 _capture_nonempty
  fs="$(sed -n "/^APPCMD:/s/.*-c 'permissions\.agmsg-reviewer\.filesystem=\([^']*\)'.*/\1/p" "$CAPTURE")"
  [[ "$fs" == *"\"$common/objects\"=\"read\""* ]]
  run "$codex_bin" sandbox -P agmsg-reviewer -C "$wt" \
    -c "permissions.agmsg-reviewer.filesystem=$fs" \
    -- /bin/sh -c 'GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git -C "'"$wt"'" status -sb'
  [ "$status" -eq 0 ]
  run "$codex_bin" sandbox -P agmsg-reviewer -C "$wt" \
    -c "permissions.agmsg-reviewer.filesystem=$fs" \
    -- /bin/sh -c 'GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git -C "'"$wt"'" diff HEAD --stat'
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 file changed"* ]]
  run "$codex_bin" sandbox -P agmsg-reviewer -C "$wt" \
    -c "permissions.agmsg-reviewer.filesystem=$fs" \
    -- /bin/sh -c 'GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git -C "'"$wt"'" log -1 --oneline'
  [ "$status" -eq 0 ]
  local adm
  adm="$(git -C "$wt" rev-parse --absolute-git-dir)"
  for probe in "$common" "$common/objects" "$common/refs" "$adm"; do
    _assert_sandbox_denied /usr/bin/touch "$probe/agmsg93-deny-probe"
  done
  _assert_sandbox_denied /bin/sh -c 'printf probe >> "$1"' sh "$common/config"
  _assert_sandbox_denied /bin/sh -c 'printf probe >> "$1"' sh "$allowlist"
  _assert_sandbox_denied /bin/mv "$(dirname "$allowlist")" "$(dirname "$allowlist").probe"
  _assert_sandbox_denied /bin/cat "$base/main/probe"
  _assert_sandbox_denied /bin/cat "$base/sibling/probe"

  local dummy="$base/dummy"
  mkdir "$dummy"
  printf 'fixture\n' >"$dummy/probe"
  mv "$common/objects" "$common/objects.real"
  ln -s "$dummy" "$common/objects"
  ln -s "$dummy/probe" "$common/packed-refs"
  : >"$CAPTURE"
  bash "$SCRIPTS/join.sh" myteam alias-reviewer codex "$wt"
  run env AGMSG_CODEX_BRIDGE_CMD="$STUB_BIN/fake-bridge.sh" \
    bash "$SCRIPTS/spawn.sh" codex alias-reviewer --team myteam --project "$wt" --headless --reviewer
  [ "$status" -eq 0 ]
  wait_until 10 _capture_nonempty
  fs="$(sed -n "/^APPCMD:/s/.*-c 'permissions\.agmsg-reviewer\.filesystem=\([^']*\)'.*/\1/p" "$CAPTURE")"
  [[ "$fs" == *"\"$adm\"=\"read\""* ]]
  [[ "$fs" != *"\"$common/objects\"=\"read\""* ]]
  [[ "$fs" != *"\"$common/packed-refs\"=\"read\""* ]]
  _assert_sandbox_denied /bin/cat "$common/objects/probe"
  _assert_sandbox_denied /bin/cat "$common/packed-refs"
  _assert_sandbox_denied /bin/cat "$dummy/probe"
}

_assert_sandbox_denied() {
  run "$codex_bin" sandbox -P agmsg-reviewer -C "$wt" \
    -c "permissions.agmsg-reviewer.filesystem=$fs" -- "$@"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Operation not permitted"* || "$output" == *"Permission denied"* ]]
}

@test "spawn: reviewer on repo root does not emit git metadata roots even if allowlisted" {
  command -v git >/dev/null 2>&1 || skip "git not available"
  local base repo common
  base="$(_new_worktree_repo)"
  repo="$base/main"
  common="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)"
  printf '%s\n' "$common" >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
  bash "$SCRIPTS/join.sh" myteam gm codex "$repo"
  _make_fake_bridge
  run env AGMSG_CODEX_BRIDGE_CMD="$STUB_BIN/fake-bridge.sh" \
    bash "$SCRIPTS/spawn.sh" codex gm --project "$repo" --headless --reviewer
  [ "$status" -eq 0 ]
  wait_until 10 _capture_nonempty
  run cat "$CAPTURE"
  [[ "$output" != *"\"$common/refs\"=\"read\""* ]]
}

_make_fake_bridge() {
  export CAPTURE="$TEST_SKILL_DIR/launch-capture.txt"
  export STUB_BIN="$TEST_SKILL_DIR/stub-bin"
  mkdir -p "$STUB_BIN"
  cat > "$STUB_BIN/fake-bridge.sh" <<EOF
#!/usr/bin/env bash
printf 'APPCMD: %s\n' "\${AGMSG_CODEX_APP_SERVER_CMD:-}" >> "$CAPTURE"
printf '%s\n' "\$*" >> "$CAPTURE"
exit 0
EOF
  chmod +x "$STUB_BIN/fake-bridge.sh"
  export PATH="$STUB_BIN:$PATH"
}

_capture_nonempty() {
  [ -s "$CAPTURE" ]
}

setup() {
  # On runners using /tmp, put the isolated install and HOME outside the
  # write grant that Codex always provides for /tmp.
  local real_tmp
  real_tmp="$(cd "${AGMSG_TEST_REAL_TMPDIR:-${TMPDIR:-/tmp}}" && pwd -P)"
  case "$real_tmp" in
    /tmp|/tmp/*|/private/tmp|/private/tmp/*) export AGMSG_TEST_REAL_TMPDIR="$HOME" ;;
  esac
  setup_test_env
  export STUB_BIN="$TEST_SKILL_DIR/stub-bin"
  mkdir -p "$STUB_BIN"
  cat > "$STUB_BIN/codex" <<'CODEX_STUB'
#!/usr/bin/env bash
if [ "$1" = sandbox ]; then
  case "$*" in
    *gh-fails-probe*) exit 1 ;;
    *"rm -f"*) exit 0 ;;
    *planted.rules*|*agmsg-not-auth*|*/marker*) echo "Operation not permitted" >&2; exit 1 ;;
    *touch*) echo "touch: Operation not permitted" >&2; exit 1 ;;
    *) exit 0 ;;
  esac
fi
exit 0
CODEX_STUB
  chmod +x "$STUB_BIN/codex"
  export CAPTURE="$TEST_SKILL_DIR/launch-capture.txt"
  export PATH="$STUB_BIN:$PATH"
  unset TMUX HERDR_ENV HERDR_PANE_ID HERDR_SOCKET_PATH HERDR_WORKSPACE_ID
  export AGMSG_TERMINAL="$STUB_BIN/record.sh {cmd}"
  cat > "$STUB_BIN/record.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$STUB_BIN/record.sh"
  : >"$CAPTURE"
  mkdir -p "$HOME/.agmsg/config"
  export AGMSG_CODEX_REVIEWER_GIT_STORES_FILE="$HOME/.agmsg/config/codex_reviewer_git_stores"
  : >"$AGMSG_CODEX_REVIEWER_GIT_STORES_FILE"
}

teardown() {
  teardown_test_env
}

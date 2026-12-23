#!/usr/bin/env bash
# Host-controlled allowlist and MIN5 filesystem read roots for headless Codex
# reviewers working in linked git worktrees (#93).
#
# Production allowlist: ~/.agmsg/config/codex_reviewer_git_stores only.

[ -n "${_AGMSG_REVIEWER_GIT_METADATA_SH:-}" ] && return 0
_AGMSG_REVIEWER_GIT_METADATA_SH=1

agmsg_reviewer_git_stores_file() {
  printf '%s' "$HOME/.agmsg/config/codex_reviewer_git_stores"
}

_agmsg_reviewer_git_sanitized() {
  local cwd="$1"
  shift
  env -u GIT_DIR -u GIT_COMMON_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
    -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_QUARANTINE_PATH \
    git -C "$cwd" "$@"
}

_agmsg_reviewer_git_read_single_line() {
  local f="$1" line=""
  [ -f "$f" ] || return 1
  IFS= read -r line <"$f" || return 1
  line="${line%$'\r'}"
  printf '%s' "$line"
}

_agmsg_reviewer_path_symlink_in_ancestors() {
  local p="$1" cur="" rest="" part=""
  [ -n "$p" ] || return 1
  case "$p" in
    "~") p="$HOME" ;;
    "~/"*) p="$HOME/${p#\~/}" ;;
  esac
  case "$p" in
    /*) ;;
    *) return 1 ;;
  esac
  cur="/"
  rest="${p#/}"
  while [ -n "$rest" ]; do
    part="${rest%%/*}"
    rest="${rest#"$part"}"
    rest="${rest#/}"
    [ -z "$part" ] && continue
    if [ "$cur" = "/" ]; then
      cur="/$part"
    else
      cur="$cur/$part"
    fi
    if [ -L "$cur" ]; then
      case "$cur" in
        /var|/tmp|/etc) ;;
        *)
          return 0
          ;;
      esac
    fi
  done
  return 1
}

_agmsg_reviewer_git_path_splice_safe() {
  local p="$1"
  case "$p" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$p" in
    *"'"*|*'"'*|*'\'*|*$'\n'*|*$'\r'*) return 1 ;;
  esac
  return 0
}

agmsg_reviewer_git_canonical_dir() {
  local d="$1" out=""
  [ -n "$d" ] || return 1
  case "$d" in
    "~") d="$HOME" ;;
    "~/"*) d="$HOME/${d#\~/}" ;;
  esac
  if [ -d "$d" ] || [ -L "$d" ]; then
    out="$(cd "$d" 2>/dev/null && pwd -P)" || return 1
  elif [ -f "$d" ]; then
    out="$(cd "$(dirname "$d")" 2>/dev/null && pwd -P)/$(basename "$d")" || return 1
  else
    return 1
  fi
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

# True when $1 is a lexical path whose canonical form differs (symlink alias).
_agmsg_reviewer_git_path_is_symlink_alias() {
  local p="$1" canon=""
  canon="$(agmsg_reviewer_git_canonical_dir "$p" 2>/dev/null)" || return 1
  [ "$p" != "$canon" ]
}

# Return 0 when an existing profile grant makes a new read grant on $1 unnecessary or unsafe.
agmsg_reviewer_profile_covers_git_candidate() {
  local canon="${1:-}" frag="${2:-}" rest="" path="" path_real="" perm=""
  [ -n "$canon" ] || return 1
  [ -n "$frag" ] || return 1
  rest="$frag"
  canon="$(agmsg_reviewer_git_canonical_dir "$canon")" || return 1
  while [ -n "$rest" ]; do
    case "$rest" in
      *\"=\"*)
        path="${rest#*\"}"
        path="${path%%\"*}"
        rest="${rest#*\"=\"}"
        case "$rest" in
          read\"*) perm=read; rest="${rest#read\"}" ;;
          write\"*) perm=write; rest="${rest#write\"}" ;;
          none\"*) rest="${rest#none\"}"; continue ;;
          *) break ;;
        esac
        case "$path" in
          :*) continue ;;
        esac
        path_real="$(agmsg_reviewer_git_canonical_dir "$path" 2>/dev/null)" || continue
        if [ "$perm" = write ] && _agmsg_reviewer_paths_overlap "$canon" "$path_real"; then
          echo "spawn: reviewer git metadata skipped (profile overlap with existing write grant): $canon" >&2
          return 0
        fi
        if [ "$perm" = read ]; then
          if [ "$path_real" = "$canon" ]; then
            echo "spawn: reviewer git metadata path already granted, skipping duplicate: $canon" >&2
            return 0
          fi
          case "$canon" in
            "$path_real"|"$path_real"/*)
              echo "spawn: reviewer git metadata covered by ancestor read grant: $canon" >&2
              return 0
              ;;
          esac
        fi
        ;;
      *) break ;;
    esac
  done
  return 1
}

_agmsg_reviewer_paths_overlap() {
  local a="$1" b="$2"
  [ -n "$a" ] && [ -n "$b" ] || return 1
  [ "$a" = "$b" ] && return 0
  if [ "$a" = "/" ] || [ "$b" = "/" ]; then
    return 0
  fi
  case "$a" in
    "$b"|"$b"/*) return 0 ;;
  esac
  case "$b" in
    "$a"|"$a"/*) return 0 ;;
  esac
  return 1
}

_agmsg_gitfile_target_absolute() {
  local gitfile="$1" base="$2" line="" target="" base_real=""
  [ -f "$gitfile" ] || return 1
  line="$(_agmsg_reviewer_git_read_single_line "$gitfile")" || return 1
  case "$line" in
    gitdir:[[:space:]]*) target="${line#gitdir:}" ;;
    *) return 1 ;;
  esac
  target="${target#"${target%%[![:space:]]*}"}"
  target="${target%"${target##*[![:space:]]}"}"
  [ -n "$target" ] || return 1
  base_real="$(agmsg_reviewer_git_canonical_dir "$base")" || return 1
  case "$target" in
    /*) ;;
    *) target="$base_real/$target" ;;
  esac
  agmsg_reviewer_git_canonical_dir "$target"
}

agmsg_reviewer_git_allowlist_source_ok() {
  local file="${1:?}" root parent
  shift
  [ -f "$file" ] || return 1
  if _agmsg_reviewer_path_symlink_in_ancestors "$file"; then
    echo "spawn: reviewer git metadata skipped (allowlist path contains a symlink): $file" >&2
    return 1
  fi
  # Compare file identities to handle symlink aliases, dot segments and
  # case-insensitive filesystems, including write access to a parent directory.
  parent="$file"
  while :; do
    for root in "$@"; do
      if [ "$parent" -ef "$root" ]; then
        echo "spawn: reviewer git metadata skipped (allowlist under reviewer write root): $root" >&2
        return 1
      fi
    done
    [ "$parent" != / ] || break
    parent="$(dirname "$parent")"
  done
}

agmsg_reviewer_git_worktree_common_store() {
  local cwd="$1" cwd_real="" common="" adm="" commondir="" commondir_real="" back="" back_real="" gitfile_target="" proj_git_real=""
  command -v git >/dev/null 2>&1 || return 1
  [ -d "$cwd" ] || return 1
  cwd_real="$(agmsg_reviewer_git_canonical_dir "$cwd")" || return 1
  common="$(_agmsg_reviewer_git_sanitized "$cwd" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 1
  [ -n "$common" ] || return 1
  common="$(agmsg_reviewer_git_canonical_dir "$common")" || return 1
  case "$common" in
    "$cwd_real"|"$cwd_real"/*) return 1 ;;
  esac
  adm="$(_agmsg_reviewer_git_sanitized "$cwd" rev-parse --absolute-git-dir 2>/dev/null)" || return 1
  adm="$(agmsg_reviewer_git_canonical_dir "$adm")" || return 1
  case "$adm" in
    "$common/worktrees/"*) ;;
    *) return 1 ;;
  esac
  [ -f "$adm/commondir" ] || return 1
  [ -f "$adm/gitdir" ] || return 1
  commondir="$(_agmsg_reviewer_git_read_single_line "$adm/commondir")" || return 1
  case "$commondir" in
    /*) commondir_real="$(agmsg_reviewer_git_canonical_dir "$commondir")" || return 1 ;;
    *)
      commondir_real="$(cd "$adm/$commondir" 2>/dev/null && pwd -P)" || return 1
      ;;
  esac
  [ "$commondir_real" = "$common" ] || return 1
  [ -f "$cwd_real/.git" ] || return 1
  back="$(_agmsg_reviewer_git_read_single_line "$adm/gitdir")" || return 1
  case "$back" in
    /*) ;;
    *)
      if command -v realpath >/dev/null 2>&1; then
        back="$(cd "$adm" && realpath "$back")" || return 1
      else
        back="$(cd "$adm" && cd "$(dirname "$back")" && pwd -P)/$(basename "$back")" || return 1
      fi
      ;;
  esac
  back_real="$(agmsg_reviewer_git_canonical_dir "$back")" || return 1
  proj_git_real="$(agmsg_reviewer_git_canonical_dir "$cwd_real/.git")" || return 1
  [ "$back_real" = "$proj_git_real" ] || return 1
  gitfile_target="$(_agmsg_gitfile_target_absolute "$cwd_real/.git" "$cwd_real")" || return 1
  [ "$gitfile_target" = "$adm" ] || return 1
  printf '%s\t%s' "$common" "$adm"
}

agmsg_reviewer_git_store_allowlisted() {
  local store="$1" file line
  shift
  file="$(agmsg_reviewer_git_stores_file)"
  agmsg_reviewer_git_allowlist_source_ok "$file" "$@" || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    # The caller discovers a canonical absolute path. Compare the literal
    # operator-supplied path so a relative entry or alias cannot retarget it.
    [ "$line" = "$store" ] && return 0
  done <"$file"
  return 1
}

# Append one MIN read grant for literal absolute path $1 if safe and not covered by $3 fragment.
_agmsg_reviewer_git_try_append_read() {
  local p="$1" existing="${2:-}" _outvar="${3:?}" canon=""
  [ -n "$p" ] || return 1
  if [ ! -e "$p" ]; then
    echo "spawn: reviewer git metadata skipped (missing path): $p" >&2
    return 2
  fi
  if ! _agmsg_reviewer_git_path_splice_safe "$p"; then
    echo "spawn: reviewer git metadata skipped (unsafe path): $p" >&2
    return 2
  fi
  if _agmsg_reviewer_git_path_is_symlink_alias "$p"; then
    echo "spawn: reviewer git metadata skipped (symlink alias): $p" >&2
    return 1
  fi
  canon="$(agmsg_reviewer_git_canonical_dir "$p")" || return 1
  if agmsg_reviewer_path_conflicts_execpolicy_home "$canon"; then
    echo "spawn: reviewer git metadata skipped (execpolicy home tree): $canon" >&2
    return 1
  fi
  if agmsg_reviewer_profile_covers_git_candidate "$canon" "$existing"; then
    return 1
  fi
  if eval "[ -z \"\${$_outvar}\" ]"; then
    eval "$_outvar=\", \\\"\$canon\\\"=\\\"read\\\"\""
  else
    eval "$_outvar=\"\${$_outvar}, \\\"\$canon\\\"=\\\"read\\\"\""
  fi
  return 0
}

agmsg_reviewer_git_metadata_roots() {
  local cwd="$1" existing="$2" common="" adm="" pair="" out="" rc="" p
  shift 2
  pair="$(agmsg_reviewer_git_worktree_common_store "$cwd")" || return 0
  common="${pair%%$'\t'*}"
  adm="${pair#*$'\t'}"
  [ -n "$common" ] && [ -n "$adm" ] || return 0
  agmsg_reviewer_git_store_allowlisted "$common" "$@" || {
    echo "spawn: reviewer git metadata skipped (common store not in host allowlist): $common" >&2
    return 0
  }
  if [ -d "$common/reftable" ]; then
    echo "spawn: reviewer git metadata: reftable layout unsupported; no grants (#93)" >&2
    return 0
  fi
  for p in "$adm" "$common/refs" "$common/objects" "$common/config"; do
    rc=0
    _agmsg_reviewer_git_try_append_read "$p" "$existing" out || rc=$?
    [ "$rc" -eq 2 ] && return 0
  done
  if [ -f "$common/packed-refs" ]; then
    rc=0
    _agmsg_reviewer_git_try_append_read "$common/packed-refs" "$existing" out || rc=$?
    [ "$rc" -eq 2 ] && return 0
  fi
  [ -n "$out" ] || return 0
  printf '%s' "$out"
}

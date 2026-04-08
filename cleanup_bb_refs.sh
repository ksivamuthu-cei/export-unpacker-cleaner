#!/usr/bin/env bash
# cleanup_bb_refs.sh — Remove unwanted refs (and their exclusive objects)
# from a Bitbucket Server export directory.
#
# Usage:
#   ./cleanup_bb_refs.sh <export_dir_or_tar.gz> [--dry-run] [pattern ...]
#
# The first argument can be either:
#   - A directory (already-extracted Bitbucket export)
#   - A .tar, .tar.gz, or .tgz file (the export archive from Bitbucket)
#     The archive is extracted to a temp directory, processed in-place, then
#     repacked to <original_name>.cleaned.<ext> alongside the input file.
#
# Patterns are fixed-string substrings matched against lines in packed-refs.
# Default patterns (when none supplied) remove all Bitbucket PR / internal refs:
#   refs/pull-requests/
#   refs/atl/
#   refs/heads/atl-
#
# Bitbucket PR ref format:
#   refs/pull-requests/<id>/from   — the source branch snapshot
#   refs/pull-requests/<id>/to     — the target branch snapshot
#
# Examples:
#   # Dry-run: show what would be removed without changing anything
#   ./cleanup_bb_refs.sh ./Bitbucket_export_30 --dry-run
#
#   # Remove ALL pull-request refs
#   ./cleanup_bb_refs.sh ./Bitbucket_export_30 refs/pull-requests/
#
#   # Remove a specific PR by number (both /from and /to)
#   ./cleanup_bb_refs.sh ./Bitbucket_export_30 refs/pull-requests/42/
#
#   # Remove only the /from ref of PR 42
#   ./cleanup_bb_refs.sh ./Bitbucket_export_30 refs/pull-requests/42/from
#
#   # Remove several specific PRs
#   ./cleanup_bb_refs.sh ./Bitbucket_export_30 refs/pull-requests/42/ refs/pull-requests/99/
#
#   # Remove all Atlassian internal refs and PRs
#   ./cleanup_bb_refs.sh ./Bitbucket_export_30 refs/pull-requests/ refs/atl/
#
#   # Remove a specific branch
#   ./cleanup_bb_refs.sh ./Bitbucket_export_30 refs/heads/my-old-branch
#
# Originals are backed up as <file>.bak before any modification.
set -euo pipefail

# ─── args ────────────────────────────────────────────────────────────────────
EXPORT_INPUT="${1:?Usage: $0 <export_dir_or_tar.gz> [--dry-run] [pattern ...]}"
shift

DRY_RUN=false
PATTERNS=()
for arg in "$@"; do
  if [[ "$arg" == "--dry-run" ]]; then
    DRY_RUN=true
  else
    PATTERNS+=("$arg")
  fi
done

# Default: common Bitbucket noise refs
if [[ ${#PATTERNS[@]} -eq 0 ]]; then
  PATTERNS=(
    "refs/pull-requests/"
    "refs/atl/"
    "refs/heads/atl-"
  )
fi

# ─── helpers ─────────────────────────────────────────────────────────────────
info()  { echo "[INFO]  $*"; }
warn()  { echo "[WARN]  $*"; }
error() { echo "[ERROR] $*" >&2; exit 1; }
# ─── resolve input (directory or tar.gz) ─────────────────────────────────────
TAR_INPUT=false
TAR_INPUT_PATH=""
TAR_INPUT_EXT=""
EXTRACT_DIR=""

if [[ -f "$EXPORT_INPUT" ]]; then
  case "$EXPORT_INPUT" in
    *.tar.gz) TAR_INPUT_EXT=".tar.gz" ;;
    *.tgz)    TAR_INPUT_EXT=".tgz"    ;;
    *.tar)    TAR_INPUT_EXT=".tar"    ;;
    *) error "'$EXPORT_INPUT' is not a supported archive (.tar, .tar.gz, .tgz) or directory" ;;
  esac
  TAR_INPUT=true
  TAR_INPUT_PATH=$(cd "$(dirname "$EXPORT_INPUT")" && pwd)/$(basename "$EXPORT_INPUT")
  EXTRACT_DIR=$(mktemp -d)
  info "Extracting $TAR_INPUT_PATH ..."
  case "$TAR_INPUT_EXT" in
    .tar)    tar -xf  "$TAR_INPUT_PATH" -C "$EXTRACT_DIR" ;;
    *)       tar -xzf "$TAR_INPUT_PATH" -C "$EXTRACT_DIR" ;;
  esac
  # Find the top-level export dir inside (handles archives with a wrapper folder)
  TOP=$(find "$EXTRACT_DIR" -maxdepth 2 -name 'com.atlassian.bitbucket.server.bitbucket-git_git' -type d | head -1)
  if [[ -z "$TOP" ]]; then
    EXPORT_DIR="$EXTRACT_DIR"
  else
    EXPORT_DIR=$(dirname "$TOP")
  fi
  info "Export root: $EXPORT_DIR"
elif [[ -d "$EXPORT_INPUT" ]]; then
  EXPORT_DIR="$EXPORT_INPUT"
else
  error "'$EXPORT_INPUT' is not a supported archive (.tar, .tar.gz, .tgz) or directory"
fi
# ─── locate repos ────────────────────────────────────────────────────────────
REPOS_BASE="$EXPORT_DIR/com.atlassian.bitbucket.server.bitbucket-git_git/repositories"
[[ -d "$REPOS_BASE" ]] || error "Not a Bitbucket export directory (missing $REPOS_BASE)"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# ─── process each repository ─────────────────────────────────────────────────
shopt -s nullglob
repo_dirs=("$REPOS_BASE"/*/  )
[[ ${#repo_dirs[@]} -gt 0 ]] || error "No repository directories found under $REPOS_BASE"

for REPO_DIR in "${repo_dirs[@]}"; do
  REPO_ID=$(basename "$REPO_DIR")
  OBJECTS_TAR="$REPO_DIR/contents/objects.atl.tar"
  META_GZ="$REPO_DIR/metadata/metadata.atl.tar.atl.gz"

  echo ""
  echo "══════════════════════════════════════════════"
  info "Repository: $REPO_ID"

  if [[ ! -f "$OBJECTS_TAR" ]]; then warn "Missing $OBJECTS_TAR — skipping"; continue; fi
  if [[ ! -f "$META_GZ"     ]]; then warn "Missing $META_GZ — skipping"; continue; fi

  RW="$WORK/repo_$REPO_ID"
  mkdir -p "$RW/objects" "$RW/meta" "$RW/git"

  # ── extract ----------------------------------------------------------------
  tar -xf "$OBJECTS_TAR" -C "$RW/objects/"
  gunzip -c "$META_GZ" | tar -x -C "$RW/meta/"

  PACKED_REFS="$RW/meta/packed-refs"
  [[ -f "$PACKED_REFS" ]] || { warn "No packed-refs in repo $REPO_ID — skipping"; continue; }

  # ── find refs matching patterns -------------------------------------------
  REFS_TO_REMOVE=()
  while IFS= read -r line; do
    [[ "$line" =~ ^# || -z "$line" ]] && continue
    for pat in "${PATTERNS[@]}"; do
      if echo "$line" | grep -qF "$pat"; then
        REFS_TO_REMOVE+=("$line")
        break
      fi
    done
  done < "$PACKED_REFS"

  if [[ ${#REFS_TO_REMOVE[@]} -eq 0 ]]; then
    info "No matching refs — nothing to do for repo $REPO_ID"
    continue
  fi

  info "Refs to remove:"
  printf '    %s\n' "${REFS_TO_REMOVE[@]}"

  if $DRY_RUN; then
    info "[DRY-RUN] Would remove ${#REFS_TO_REMOVE[@]} refs from repo $REPO_ID — no files changed"
    continue
  fi

  # ── rebuild temp git repo for object-reachability analysis ----------------
  git init --bare "$RW/git" -q

  # Copy loose objects
  (cd "$RW/objects" && find . -type f | while read -r f; do
    d="$RW/git/objects/$(dirname "$f" | sed 's|^\./||')"
    mkdir -p "$d"
    cp "$f" "$d/"
  done)

  cp "$PACKED_REFS"         "$RW/git/packed-refs"
  cp "$RW/meta/HEAD"        "$RW/git/HEAD"

  # ── build keep-refs exclusion list ----------------------------------------
  KEEP_ARGS=()
  while IFS= read -r line; do
    [[ "$line" =~ ^# || -z "$line" ]] && continue
    IS_REMOVED=false
    for rline in "${REFS_TO_REMOVE[@]}"; do
      [[ "$line" == "$rline" ]] && IS_REMOVED=true && break
    done
    if ! $IS_REMOVED; then
      KEEP_ARGS+=("^$(echo "$line" | awk '{print $2}')")
    fi
  done < "$PACKED_REFS"

  # ── collect objects exclusively reachable from removed refs ---------------
  EXCLUSIVE_OBJS_FILE="$RW/exclusive_objs.txt"
  : > "$EXCLUSIVE_OBJS_FILE"
  for rline in "${REFS_TO_REMOVE[@]}"; do
    ref=$(echo "$rline" | awk '{print $2}')
    (cd "$RW/git" && git rev-list --objects "$ref" "${KEEP_ARGS[@]}" 2>/dev/null || true) \
      | awk '{print $1}' >> "$EXCLUSIVE_OBJS_FILE"
  done
  # Deduplicate
  sort -u "$EXCLUSIVE_OBJS_FILE" -o "$EXCLUSIVE_OBJS_FILE"

  EXCLUSIVE_COUNT=$(wc -l < "$EXCLUSIVE_OBJS_FILE" | tr -d ' ')
  info "Objects to prune: $EXCLUSIVE_COUNT"

  # ── remove exclusive objects -----------------------------------------------
  while IFS= read -r sha; do
    [[ -z "$sha" ]] && continue
    dir="${sha:0:2}"
    file="${sha:2}"
    rm -f "$RW/objects/$dir/$file"
  done < "$EXCLUSIVE_OBJS_FILE"

  # ── remove empty two-char dirs (optional, keeps tar clean) ----------------
  find "$RW/objects" -mindepth 1 -maxdepth 1 -type d -empty -delete 2>/dev/null || true

  # ── update packed-refs -----------------------------------------------------
  # Build a file of ref names to remove, one per line, for grep -Ff
  REMOVE_REFS_FILE="$RW/refs_to_remove.txt"
  : > "$REMOVE_REFS_FILE"
  for rline in "${REFS_TO_REMOVE[@]}"; do
    echo "$rline" | awk '{print $2}' >> "$REMOVE_REFS_FILE"
  done
  grep -vFf "$REMOVE_REFS_FILE" "$PACKED_REFS" > "$PACKED_REFS.new" || true
  mv "$PACKED_REFS.new" "$PACKED_REFS"

  info "Updated packed-refs:"
  cat "$PACKED_REFS" | sed 's/^/    /'

  # ── backup originals -------------------------------------------------------
  cp "$OBJECTS_TAR"  "${OBJECTS_TAR}.bak"
  cp "$META_GZ"      "${META_GZ}.bak"

  # ── repack objects.atl.tar -------------------------------------------------
  remaining_objs=()
  while IFS= read -r f; do
    remaining_objs+=("$f")
  done < <(cd "$RW/objects" && find . -type f | sed 's|^\./||' | sort)

  if [[ ${#remaining_objs[@]} -gt 0 ]]; then
    (cd "$RW/objects" && tar -cf "$OBJECTS_TAR" "${remaining_objs[@]}")
  else
    # Empty tar (no objects left)
    tar -cf "$OBJECTS_TAR" -T /dev/null
  fi
  info "objects.atl.tar: ${#remaining_objs[@]} objects"

  # ── repack metadata.atl.tar.atl.gz ----------------------------------------
  (cd "$RW/meta" && tar -c config HEAD packed-refs app-info | gzip -n > "$META_GZ")

  # ── verify with git fsck ---------------------------------------------------
  VR="$WORK/verify_$REPO_ID"
  git init --bare "$VR" -q
  tar -xf "$OBJECTS_TAR" -C "$VR/objects/"
  gunzip -c "$META_GZ" | tar -xO packed-refs > "$VR/packed-refs" 2>/dev/null || true
  gunzip -c "$META_GZ" | tar -xO HEAD        > "$VR/HEAD"        2>/dev/null || true

  if cd "$VR" && git fsck --full 2>&1 | grep -qiE "^error|missing object"; then
    warn "git fsck found issues in repo $REPO_ID — restoring backup!"
    cp "${OBJECTS_TAR}.bak" "$OBJECTS_TAR"
    cp "${META_GZ}.bak"     "$META_GZ"
  else
    info "git fsck: OK"
    info "Remaining branches:"
    (cd "$VR" && git branch -a | sed 's/^/    /')
    info "Saved: ${OBJECTS_TAR}.bak  ${META_GZ}.bak"
  fi
done

echo ""
echo "══════════════════════════════════════════════"
info "All repositories processed."
if $DRY_RUN; then
  info "(Dry-run mode — no files were modified)"
fi

# ─── repack export archive if input was an archive ────────────────────────────
if $TAR_INPUT && ! $DRY_RUN; then
  STEM=$(basename "$TAR_INPUT_PATH" "$TAR_INPUT_EXT")
  OUT_DIR=$(dirname "$TAR_INPUT_PATH")
  OUT_FILE="$OUT_DIR/${STEM}.cleaned${TAR_INPUT_EXT}"
  info "Repacking cleaned export to $OUT_FILE ..."
  case "$TAR_INPUT_EXT" in
    .tar) (cd "$(dirname "$EXPORT_DIR")" && tar -cf  "$OUT_FILE" "$(basename "$EXPORT_DIR")") ;;
    *)    (cd "$(dirname "$EXPORT_DIR")" && tar -czf "$OUT_FILE" "$(basename "$EXPORT_DIR")") ;;
  esac
  info "Done: $OUT_FILE"
elif $TAR_INPUT && $DRY_RUN; then
  info "(Dry-run: extracted to $EXTRACT_DIR — no output archive written)"
fi

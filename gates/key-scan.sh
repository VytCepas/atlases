#!/bin/sh
# key-scan.sh: stops a password, key or token on its way to main.
#   sh gates/key-scan.sh <base>        scan the commits HEAD adds to <base>, for example origin/main
#   sh gates/key-scan.sh --staged      scan what the next commit would add, before it exists
#   sh gates/key-scan.sh --self-test   prove that a key is found and a plain name is not
# A new binary file of many megabytes makes it slow, about 20 s for each MB; pictures and PDFs are skipped.
# It never prints a value. A made-up value in a test: write gitleaks:allow in a comment on that line.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION=8.30.1
TMP="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/key-scan.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
die() { echo "key-scan: $1" >&2; exit 2; }
sum256() { if command -v sha256sum > /dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

# The scanner on PATH at this version, else the official release, checked against the sums pinned here.
SCANNER=gitleaks
if [ "$(gitleaks version 2> /dev/null || :)" != "$VERSION" ]; then
  case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) a=linux_x64 s=551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb ;;
    Linux-aarch64 | Linux-arm64) a=linux_arm64 s=e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080 ;;
    Darwin-x86_64) a=darwin_x64 s=dfe101a4db2255fc85120ac7f3d25e4342c3c20cf749f2c20a18081af1952709 ;;
    Darwin-arm64) a=darwin_arm64 s=b40ab0ae55c505963e365f271a8d3846efbc170aa17f2607f13df610a9aeb6a5 ;;
    *) die "no scanner for $(uname -s) $(uname -m)" ;;
  esac
  curl -sSfL --retry 3 -o "$TMP/scanner.tgz" \
    "https://github.com/gitleaks/gitleaks/releases/download/v$VERSION/gitleaks_${VERSION}_$a.tar.gz" || die "the scanner could not be downloaded"
  [ "$(sum256 "$TMP/scanner.tgz" | cut -d' ' -f1)" = "$s" ] || die "the downloaded scanner is not the pinned one"
  tar -xzf "$TMP/scanner.tgz" -C "$TMP" gitleaks
  SCANNER="$TMP/gitleaks"
fi

# scan <folder> <base or --staged>: 0 clean, 3 something found, anything else means nothing was judged.
# --text also reads a file git calls binary, --remerge-diff what a merge commit changed by itself. Git runs once on its
# own first, and an ERR line counts as a failure, because gitleaks says "no leaks" when git breaks underneath it.
scan() {
  d="$1"
  if [ "$2" = --staged ]; then
    git -C "$d" diff --cached > /dev/null || return 2
    set -- --pre-commit --staged
  else
    git -C "$d" log -p --text --remerge-diff "$2..HEAD" > /dev/null || return 2
    set -- --log-opts "--text --remerge-diff $2..HEAD"
  fi
  code=0
  "$SCANNER" git --config "$ROOT/.gitleaks.toml" "$@" --exit-code 3 --redact=100 --no-banner --no-color --verbose "$d" > "$TMP/log" 2>&1 || code=$?
  cat "$TMP/log"
  if grep -q ' ERR ' "$TMP/log"; then return 2; fi
  return "$code"
}

if [ "${1:-}" = --self-test ]; then
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE # set when git calls this from a hook; the test repo is its own
  export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@localhost GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@localhost
  r="$TMP/repo"
  g() { git -C "$r" "$@"; }
  # expect <exit code> <what> <base or --staged>
  expect() {
    rc=0
    scan "$r" "$3" > "$TMP/out" 2>&1 || rc=$?
    [ "$rc" = "$1" ] || { cat "$TMP/out" >&2; die "self-test failed: $2 gave $rc, not $1"; }
  }
  # try <exit code> <what> <line>: that line on top of base, before and after the commit
  try() {
    g checkout -q --detach "$base"
    printf '%s\n' "$3" > "$r/sample.txt"
    g add sample.txt
    expect "$1" "$2, staged" --staged
    g commit -q -m sample
    expect "$1" "$2" "$base"
  }
  git init -q "$r"
  g commit -q --allow-empty -m base
  base="$(g rev-parse HEAD)"
  fake="$(printf 'key-scan self-test' | sum256 | cut -c1-40)" # built here, so this file holds nothing key-shaped
  word=holiday24
  try 3 "a key with no known maker" "api_key = \"$fake\""
  try 3 "a GitHub token" "ghp_$(printf '%s' "$fake" | cut -c1-36)"
  try 3 "a password made of words" "password = \"summer.$word\""
  try 3 "a key in short groups" "secret_key = \"qzk12.hjt34.mnb56.$word\""
  try 0 "a plain name" 'dedup_key = "sample_feed.hourly_limit=no_rows"'

  g checkout -q --detach "$base"
  printf '*.txt -diff\n' > "$r/.gitattributes"
  printf 'api_key = "%s"\n' "$fake" > "$r/sample.txt"
  g add .
  g commit -q -m binary
  expect 3 "a key in a file git calls binary" "$base"

  g checkout -q --detach "$base"
  g commit -q --allow-empty -m side
  side="$(g rev-parse HEAD)"
  g checkout -q --detach "$base"
  g commit -q --allow-empty -m ours
  g merge -q --no-ff --no-commit "$side" > "$TMP/out" 2>&1
  printf 'api_key = "%s"\n' "$fake" > "$r/sample.txt"
  g add .
  g commit -q -m merge
  expect 3 "a key added by the merge itself" "$base"

  expect 2 "a history git can't read" nowhere
  echo "key-scan: self-test ok, every planted key was found, the plain name passed"
  exit 0
fi

base="${1:-}"
[ -n "$base" ] || die "name the base to compare with, for example origin/main"
if [ "$base" = --staged ]; then
  what="the staged changes"
else
  git -C "$ROOT" rev-parse -q --verify "$base^{commit}" > /dev/null || die "$base is not here; in CI the checkout needs fetch-depth: 0"
  n="$(git -C "$ROOT" rev-list --count "$base..HEAD")"
  [ "$n" -gt 0 ] || die "HEAD adds no commit to $base, so nothing was scanned"
  what="$n new commit(s)"
fi
rc=0
scan "$ROOT" "$base" || rc=$?
case "$rc" in
  0) echo "key-scan: no key in $what" ;;
  3)
    echo "::error title=key-scan::a password, key or token is in $what, see the file and line above"
    echo "Real: take it out, and if it was ever pushed, replace it at its maker first. Made up: write gitleaks:allow in a comment on that line."
    exit 1
    ;;
  *) die "the scanner stopped with $rc, so nothing was judged" ;;
esac

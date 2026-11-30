#!/usr/bin/env bash
# Fetches Izcal's pinned test-only data sets (tools/test-data.toml) into a
# cache outside the repository, checks each archive's SHA-256 and unpacks
# it. Nothing fetched here is committed, linked or shipped.
#
# A set's `format` says what was downloaded: tar.gz (the default, with
# `strip` components removed), zip (needs unzip), or file (one data file,
# placed in the tree under its own name). The hash is always of the
# downloaded bytes, so a pin is checked before anything is unpacked.
#
# A tar.gz set may add `paths`, a space-separated list of members to
# unpack *after* `strip` is applied -- so `paths = "css/CSS2"` on a whole
# repository tarball leaves only that directory on disk. The hash still
# covers the whole archive, so the pin means the same thing either way;
# what `paths` saves is the unpacking and the disk, which for a
# repository the size of WPT is the difference between 51 MB and 1.5 GB.
#
#   tools/fetch-test-data.sh [--check] [NAME ...]
#
# NAME is a table of tools/test-data.toml (default: all of them).
# --check verifies the cached archives and unpacked trees, downloading
#         nothing; it fails if one is missing or its hash differs.
# Environment: IZCAL_TEST_DATA (default ~/.cache/izcal/test-data).
# Layout: $IZCAL_TEST_DATA/archives/<name>-<commit>.<ext> and the tree in
#         $IZCAL_TEST_DATA/<name>-<commit>/, with .izcal-sha256 inside it
#         naming the archive it came from. A set with no commit of its own
#         gives `pin` instead, and that is used in both names.
# Bash 3.2 compatible (macOS /bin/bash).
set -euo pipefail
cd "$(dirname "$0")/.."

TOML=tools/test-data.toml
CACHE=${IZCAL_TEST_DATA:-$HOME/.cache/izcal/test-data}
CHECK=0
names=()
while [ $# -gt 0 ]; do
  case "$1" in
    --check) CHECK=1 ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    -*) echo "fetch-test-data.sh: unknown option $1" >&2; exit 2 ;;
    *) names+=("$1") ;;
  esac
  shift
done
if [ ${#names[@]} -eq 0 ]; then
  while IFS= read -r n; do names+=("$n"); done < <(awk '/^\[[A-Za-z0-9_-]+\]$/ { gsub(/[][]/, ""); print }' "$TOML")
fi

# field NAME KEY: the string value of KEY in table [NAME].
field() {
  awk -v t="[$1]" -v k="$2" '
    /^\[/ { in_t = ($0 == t); next }
    in_t && $1 == k && $2 == "=" {
      v = $0; sub(/^[^=]*= *"/, "", v); sub(/" *$/, "", v); print v; exit
    }' "$TOML"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}

# A content hash of an unpacked tree: every regular file's path and its
# bytes, in C order, hashed into one value.
#
# This exists because a `codeload.github.com` tar.gz is **not** a stable
# identity for a commit. Measured 13 November 2026, on WPT's archive for
# 33926aca: 106,514,027 bytes at 16:16 (sha256 4eda43c0...) and
# 106,513,262 bytes at 17:16 (sha256 3350857a...), both complete, both
# `gzip -t` clean, one hour apart, the same commit -- and `diff -rq`
# between the two unpacked css/CSS2 trees found nothing. GitHub had
# re-generated the archive; the content had not changed.
#
# An archive hash alone therefore fails for a reason that has nothing to
# do with the data, and repinning it proves nothing about what arrived.
# So a set may declare `tree_sha256`: the identity is then the content,
# the archive hash becomes a note rather than a gate, and a set without
# a tree hash keeps the archive hash as its gate, unchanged.
# The paths an archive DECLARES, in `./path` form, sorted, one per line.
#
# This exists because `tree_sha256_of` reads a tree on disk and a tree on disk
# is not only what the archive put there. `wast-differential` runs
# `make -C .../wasm-spec-<commit>/interpreter`, building the OCaml reference
# interpreter INSIDE the unpacked tree: measured 2026-11-29, a fresh unpack of
# the pinned archive holds 1,296 files and this machine's built tree holds
# 1,846, so the content hash of the built tree (64d21bae...) is not the content
# hash of the archive (705ca78a...). Without this restriction a content pin
# holds for exactly one verification and fails on every later one, which is why
# `wasm-spec` could not take a `tree_sha256` at all.
#
# The archive is the right oracle for "what did the archive contain" and it is
# already here and already checked against its own pin. Nothing new is stored in
# the tree, so the pinned hashes do not move and an existing cache needs no
# refetch.
#
# Only `tar.gz` is restricted. `zip` and `file` sets are data drops that nothing
# builds into, and a set whose format has no listing falls back to hashing the
# whole tree -- the behaviour before this existed.
archive_paths_of() {
  # $1 archive, $2 strip count
  tar -tzf "$1" \
    | cut -d/ -f"$(( ${2:-1} + 1 ))"- \
    | sed -e '/^$/d' -e 's|/$||' -e 's|^|./|' \
    | LC_ALL=C sort -u
}

tree_sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then hasher="sha256sum"
  else hasher="shasum -a 256"; fi
  # Three streams, concatenated in a fixed order, then hashed:
  #
  #   f <hash> <path>   every regular file, by its bytes
  #   x <path>          every regular file whose owner-execute bit is set
  #   l <path> -> <t>   every symbolic link, by its target
  #
  # The second and third are there because the first alone would not see
  # a changed symlink target or a dropped executable bit, and this hash
  # is the identity the pin rests on. Empty directories are not covered;
  # no test-data set has one that carries meaning, and `find -type d`
  # would make every unpack order-dependent on the file system.
  #
  # The per-file lines are normalised to `<hash> <path>` with one space,
  # because GNU coreutils and the BSD/Perl `shasum` separate the two
  # differently and the pin would otherwise be platform-dependent.
  # `.izcal-sha256` is excluded: it holds the archive pin, and hashing
  # it would make the content hash depend on the thing it replaces.
  # $2, when given, is a file of allowed `./path` lines: anything on disk that
  # the archive did not declare is dropped. The membership test is an awk hash
  # lookup over whole lines -- exact, not a pattern match, and linear in the
  # number of paths. Paths with SPACES survive it (measured: test262 has 1,
  # wpt-css2 has 8). A path holding a control character would not survive it,
  # and what catches that is the PIN failing -- the dropped path changes the
  # hash. The allow-list builder additionally names such a path when it can see
  # one, which for a newline it cannot, because the newline is that file's own
  # line separator.
  allow="${2:-}"
  if [ -n "$allow" ]; then
    # A HASH LOOKUP, not a pattern match. The first version of this used
    # `grep -z -F -x -f`, which is O(paths x patterns) in BSD grep: `--check
    # test262` went from 1.8 s to over 120 s on 57,203 paths against 59,320
    # allowed ones, which is a worse cost than the defect. awk loads the
    # allow-list into an array once and filters in a single pass.
    #
    # Lines, not NUL records, because macOS awk reads only the first record
    # with `RS="\0"` -- measured. The NUL enumeration is converted and
    # converted back, so a path with SPACES still reaches `xargs -0` whole;
    # the printability guard where the allow-list is built is what makes
    # line conversion safe.
    keep_z() { tr '\0' '\n' | keep_n | tr '\n' '\0'; }
    keep_n() { awk 'NR==FNR { a[$0] = 1; next } $0 in a' "$allow" -; }
  else
    keep_z() { cat; }
    keep_n() { cat; }
  fi
  # shellcheck disable=SC2086 # hasher is a command and its flags
  ( cd "$1" && {
      find . -type f ! -name .izcal-sha256 -print0 \
        | LC_ALL=C sort -z \
        | keep_z \
        | xargs -0 $hasher \
        | awk '{ h = $1; $1 = ""; sub(/^ +/, ""); print "f " h " " $0 }'
      find . -type f -perm -u+x ! -name .izcal-sha256 \
        | LC_ALL=C sort \
        | keep_n \
        | sed 's/^/x /'
      # The path is filtered BEFORE the line is formatted. Filtering after
      # would compare `l ./p -> t` against the allowed bare path `./p` and
      # drop every symlink -- which it did, and the no-op check below is what
      # caught it: restricting a FRESH unpack must not change its hash, and
      # it did, by exactly the one symlink this set has.
      find . -type l \
        | LC_ALL=C sort \
        | keep_n \
        | while IFS= read -r p; do printf 'l %s -> %s\n' "$p" "$(readlink "$p")"; done
    } | $hasher | awk '{print $1}' )
}

status=0
mkdir -p "$CACHE/archives"
for name in "${names[@]}"; do
  commit=$(field "$name" commit); url=$(field "$name" url)
  # A file published without a revision of its own gives `pin` instead.
  [ -z "$commit" ] && commit=$(field "$name" pin)
  want=$(field "$name" sha256); strip=$(field "$name" strip)
  want_tree=$(field "$name" tree_sha256)
  paths=$(field "$name" paths)
  format=$(field "$name" format); format=${format:-tar.gz}
  if [ -z "$commit" ] || [ -z "$url" ] || [ -z "$want" ]; then
    echo "fetch-test-data.sh: [$name] needs commit or pin, url and sha256 in $TOML" >&2; exit 2
  fi
  case "$format" in
    tar.gz) ext=tar.gz ;;
    zip)    ext=zip ;;
    file)   ext=${url##*.}; [ "$ext" = "$url" ] && ext=data ;;
    *) echo "fetch-test-data.sh: [$name] unknown format $format" >&2; exit 2 ;;
  esac
  archive="$CACHE/archives/$name-$commit.$ext"
  tree="$CACHE/$name-$commit"

  # The allow-list restricting the content hash to what the archive declared.
  # Built only when this set pins its content AND the format has a listing; a
  # set without it hashes the whole tree, exactly as before this existed.
  allowfile=""
  if [ -n "$want_tree" ] && [ "$format" = "tar.gz" ] && [ -f "$archive" ]; then
    allowfile="$CACHE/archives/.$name-$commit.allow"
    # Reused when it is newer than the archive it describes. The archive is
    # immutable -- it is pinned by hash and a refetch replaces it, which makes
    # the replacement newer -- so its member list is immutable too. Listing it
    # every run cost 3-5 s on test262's 59,320 members, against 1.8 s for the
    # whole check before any of this; caching takes that back.
    if [ ! -f "$allowfile" ] || [ "$archive" -nt "$allowfile" ]; then
      archive_paths_of "$archive" "${strip:-1}" > "$allowfile"
    fi
    # WHAT PROTECTS THE PIN IS THE PIN. If a path is mangled here it drops out
    # of the allowed set, the restricted hash loses that file, and the check
    # FAILS -- loudly, by mismatch. That is the guarantee; the message below is
    # only a better error for the cases it can actually see.
    #
    # AND IT CANNOT SEE THE CASE IT WAS FIRST WRITTEN FOR. A newline inside a
    # path IS the line separator in this file, so by the time the list exists
    # the newline has become a line break and no pattern can find it. GNU
    # `tar -t` also escapes control characters by default, so a literal tab may
    # never reach here at all. An earlier version of this comment said such
    # paths were "refused loudly"; that was wrong, and the hash mismatch is what
    # actually catches them.
    #
    # `[[:cntrl:]]`, NOT `[^[:print:]]`: the latter is implementation and locale
    # dependent above 0x7F. Measured 2026-11-29 -- BSD grep under `LC_ALL=C` on
    # this Mac ACCEPTS a UTF-8 path, while GNU grep in the C locale treats bytes
    # >= 0x80 as non-printable and would refuse one. That version would have
    # passed here and refused in CI, on a set like WPT that carries many UTF-8
    # paths. `[[:cntrl:]]` is 0x00-0x1F and 0x7F on both; a space or a UTF-8
    # path passes and is filtered correctly.
    # Piped through `cat -v`. The line being printed comes from an UNTRUSTED
    # archive and holds a control character by definition, so echoing it raw
    # would put an ESC or CR straight into a terminal or a CI log, where it can
    # forge or erase surrounding output. The guard for a hostile path must not
    # itself be the way that path reaches a log.
    bad=$(LC_ALL=C grep -n -m1 '[[:cntrl:]]' "$allowfile" 2>/dev/null | cat -v || true)
    if [ -n "$bad" ]; then
      rm -f "$allowfile"
      echo "fetch-test-data.sh: $name: a path in $archive holds a control" >&2
      echo "                    character, so the allow-list line is not the" >&2
      echo "                    path: $bad" >&2
      exit 2
    fi
  fi

  if [ "$CHECK" = 1 ]; then
    if [ ! -f "$archive" ]; then echo "MISSING $name: $archive"; status=1; continue; fi
    got=$(sha256_of "$archive")
    if [ "$got" != "$want" ] && [ -z "$want_tree" ]; then
      echo "BAD     $name: sha256 $got, pinned $want"; status=1; continue
    fi
    if [ -n "$want_tree" ]; then
      # The content is the identity, so the marker file's archive pin
      # does not decide: a tree unpacked from a re-compressed archive of
      # the same commit is the same tree.
      if [ ! -d "$tree" ]; then
        echo "MISSING $name: $tree"; status=1; continue
      fi
      got_tree=$(tree_sha256_of "$tree" "$allowfile")
      if [ "$got_tree" != "$want_tree" ]; then
        echo "BAD     $name: tree_sha256 $got_tree, pinned $want_tree"; status=1; continue
      fi
    elif [ ! -f "$tree/.izcal-sha256" ] || [ "$(cat "$tree/.izcal-sha256")" != "$want" ]; then
      echo "STALE   $name: $tree is not unpacked from the pinned archive"; status=1; continue
    fi
    echo "OK      $name $commit $tree"
    continue
  fi

  if [ -f "$archive" ] && { [ "$(sha256_of "$archive")" = "$want" ] || [ -n "$want_tree" ]; }; then
    echo "cached  $name: $archive"
  else
    echo "fetch   $name: $url"
    curl --proto '=https' --tlsv1.2 -fsSL --retry 3 -o "$archive.part" "$url"
    got=$(sha256_of "$archive.part")
    if [ "$got" != "$want" ]; then
      if [ -n "$want_tree" ]; then
        # The content is what this set is pinned by; the archive hash is
        # a note, because GitHub re-compresses archives (above).
        echo "note    $name: archive sha256 $got, pinned $want; checking tree_sha256"
      else
        rm -f "$archive.part"
        echo "fetch-test-data.sh: $name: sha256 $got does not match the pin $want" >&2
        exit 1
      fi
    fi
    mv "$archive.part" "$archive"
  fi

  if [ -f "$tree/.izcal-sha256" ] \
     && { [ "$(cat "$tree/.izcal-sha256")" = "$want" ] \
          || { [ -n "$want_tree" ] && [ "$(tree_sha256_of "$tree" "$allowfile")" = "$want_tree" ]; }; }; then
    echo "OK      $name $commit $tree"
    continue
  fi
  # Unpack into a fresh sibling, then swap it in, so a failed unpack never
  # leaves a half tree that looks complete.
  tmp="$tree.unpack.$$"
  rm -rf "$tmp"; mkdir -p "$tmp"
  case "$format" in
    tar.gz)
      if [ -n "$paths" ]; then
        # The members are named under the archive's own top directory,
        # which `strip` then removes; so the patterns are built from it.
        # `head -1` closes the pipe, and under `pipefail` a tar that
        # dies of SIGPIPE on a 1.5 GB listing would abort the script.
        # bsdtar does not, GNU tar can, so pipefail is turned off for
        # this one substitution rather than left to the platform.
        top=$(set +o pipefail; tar -tzf "$archive" | head -1 | cut -d/ -f1)
        wildcards=""
        for p in $paths; do wildcards="$wildcards $top/$p"; done
        # shellcheck disable=SC2086
        tar -xzf "$archive" -C "$tmp" --strip-components "${strip:-1}" $wildcards
      else
        tar -xzf "$archive" -C "$tmp" --strip-components "${strip:-1}"
      fi
      ;;
    zip)
      if ! command -v unzip >/dev/null 2>&1; then
        rm -rf "$tmp"
        echo "fetch-test-data.sh: $name is a zip and unzip is not installed" >&2; exit 2
      fi
      unzip -q -o "$archive" -d "$tmp"
      ;;
    file) cp "$archive" "$tmp/${url##*/}" ;;
  esac
  if [ -n "$want_tree" ]; then
    got_tree=$(tree_sha256_of "$tmp" "$allowfile")
    if [ "$got_tree" != "$want_tree" ]; then
      rm -rf "$tmp"
      # The cached archive produced a tree that is not the pinned one,
      # so it is removed: with `tree_sha256` set the archive hash no
      # longer rejects it, and leaving it would make every later run
      # fail the same way from the same bytes.
      rm -f "$archive"
      echo "fetch-test-data.sh: $name: tree_sha256 $got_tree does not match the pin $want_tree" >&2
      echo "fetch-test-data.sh: $name: removed $archive; run again to fetch it" >&2
      exit 1
    fi
  fi
  printf '%s\n' "$want" > "$tmp/.izcal-sha256"
  rm -rf "$tree"; mv "$tmp" "$tree"
  echo "OK      $name $commit $tree"
done
exit $status

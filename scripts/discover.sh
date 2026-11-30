#!/usr/bin/env bash
# Discovers the PKGBUILDs to build:
#   1. the packages/<name>/PKGBUILD folders (detected automatically)
#   2. the packages.txt entries (URL or local path)
# Writes the list to .ci/packages.tsv, the discovered count to .ci/count and
# the entries that could not be used to .ci/skipped.tsv.
#
# A broken entry (dead URL, renamed release, unreadable PKGBUILD, missing
# path) does not abort the discovery: it is recorded and every other package
# is still built, so a single run reports everything at once.
# scripts/summary.sh then turns the run red, which blocks the deployment
# (fail-closed): a transient upstream error can therefore never silently
# unpublish a package.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/common.sh"

# URL PKGBUILDs are fetched again on every run: that is what lets us
# follow AUR updates without pushing anything.
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR" "$CI_DIR"
: >"$CI_DIR/skipped.tsv"

declare -A OWNER=()

# Records an entry that cannot be used, without hiding the rest of the run.
skip() {
  local reason="$1" entry="$2"
  warn "skipped: $entry ($reason)"
  printf '%s\t%s\n' "$reason" "$entry" >>"$CI_DIR/skipped.tsv"
  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
    printf '::warning::Skipped PKGBUILD: %s — %s\n' "$entry" "$reason"
  fi
}

register_dir() {
  local dir="$1" base
  [[ -f "$dir/PKGBUILD" ]] || { skip "no PKGBUILD" "$dir"; return 0; }
  base="$(pkgbase_of "$dir")"
  [[ -n "$base" ]] || { skip "unreadable PKGBUILD" "$dir/PKGBUILD"; return 0; }
  [[ "$base" != */* ]] || { skip "invalid pkgbase '$base'" "$dir/PKGBUILD"; return 0; }
  if [[ -n "${OWNER[$base]:-}" ]]; then
    # Same directory listed twice: harmless. A pkgbase listed by two
    # *different* sources stays fatal: silently picking one would hide a
    # real configuration mistake.
    [[ "${OWNER[$base]}" == "$dir" ]] && return 0
    die "pkgbase '$base' listed twice: ${OWNER[$base]} and $dir"
  fi
  OWNER[$base]="$dir"
  log "included: $base ($dir)"
}

register_url() {
  local url="$1" tmp base dest
  tmp="$(mktemp -d "$BUILD_DIR/.fetch.XXXXXX")"
  if [[ "$url" == *.git ]]; then
    log "clone: $url"
    # Bounded: a hung clone would otherwise occupy the runner until the
    # workflow timeout.
    timeout --kill-after=30 180 git clone --depth 1 --quiet "$url" "$tmp/src" || {
      skip "clone failed" "$url"
      rm -rf "$tmp"
      return 0
    }
    if [[ ! -f "$tmp/src/PKGBUILD" ]]; then
      skip "no PKGBUILD in repository" "$url"
      rm -rf "$tmp"
      return 0
    fi
    mv "$tmp/src/PKGBUILD" "$tmp/PKGBUILD"
    rm -rf "$tmp/src"
  else
    log "download: $url"
    curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors \
      --connect-timeout 10 --max-time 120 -o "$tmp/PKGBUILD" "$url" || {
      skip "download failed (404, renamed release, network)" "$url"
      rm -rf "$tmp"
      return 0
    }
  fi
  base="$(pkgbase_of "$tmp")"
  if [[ -z "$base" ]]; then
    skip "unreadable PKGBUILD" "$url"
    rm -rf "$tmp"
    return 0
  fi
  if [[ "$base" == */* ]]; then
    skip "invalid pkgbase '$base'" "$url"
    rm -rf "$tmp"
    return 0
  fi
  if [[ -n "${OWNER[$base]:-}" ]]; then
    die "pkgbase '$base' listed twice: ${OWNER[$base]} and $url"
  fi
  dest="$BUILD_DIR/$base"
  mkdir -p "$dest"
  mv "$tmp/PKGBUILD" "$dest/PKGBUILD"
  printf '%s\n' "$url" >"$dest/.origin"
  rm -rf "$tmp"
  OWNER[$base]="$dest"
  log "included: $base ($url)"
}

# Renders packages/<name>/PKGBUILD.in with the latest release of the GitHub
# repository declared in the sibling release.conf:
#   GITHUB_REPO=owner/repo
#   ASSET=name-{version}-linux.tar.gz
# The tag comes from the redirect of releases/latest/download/<CHECKSUMS>
# and the checksum from that file. Templates get @PKGVER@ (numeric version),
# @TAG@ (raw release tag, for source URLs) and @SHA256@. Tags such as
# v1.2.3 or Fractals-v9 are accepted. The generated file is a normal
# PKGBUILD: no network call during makepkg, and its content changes with the
# version, so the build cache is invalidated when upstream publishes a new
# release.
render_template() {
  local tpl="$1" dir name conf url tag_url tag asset sha sums version
  local GITHUB_REPO="" ASSET="" CHECKSUMS="SHA256SUMS"
  dir="$(dirname "$tpl")"
  name="$(basename "$dir")"
  conf="$dir/release.conf"

  if [[ ! -f "$conf" ]]; then
    skip "missing release.conf" "$tpl"
    return 0
  fi
  # shellcheck disable=SC1090  # package-provided file
  if ! source "$conf"; then
    skip "unreadable release.conf" "$conf"
    return 0
  fi
  if [[ ! "$GITHUB_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    skip "release.conf: invalid GITHUB_REPO '$GITHUB_REPO'" "$conf"
    return 0
  fi
  if [[ -z "$ASSET" ]]; then
    skip "release.conf: ASSET is empty" "$conf"
    return 0
  fi
  if [[ -z "$CHECKSUMS" ]]; then
    CHECKSUMS="SHA256SUMS"
  fi
  if [[ "$CHECKSUMS" == */* || "$CHECKSUMS" == *..* ]]; then
    skip "release.conf: invalid CHECKSUMS '$CHECKSUMS'" "$conf"
    return 0
  fi

  url="https://github.com/$GITHUB_REPO/releases/latest/download/$CHECKSUMS"
  # %{redirect_url} is the first Location header, i.e. the versioned URL
  # (.../releases/download/v1.2.3/SHA256SUMS), not the signed blob URL.
  tag_url="$(curl -fsSI --retry 3 --retry-delay 2 --retry-all-errors \
    --connect-timeout 10 --max-time 60 -o /dev/null -w '%{redirect_url}' \
    "$url")" || {
    skip "cannot resolve the latest release" "$GITHUB_REPO"
    return 0
  }
  tag="${tag_url##*/download/}"
  tag="${tag%%/*}"
  if [[ ! "$tag" =~ ^[A-Za-z0-9._+-]+$ ]]; then
    skip "unexpected release tag in '$tag_url'" "$GITHUB_REPO"
    return 0
  fi
  version="$tag"
  if [[ "$version" == [vV]* ]]; then
    version="${version:1}"
  elif [[ "$version" =~ ^[A-Za-z].*[vV]([0-9].*)$ ]]; then
    version="${BASH_REMATCH[1]}"
  fi
  if [[ ! "$version" =~ ^[0-9][A-Za-z0-9._+]*$ ]]; then
    skip "unexpected release tag in '$tag_url'" "$GITHUB_REPO"
    return 0
  fi

  sums="$(curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors \
    --connect-timeout 10 --max-time 60 "$url")" || {
    skip "cannot download $CHECKSUMS" "$url"
    return 0
  }
  asset="${ASSET//\{version\}/$version}"
  if [[ "$asset" == */* || "$asset" == *..* ]]; then
    skip "invalid ASSET '$asset'" "$conf"
    return 0
  fi
  sha="$(printf '%s\n' "$sums" |
    awk -v f="$asset" '$2 == f || $2 == "./" f { print $1 }')"
  if [[ ! "$sha" =~ ^[0-9a-f]{64}$ ]]; then
    skip "no $CHECKSUMS entry for $asset" "$GITHUB_REPO"
    return 0
  fi

  mkdir -p "$BUILD_DIR/generated/$name"
  sed -e "s/@PKGVER@/$version/g" -e "s/@TAG@/$tag/g" \
    -e "s/@SHA256@/$sha/g" "$tpl" \
    >"$BUILD_DIR/generated/$name/PKGBUILD"
  log "generated: $name $version ($asset)"
}

# 1. Templates -------------------------------------------------------------
for tpl in "$ROOT"/packages/*/PKGBUILD.in; do
  if [[ -f "$tpl" ]]; then
    render_template "$tpl"
  fi
done

# 2. Local folders ---------------------------------------------------------
for dir in "$ROOT"/packages/*/; do
  if [[ -f "$dir/PKGBUILD" ]]; then
    register_dir "${dir%/}"
  fi
done

# 3. Generated PKGBUILDs ---------------------------------------------------
for dir in "$BUILD_DIR"/generated/*/; do
  if [[ -d "$dir" ]]; then
    register_dir "${dir%/}"
  fi
done

# 4. Manifest --------------------------------------------------------------
if [[ -f "$MANIFEST" ]]; then
  log "manifest: $MANIFEST"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    if [[ -z "$line" ]]; then
      continue
    fi
    if [[ "$line" =~ ^https?:// ]]; then
      register_url "$line"
    else
      path="$line"
      if [[ "$path" != /* ]]; then
        path="$ROOT/$path"
      fi
      if [[ -d "$path" ]]; then
        register_dir "$path"
      elif [[ -f "$path" ]]; then
        register_dir "$(cd "$(dirname "$path")" && pwd)"
      else
        skip "entry not found" "$line"
      fi
    fi
  done <"$MANIFEST"
fi

# Result -------------------------------------------------------------------
: >"$CI_DIR/packages.tsv"
for base in "${!OWNER[@]}"; do
  printf '%s\t%s\n' "$base" "${OWNER[$base]}" >>"$CI_DIR/packages.tsv"
done
sort -t $'\t' -k1,1 -o "$CI_DIR/packages.tsv" "$CI_DIR/packages.tsv"
set_output count "${#OWNER[@]}"

if [[ "${#OWNER[@]}" -eq 0 ]]; then
  if [[ -s "$CI_DIR/skipped.tsv" ]]; then
    warn "no usable PKGBUILD: $(wc -l <"$CI_DIR/skipped.tsv") entry/entries skipped"
  else
    warn "no PKGBUILD found: add packages/<name>/PKGBUILD or a URL in packages.txt"
  fi
  exit 0
fi

log "${#OWNER[@]} package(s) to build:"
sed 's/^/    /' "$CI_DIR/packages.tsv"
if [[ -s "$CI_DIR/skipped.tsv" ]]; then
  warn "$(wc -l <"$CI_DIR/skipped.tsv") entry/entries skipped — see .ci/skipped.tsv"
fi

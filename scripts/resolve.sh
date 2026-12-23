#!/bin/bash
# apt as the resolver. One container runs MODE=update, then the other modes chain
# off it and reuse its package cache.
#
# Env: ARCH  MODE=update|base|app|directory
#   update:     SOURCES (deb822, pointing at /mirror), MIRRORS ("id<TAB>url" lines), KEYS (names of the extra keys)
#   base:       PATTERN (apt pattern naming the Base system), SPECS (name=version pins)
#   app:        SPECS (one package per line), /base-status, MARK (write extended_states)
#   directory:  SPECS
# Writes /out/plan.tsv: name, version, arch, url, sha256, filename. app also
# writes /out/early: the packages that have to be in place before any preinst.
set -euo pipefail
set -f
export LC_ALL=C
D=/apt
mkdir -p $D/lists/partial $D/cache/archives/partial $D/sources.d $D/prefs.d /out

STATUS=$D/status
if [ "$MODE" = app ]; then STATUS=/base-status; fi
OPTS=(-o Dir::State=$D -o Dir::State::status=$STATUS -o Dir::State::lists=$D/lists -o Dir::Cache=$D/cache
  -o Dir::Cache::srcpkgcache=srcpkgcache.bin
  -o Dir::State::extended_states=$D/extended_states
  -o Dir::Etc::sourcelist=$D/sources.list -o Dir::Etc::sourceparts=$D/sources.d
  -o Dir::Etc::preferences=/dev/null -o Dir::Etc::preferencesparts=$D/prefs.d
  -o APT::Architecture=$ARCH -o APT::Architectures::=$ARCH -o APT::Install-Recommends=false
  -o Acquire::Languages=none -o APT::Sandbox::User=root -o Debug::NoLocking=true -o Acquire::ForceHash=sha256)

if [ "$MODE" = update ]; then
  # apt drops its cache if a source file looks newer than it, so no later step
  # writes these. /dev/null as the main source list would look new in every step.
  # apt's own error for a missing key file doesn't say what to change.
  for path in $(sed -n 's/^Signed-By: //p' <<< "$SOURCES"); do
    if [[ $path == /* && ! -e $path ]]; then
      echo "Signed-By names $path, which is not there. An extra key is matched to such a path by its file name without the extension; the extra keys given are: ${KEYS:-none}" >&2
      exit 1
    fi
  done
  printf '%s' "$SOURCES" > $D/sources.d/dagger.sources
  : > $D/sources.list
  : > $D/status
  printf '%s\n' "$MIRRORS" > $D/mirrors.tsv
  apt-get "${OPTS[@]}" -o APT::Update::Error-Mode=any update > /out/update.log 2>&1 || { cat /out/update.log >&2; exit 1; }
  exit 0
fi

declare -A mirror
while IFS=$'\t' read -r id url; do mirror[$id]=$url; done < $D/mirrors.tsv

install=(install -y -qq --no-install-recommends --print-uris)
if [ "$MODE" = app ]; then install+=(--no-remove); fi

# The packages apt would install for the given specs, as /out/plan.tsv.
solve() {
  local uri file size hash name rest version arch path
  if ! apt-get "${OPTS[@]}" "${install[@]}" -- "$@" > /out/uris 2> /out/err; then
    cat /out/err >&2
    if grep -q 'Packages need to be removed but remove is disabled' /out/err; then
      # The default solver does not say which packages are in the way. 3.0 does.
      apt-get "${OPTS[@]}" --solver 3.0 "${install[@]}" -- "$@" > /dev/null 2> /out/why || true
      cat /out/why >&2
    fi
    exit 100
  fi
  : > /out/plan.tsv
  while read -r uri file size hash; do
    uri=${uri#\'} uri=${uri%\'}
    name=${file%%_*} rest=${file#*_}
    version=${rest%_*} arch=${rest##*_}
    arch=${arch%.deb}
    printf -v version '%b' "${version//%/\\x}"
    if [[ $hash != SHA256:* ]]; then echo "no SHA256 for $file" >&2; exit 1; fi
    if [[ $uri == file:/mirror/* ]]; then
      path=${uri#file:/mirror/}
      uri=${mirror[${path%%/*}]}/${path#*/}
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$version" "$arch" "$uri" "${hash#SHA256:}" "$file" >> /out/plan.tsv
  done < <(grep "^'" /out/uris)
}

# The Packages stanzas of the planned packages, as apt sees them. A version that
# several repositories offer has several stanzas, so the hash picks one.
stanzas() {
  local specs=() shas="" name version arch url sha file
  while IFS=$'\t' read -r name version arch url sha file; do
    specs+=("$name=$version")
    shas+=" $sha"
  done < /out/plan.tsv
  apt-cache "${OPTS[@]}" show "${specs[@]}" > /out/show
  awk -v shas="$shas" '
    BEGIN { RS = ""; FS = "\n"; ORS = "\n\n"; n = split(shas, w, " "); for (i = 1; i <= n; i++) need[w[i]] = 1 }
    { sha = ""; for (i = 1; i <= NF; i++) if (index($i, "SHA256: ") == 1) sha = substr($i, 9)
      if ((sha in need) && !(sha in seen)) { seen[sha] = 1; print } }' /out/show
}

specs=()
if [ -n "${SPECS:-}" ]; then mapfile -t specs <<< "$SPECS"; fi

case $MODE in
  base)
    want=("$PATTERN")
    declare -A pinned
    # A pin applies to Base when Base has that package. Applying it can change what
    # else Base needs, so solve again until no further pin applies.
    while :; do
      solve "${want[@]}"
      declare -A planned=()
      while IFS=$'\t' read -r name _; do planned[$name]=1; done < /out/plan.tsv
      added=0
      for spec in "${specs[@]}"; do
        name=${spec%%=*} name=${name%%:*}
        if [ -n "${planned[$name]:-}" ] && [ -z "${pinned[$spec]:-}" ]; then
          want+=("$spec") pinned[$spec]=1 added=1
        fi
      done
      [ $added = 1 ] || break
    done
    # What dpkg's status would say once Base is installed, for the next step.
    stanzas | awk '/^(Filename|Size|MD5sum|SHA1|SHA256|SHA512): / { next }
      { print }
      /^Package: / { print "Status: install ok installed" }' > /out/synth-status
    ;;
  app)
    solve "${specs[@]}"
    awk '/^Package: / { print $2 }' /base-status > /out/base-names
    changed=$(cut -f1 /out/plan.tsv | grep -x -F -f /out/base-names || true)
    if [ -n "$changed" ]; then
      echo "the requested packages need other versions of these Base packages: ${changed//$'\n'/ }" >&2
      echo "pin them in packages (name=version)" >&2
      exit 100
    fi
    # dpkg configures what a package Pre-Depends on, and all that needs, before the
    # package's preinst runs. Only planned packages matter: Base is installed.
    : > /out/early
    if [ -s /out/plan.tsv ]; then
      stanzas | awk '
        function bare(s) { sub(/^[ \t]+/, "", s); sub(/[ \t(:].*/, "", s); return s }
        # Queue the planned packages that satisfy each clause of a dependency field:
        # those of the first alternative that a planned package is or provides.
        function need(field,    clause, alternative, provider, i, j, k, n, m, name) {
          n = split(field, clause, ",")
          for (i = 1; i <= n; i++) {
            m = split(clause[i], alternative, "|")
            for (j = 1; j <= m; j++) {
              name = bare(alternative[j])
              if (name in by) {
                for (k = split(by[name], provider, " "); k; k--)
                  if (!(provider[k] in early)) { early[provider[k]] = 1; queue[++last] = provider[k] }
                break
              }
            }
          }
        }
        BEGIN { RS = ""; FS = "\n" }
        {
          name = before = after = provides = ""
          for (i = 1; i <= NF; i++) {
            if (index($i, "Package: ") == 1) name = substr($i, 10)
            if (index($i, "Pre-Depends: ") == 1) before = substr($i, 14)
            if (index($i, "Depends: ") == 1) after = substr($i, 10)
            if (index($i, "Provides: ") == 1) provides = substr($i, 11)
          }
          by[name] = by[name] " " name
          n = split(provides, virtual, ",")
          for (i = 1; i <= n; i++) by[bare(virtual[i])] = by[bare(virtual[i])] " " name
          if (before != "") pre[name] = before
          dep[name] = after
        }
        END {
          for (name in pre) need(pre[name])
          for (i = 1; i <= last; i++) { need(pre[queue[i]]); need(dep[queue[i]]) }
          for (name in early) print name
        }' > /out/early
    fi
    if [ -n "${MARK:-}" ]; then
      # A planned package was installed by request if it is named in SPECS, or
      # if it provides a requested virtual package. Base packages have no entry.
      : > /out/extended_states
      if [ -s /out/plan.tsv ]; then
        asked=""
        for spec in "${specs[@]}"; do
          name=${spec%%=*} name=${name%%/*}
          asked+=" ${name%%:*}"
        done
        stanzas | awk -v asked="$asked" -v arch="$ARCH" '
          BEGIN { RS = ""; FS = "\n"; n = split(asked, w, " "); for (i = 1; i <= n; i++) want[w[i]] = 1 }
          { name[NR] = ""; provides[NR] = ""
            for (i = 1; i <= NF; i++) {
              if (index($i, "Package: ") == 1) name[NR] = substr($i, 10)
              if (index($i, "Provides: ") == 1) provides[NR] = substr($i, 11) }
            installed[name[NR]] = 1 }
          END {
            for (r = 1; r <= NR; r++) {
              manual = (name[r] in want)
              n = split(provides[r], p, ",")
              for (i = 1; i <= n; i++) {
                sub(/^ +/, "", p[i]); sub(/[ (:].*/, "", p[i])
                if ((p[i] in want) && !(p[i] in installed)) manual = 1 }
              if (!manual) printf "Package: %s\nArchitecture: %s\nAuto-Installed: 1\n\n", name[r], arch } }' > /out/extended_states
      fi
    fi
    ;;
  directory)
    solve "${specs[@]}"
    ;;
esac

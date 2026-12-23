#!/bin/bash
# Runs inside the merged root, on the target platform (passed as `bash -c`, so
# nothing is mounted for it). It runs the preinsts of ORDER. With MODE=preinst it
# stops there: the packages' files are merged afterwards. Otherwise it finishes
# the dpkg database for the newly merged packages, runs `dpkg --configure -a`,
# and writes the apt configuration when there is one. Either way it then fixes
# modification times.
#
# Env: ARCH  ORDER (packages in apt's installation order)
# Optional: MODE, APT_SOURCES, APT_EXTRA_SOURCES, APT_STATES (file contents), APT_KEYS (paths)
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive
FIXED=1700000000
start=$EPOCHREALTIME
# Logs go to tmpfs, so they are never part of the result.
L=$(mktemp -d -p /dev/shm)
fail() {
  local f
  for f in "$@"; do echo "--- ${f##*/}" >&2; tail -n 60 "$f" >&2; done
  exit 1
}

# Every step that runs maintainer scripts ends with this.
finish() {
  local today f
  rm -f /usr/sbin/policy-rc.d /var/log/dpkg.log /var/log/alternatives.log /var/cache/ldconfig/aux-cache

  # pwconv and useradd record the day they ran in /etc/shadow.
  today=$(($(date +%s) / 86400))
  for f in /etc/shadow /etc/shadow-; do
    [ -f "$f" ] || continue
    awk -F: -v OFS=: -v today="$today" -v fixed=$((FIXED / 86400)) '$3 == today || $3 == today - 1 { $3 = fixed } { print }' "$f" > "$L/shadow"
    if ! cmp -s "$L/shadow" "$f"; then cat "$L/shadow" > "$f"; fi
  done

  # systemd's postinst picks a random id. An image that many machines boot ships
  # the file empty, and each gets its own.
  [ ! -s /etc/machine-id ] || : > /etc/machine-id

  # Every directory, and every file this step wrote, gets one fixed time, so that
  # two builds of the same packages give the same root. Whole-second writers
  # (utime) can stamp a new file just before $start, so cut a second earlier.
  # The mounts are Dagger's own.
  find / -xdev \( -path /proc -o -path /sys -o -path /dev -o -path /.init -o -path /.init-session \
    -o -path /etc/hosts -o -path /etc/resolv.conf \) -prune -o \
    \( -type d -o -newermt "@$((${start%.*} - 1))" \) -print0 | xargs -0 -r touch -h -m -d "@$FIXED"
}

cd /var/lib/dpkg
shopt -s nullglob
new=()
if [ -d fragments ]; then
  mapfile -t new < <(cd fragments && printf '%s\n' * | LC_ALL=C sort)
fi
if [ ${#new[@]} = 1 ] && [ -z "${new[0]}" ]; then new=(); fi
cd /

# No maintainer script may start a service.
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
chmod 755 /usr/sbin/policy-rc.d

declare -A fresh
for n in "${new[@]}"; do fresh[$n]=1; done
for package in $ORDER; do
  for script in /var/lib/dpkg/info/$package.preinst /var/lib/dpkg/info/$package:*.preinst; do
    [ -f "$script" ] || continue
    n=${script##*/}
    n=${n%.preinst}
    [ -n "${fresh[$n]:-}" ] || continue
    mkdir -p /var/lib/dpkg/tmp.ci
    cp "/var/lib/dpkg/controls/$n" /var/lib/dpkg/tmp.ci/control
    architecture=$(sed -n 's/^Architecture: *//p' /var/lib/dpkg/tmp.ci/control)
    DPKG_MAINTSCRIPT_NAME=preinst DPKG_MAINTSCRIPT_PACKAGE=$package DPKG_MAINTSCRIPT_PACKAGE_REFCOUNT=1 \
      DPKG_MAINTSCRIPT_ARCH=$architecture DPKG_ADMINDIR=/var/lib/dpkg DPKG_ROOT= PERL_DL_NONLAZY=1 \
      "$script" install > "$L/preinst-$package" 2>&1 || fail "$L/preinst-$package"
    rm -rf /var/lib/dpkg/tmp.ci
  done
done
if [ "${MODE:-}" = preinst ]; then
  finish
  exit 0
fi

cd /var/lib/dpkg
for n in "${new[@]}"; do cat "fragments/$n" >> status; echo >> status; done
rm -rf fragments controls

# Register trigger interests, as dpkg does when it unpacks.
for n in "${new[@]}"; do
  t=info/$n.triggers
  [ -f "$t" ] || continue
  while read -r directive arg _ || [ -n "$directive" ]; do
    case $directive in
      interest | interest-await | interest-noawait)
        suffix=""
        [ $directive = interest-noawait ] && suffix=/noawait
        if [[ $arg == /* ]]; then echo "$arg $n$suffix" >> triggers/File; else echo "$n$suffix" >> "triggers/$arg"; fi
        ;;
    esac
  done < "$t"
done
cd /

# A file trigger fires when dpkg unpacks a matching path. We unpacked outside
# dpkg, so match the new packages' file lists against the registered paths.
if [ -f /var/lib/dpkg/triggers/File ] && [ ${#new[@]} -gt 0 ]; then
  lists=()
  for n in "${new[@]}"; do lists+=("/var/lib/dpkg/info/$n.list"); done
  while read -r path _; do
    # grep reads a pattern, so escape what the path holds of one.
    pattern=$(sed 's/[.[*^$\]/\\&/g' <<< "$path")
    if grep -q -e "^${pattern}\(/\|\$\)" "${lists[@]}"; then dpkg-trigger --no-await "$path"; fi
  done < <(LC_ALL=C sort -u -k1,1 /var/lib/dpkg/triggers/File)
fi

if ! dpkg --configure -a > "$L/configure" 2>&1; then
  # On the first configure of a Base system, base-passwd and base-files have to
  # go first, before their dependencies can be satisfied.
  dpkg --force-depends --configure base-passwd base-files > "$L/first" 2>&1 || true
  dpkg --configure -a > "$L/again" 2>&1 || fail "$L/configure" "$L/first" "$L/again"
fi
dpkg --audit > "$L/audit" 2>&1 || true
[ ! -s "$L/audit" ] || fail "$L/audit" "$L/configure"

if [ -n "${APT_SOURCES:-}" ]; then
  mkdir -p /etc/apt/sources.list.d /var/lib/apt
  printf '%s' "$APT_SOURCES" > /etc/apt/sources.list.d/base.sources
  if [ -n "${APT_EXTRA_SOURCES:-}" ]; then printf '%s' "$APT_EXTRA_SOURCES" > /etc/apt/sources.list.d/extra.sources; fi
  if [ -n "${APT_STATES:-}" ]; then printf '%s' "$APT_STATES" > /var/lib/apt/extended_states; fi
  for key in ${APT_KEYS:-}; do touch -h -m -d "@$FIXED" "$key"; done
fi

finish

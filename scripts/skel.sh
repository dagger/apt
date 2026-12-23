#!/bin/bash
# The empty root that packages are merged onto: merged-/usr links and an empty
# dpkg database. Env: ARCH
set -euo pipefail
R=/out/skel
mkdir -p $R/usr/bin $R/usr/sbin $R/usr/lib
ln -s usr/bin $R/bin
ln -s usr/sbin $R/sbin
ln -s usr/lib $R/lib
# The architectures whose dynamic loader is in /lib64.
if [[ $ARCH == @(amd64|ppc64el|mips64el|loong64) ]]; then
  mkdir -p $R/usr/lib64
  ln -s usr/lib64 $R/lib64
fi
mkdir -p $R/var/lib/dpkg/{info,updates,triggers,parts,alternatives,fragments,controls}
: > $R/var/lib/dpkg/status
: > $R/var/lib/dpkg/available
echo 1 > $R/var/lib/dpkg/info/format
find $R -exec touch -h -m -d @1700000000 {} +

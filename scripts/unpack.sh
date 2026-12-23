#!/bin/bash
# Unpack one .deb (/in/pkg.deb) into /out/root: its files, its dpkg info files and .list, a copy of its control
# file and its dpkg status paragraph. No maintainer script runs here. data.tar and control.tar are each
# decompressed once. The /bin, /sbin and /lib* directories of the package move into /usr.
set -euo pipefail
t0=$EPOCHREALTIME
deb=/in/pkg.deb
R=/out/root
C=/ctl
mkdir -p "$R" "$C"
dpkg-deb -e "$deb" "$C/c"
dpkg-deb --fsys-tarfile "$deb" | tar -C "$R" -xpf - -v --quoting-style=literal > "$C/list"

# dpkg writes md5sums at unpack time for a package that has none. This is before
# /bin and friends move, so the paths are the package's own.
if [ ! -f "$C/c/md5sums" ]; then
  (cd "$R" && while IFS= read -r p; do
    p=${p#./}
    if [ -f "$p" ] && [ ! -L "$p" ] && ! grep -qxF "/$p" "$C/c/conffiles" 2>/dev/null; then md5sum "$p"; fi
  done < "$C/list") > "$C/c/md5sums"
  touch -d @1700000000 "$C/c/md5sums"
fi

# Directories whose entries this script changes. Only these can end up with a new time.
declare -A mod=(["$R"]=1 ["$R/usr"]=1)

# Where a link at $1 (path inside the root) with target read from $2 lands, with the merged-/usr aliases folded.
canon(){
  local link=$1 t
  t=$(readlink "$2"); [[ $t == /* ]] || t=${link%/*}/$t
  t=$(realpath -ms "$t")
  case $t in /bin/*|/sbin/*|/lib/*|/lib32/*|/lib64/*|/libx32/*|/libo32/*) t=/usr$t ;; esac
  echo "$t"
}
reloc=""
for d in bin sbin lib lib32 lib64 libx32 libo32; do
  src=$R/$d
  [ -d $src ] && [ ! -L $src ] || continue
  reloc="$reloc $d"
  # A link that only points at the /usr path it moves to would end up pointing at
  # itself, and replace the file it names.
  while IFS= read -r -d '' p; do
    p=${p#./}
    if [ "$(canon "/$d/$p" "$src/$p")" = "/usr/$d/$p" ]; then rm "$src/$p"; fi
  done < <(cd $src && find . -type l -print0)
  mkdir -p $R/usr
  if [ ! -e $R/usr/$d ]; then mv $src $R/usr/$d; continue; fi
  while IFS= read -r -d '' p; do
    p=${p#./}
    if [ ! -d "$R/usr/$d/$p" ]; then
      t="$R/usr/$d/$p"
      mkdir "$t"; chmod --reference="$src/$p" "$t"; touch -r "$src/$p" "$t"
      mod["${t%/*}"]=1
    fi
  done < <(cd $src && find . -mindepth 1 -type d -print0)
  while IFS= read -r -d '' p; do
    p=${p#./}; a=$src/$p; b=$R/usr/$d/$p
    mv -fT "$a" "$b"
    mod["${b%/*}"]=1
  done < <(cd $src && find . -mindepth 1 ! -type d -print0)
  rm -rf $src
done
# Unlike /lib and /lib64, these links are only there when a package fills the
# directory. Paths such as /lib/ld-linux.so.2 lead through them.
for d in lib32 libx32 libo32; do
  if [ -d $R/usr/$d ] && [ ! -e $R/$d ] && [ ! -L $R/$d ]; then
    ln -s usr/$d $R/$d
    touch -h -d @1700000000 $R/$d
    mod["$R"]=1
  fi
done

db=$R/var/lib/dpkg
mkdir -p $db/info $db/fragments $db/controls
conf=""
if [ -f "$C/c/conffiles" ]; then
  while read -r a b || [ -n "$a" ]; do
    case "$a" in
      /*)
        f=$R$a; [ -f "$f" ] || f=$R/usr$a
        [ -f "$f" ] || continue
        sum=$(md5sum < "$f"); conf+=" $a ${sum%% *}"$'\n' ;;
      remove-on-upgrade) conf+=" $b newconffile remove-on-upgrade"$'\n' ;;
    esac
  done < "$C/c/conffiles"
fi
# One pass over control: the three fields that name the package, and its status paragraph.
n=$(CONF="$conf" awk -v db="$db" '
  NF==0 {next}
  /^Package:/ {pkg=$2} /^Architecture:/ {arch=$2} /^Multi-Arch:/ {ma=$2}
  {body = body $0 "\n"; if (!done) {body = body "Status: install ok unpacked\n"; done=1}}
  END {n = pkg; if (ma == "same") n = pkg ":" arch
       f = db "/fragments/" n
       printf "%s", body > f
       if (ENVIRON["CONF"] != "") printf "Conffiles:\n%s", ENVIRON["CONF"] > f
       print n}' "$C/c/control")
# The .list dpkg records, and every directory the archive's members sit in. dpkg-deb stores symlinks last, so tar
# creates them after it has set their directory's time, and that directory ends up with the current time.
awk -v list="$db/info/$n.list" '
  {q = $0; isdir = sub("/$", "", q); l = q; if (l == ".") l = "/."; else sub("^[.]/", "/", l); print l > list
   d = q; if (!isdir && !sub("/[^/]*$", "", d)) next
   while (!(d in seen)) {seen[d] = 1; print d; if (!sub("/[^/]*$", "", d)) break}}' "$C/list" > "$C/dirs"
# A directory moved from /lib and friends into /usr is now at its /usr path.
while IFS= read -r d; do mod["$R/$d"]=1; if [ -n "$reloc" ]; then mod["$R/usr/${d#./}"]=1; fi; done < "$C/dirs"
for f in "$C"/c/*; do b=${f##*/}; [ "$b" = control ] && continue; cp -p "$f" "$db/info/$n.$b"; done
cp "$C/c/control" "$db/controls/$n"
# Everything tar extracted keeps its archive time. Whatever this script created or changed gets one fixed time.
for p in "$R/var" "$R/var/lib" "$db" "$db/info" "$db/fragments" "$db/controls" "$db/info/$n.list" "$db/controls/$n" "$db/fragments/$n"; do mod["$p"]=1; done
cands=()
for p in "${!mod[@]}"; do if [ -e "$p" ]; then cands+=("$p"); fi; done
find "${cands[@]}" -maxdepth 0 -newermt "@$(( ${t0%.*} - 1 ))" -exec touch -h -m -d @1700000000 {} +

#!/bin/bash
# Builds two small signed APT repositories under /srv, without by-hash and
# serving only Packages.gz: /srv/repo (dists/ layout) and /srv/flat (flat
# layout). apt wants Release to list the uncompressed index too, served or not.
set -euo pipefail
apt-get update -qq
apt-get install -y -qq --no-install-recommends apt-utils gpg gpg-agent python3 > /dev/null
export GNUPGHOME=/gnupg
mkdir -m 700 $GNUPGHOME /keys
gpg -q --batch --passphrase '' --quick-gen-key 'Dagger apt test <apt@example.invalid>' rsa3072 sign never
gpg -q --armor --export > /keys/thirdparty.asc
gpg -q --export > /keys/thirdparty.gpg

package() { # dir name version extra-control
  local root=/build/$2
  mkdir -p "$root/DEBIAN" "$root/usr/bin" "$1"
  printf 'Package: %s\nVersion: %s\nArchitecture: all\nMaintainer: Dagger <apt@example.invalid>\n%sDescription: test package\n' \
    "$2" "$3" "$4" > "$root/DEBIAN/control"
  printf '#!/bin/sh\necho %s %s\n' "$2" "$3" > "$root/usr/bin/$2"
  chmod 755 "$root/usr/bin/$2"
  dpkg-deb --root-owner-group --build "$root" "$1/${2}_${3//:/%3a}_all.deb" > /dev/null
}
sign() { # dir with a Release
  gpg -q --batch --clearsign -o "$1/InRelease" "$1/Release"
  rm "$1/Release"
}

cd /srv
mkdir -p repo && cd repo
# An epoch and a plus sign exercise the file name encoding, and jq comes from Debian.
package pool/main dagger-hello 1:1.0+test $'Depends: jq, dagger-libhello (= 1.0)\n'
package pool/main dagger-libhello 1.0 ''
package pool/main dagger-noawk 1.0 $'Conflicts: mawk\n'
# A link in /bin to another package's file in /usr/bin.
mkdir -p /build/dagger-usrlink/bin
ln -s /usr/bin/dagger-hello /build/dagger-usrlink/bin/dagger-hello
package pool/main dagger-usrlink 1.0 ''
# The same from a package without a /usr/bin of its own, whose /bin moves whole.
mkdir -p /build/dagger-zlink/DEBIAN /build/dagger-zlink/bin
ln -s /usr/bin/dagger-libhello /build/dagger-zlink/bin/dagger-libhello
printf 'Package: dagger-zlink\nVersion: 1.0\nArchitecture: all\nMaintainer: Dagger <apt@example.invalid>\nDescription: test package\n' \
  > /build/dagger-zlink/DEBIAN/control
dpkg-deb --root-owner-group --build /build/dagger-zlink pool/main/dagger-zlink_1.0_all.deb > /dev/null
# A file trigger on a path that a regular expression reads differently. dpkg only
# runs triggers of configured packages, so the watcher is part of Base.
mkdir -p /build/dagger-watcher/DEBIAN '/build/dagger-watched/usr/share/dagger[1]'
echo 'interest-noawait /usr/share/dagger[1]' > /build/dagger-watcher/DEBIAN/triggers
printf '#!/bin/sh\nif [ "$1" = triggered ]; then echo "$2" > /var/lib/dagger-triggered; fi\n' > /build/dagger-watcher/DEBIAN/postinst
chmod 755 /build/dagger-watcher/DEBIAN/postinst
package pool/main dagger-watcher 1.0 $'Essential: yes\n'
touch '/build/dagger-watched/usr/share/dagger[1]/file'
mkdir -p /build/dagger-watched/DEBIAN
printf '#!/bin/sh\necho "$DPKG_MAINTSCRIPT_ARCH" > /var/lib/dagger-preinst-arch\n' > /build/dagger-watched/DEBIAN/preinst
chmod 755 /build/dagger-watched/DEBIAN/preinst
package pool/main dagger-watched 1.0 ''
# A preinst that takes over a file of Base and one of another requested package,
# and clears a directory that its own package then fills. It only works when it
# runs before its package's files are there.
mkdir -p /build/dagger-takeover/DEBIAN /build/dagger-takeover/usr/bin /build/dagger-takeover/usr/share/dagger-takeover
touch /build/dagger-takeover/usr/share/dagger-takeover/file
cat > /build/dagger-takeover/DEBIAN/preinst <<'EOF'
#!/bin/sh
set -e
for f in hostname dagger-victim; do
  dpkg-divert --package dagger-takeover --add --rename --divert /usr/bin/$f.distrib /usr/bin/$f
done
rm -rf /usr/share/dagger-takeover
EOF
chmod 755 /build/dagger-takeover/DEBIAN/preinst
for f in hostname dagger-victim; do
  printf '#!/bin/sh\necho dagger-takeover 1.0\n' > /build/dagger-takeover/usr/bin/$f
  chmod 755 /build/dagger-takeover/usr/bin/$f
done
package pool/main dagger-takeover 1.0 ''
# A postinst that picks a machine id, as systemd's does.
mkdir -p /build/dagger-victim/DEBIAN
printf '#!/bin/sh\necho 0123456789abcdef0123456789abcdef > /etc/machine-id\n' > /build/dagger-victim/DEBIAN/postinst
chmod 755 /build/dagger-victim/DEBIAN/postinst
package pool/main dagger-victim 1.0 ''
# A preinst that runs programs of what it Pre-Depends on: a virtual package, and
# what its provider depends on. Both of those have preinsts too.
mkdir -p /build/dagger-helper/DEBIAN /build/dagger-helper-lib/DEBIAN /build/dagger-needy/DEBIAN
printf '#!/bin/sh\n:\n' > /build/dagger-helper/DEBIAN/preinst
printf '#!/bin/sh\n:\n' > /build/dagger-helper-lib/DEBIAN/preinst
printf '#!/bin/sh\ndagger-helper-lib > /dev/null && dagger-helper > /var/lib/dagger-needy\n' > /build/dagger-needy/DEBIAN/preinst
chmod 755 /build/dagger-helper*/DEBIAN/preinst /build/dagger-needy/DEBIAN/preinst
package pool/main dagger-helper 1.0 $'Depends: dagger-helper-lib\nProvides: dagger-helper-api\n'
package pool/main dagger-helper-lib 1.0 ''
package pool/main dagger-needy 1.0 $'Pre-Depends: dagger-helper-api\n'
mkdir -p dists/stable/main/binary-amd64
apt-ftparchive packages pool > dists/stable/main/binary-amd64/Packages
gzip -nk dists/stable/main/binary-amd64/Packages
apt-ftparchive -o APT::FTPArchive::Release::Codename=stable -o APT::FTPArchive::Release::Suite=stable \
  -o APT::FTPArchive::Release::Components=main -o APT::FTPArchive::Release::Architectures=amd64 \
  release dists/stable > /tmp/Release
rm dists/stable/main/binary-amd64/Packages
mv /tmp/Release dists/stable/Release
sign dists/stable

mkdir -p /srv/flat && cd /srv/flat
package . dagger-flat 2.0 ''
# For a URI with $(ARCH) in it.
ln -s . amd64
apt-ftparchive packages . > Packages
gzip -nk Packages
apt-ftparchive release . > /tmp/Release
rm Packages
mv /tmp/Release Release
sign .

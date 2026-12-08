#!/bin/sh
# Builds the Ubuntu/Debian package from a release bundle and the CLI.
#   build_deb.sh <flutter bundle dir> <realpm binary> <version> <out dir>
# Installs to /opt/rpm, with rpm-desktop and realpm on PATH, a start menu
# entry and hicolor icons.
set -eu
bundle=$1; cli=$2; version=$3; out=$4
here=$(cd "$(dirname "$0")" && pwd)
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

mkdir -p "$root/opt/rpm" "$root/usr/bin" "$root/usr/share/applications" "$root/DEBIAN"
cp -R "$bundle"/. "$root/opt/rpm/"
cp "$cli" "$root/opt/rpm/realpm"
chmod 755 "$root/opt/rpm/rpm-desktop" "$root/opt/rpm/realpm"
ln -s /opt/rpm/rpm-desktop "$root/usr/bin/rpm-desktop"
ln -s /opt/rpm/realpm "$root/usr/bin/realpm"
install -m 644 "$here/dev.rpm.rpm_desktop.desktop" "$root/usr/share/applications/"
for s in 16 32 48 64 128 256 512; do
  d="$root/usr/share/icons/hicolor/${s}x${s}/apps"
  mkdir -p "$d"
  install -m 644 "$here/icons/$s.png" "$d/dev.rpm.rpm_desktop.png"
done

size=$(du -sk "$root" | cut -f1)
cat > "$root/DEBIAN/control" <<CTRL
Package: realpm
Version: $version
Section: utils
Priority: optional
Architecture: amd64
Maintainer: RPM <noreply@rpm.invalid>
Installed-Size: $size
Depends: libgtk-3-0 | libgtk-3-0t64
Recommends: libsecret-tools
Description: RPM - Real Password Manager (desktop app and realpm CLI)
 Passwords are encrypted on this computer and each one is locked by a key
 that only your phone holds. Every unlock is approved on the phone.
CTRL
cat > "$root/DEBIAN/postinst" <<'POST'
#!/bin/sh
set -e
command -v update-desktop-database >/dev/null && update-desktop-database -q /usr/share/applications || true
command -v gtk-update-icon-cache >/dev/null && gtk-update-icon-cache -q -t /usr/share/icons/hicolor || true
POST
cp "$root/DEBIAN/postinst" "$root/DEBIAN/postrm"
chmod 755 "$root/DEBIAN/postinst" "$root/DEBIAN/postrm"

mkdir -p "$out"
dpkg-deb --root-owner-group --build "$root" "$out/realpm_${version}_amd64.deb"

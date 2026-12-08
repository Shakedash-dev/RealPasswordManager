#!/bin/sh
# Installs RPM for this user only, from the unpacked tar.gz (no sudo):
#   ./install.sh            install or update
#   ./install.sh --remove   uninstall (your RPM data in ~/.local/share/rpm stays)
# App in ~/.local/opt/rpm, commands in ~/.local/bin, start menu entry and
# icons in ~/.local/share.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
opt="$HOME/.local/opt/rpm"
bin="$HOME/.local/bin"
apps="$HOME/.local/share/applications"
icons="$HOME/.local/share/icons/hicolor"
desktop="$apps/dev.rpm.rpm_desktop.desktop"

if [ "${1:-}" = "--remove" ]; then
  rm -rf "$opt" "$desktop" "$bin/rpm-desktop" "$bin/realpm"
  rm -f "$icons"/*/apps/dev.rpm.rpm_desktop.png
  echo "Removed. Your data in ~/.local/share/rpm is untouched."
  exit 0
fi

rm -rf "$opt"
mkdir -p "$opt" "$bin" "$apps"
cp -R "$here/bundle"/. "$opt/"
cp "$here/realpm" "$opt/realpm"
chmod 755 "$opt/rpm-desktop" "$opt/realpm"
ln -sf "$opt/rpm-desktop" "$bin/rpm-desktop"
ln -sf "$opt/realpm" "$bin/realpm"
for s in 16 32 48 64 128 256 512; do
  mkdir -p "$icons/${s}x${s}/apps"
  cp "$here/icons/$s.png" "$icons/${s}x${s}/apps/dev.rpm.rpm_desktop.png"
done
# Absolute Exec: ~/.local/bin is not on PATH for every desktop session.
sed "s|^Exec=.*|Exec=$opt/rpm-desktop|" "$here/dev.rpm.rpm_desktop.desktop" > "$desktop"
command -v update-desktop-database >/dev/null && update-desktop-database -q "$apps" || true
command -v gtk-update-icon-cache >/dev/null && gtk-update-icon-cache -q -t "$icons" || true
echo "Installed. Open RPM from the app menu, or run: rpm-desktop"
case ":$PATH:" in *":$bin:"*) ;; *) echo "(Add $bin to PATH to use realpm in a terminal.)" ;; esac

#!/usr/bin/env bash
#
# uninstall.sh — revert what install.sh did:
#   * stop/disable/remove the cloudshell2-fan service
#   * restore the newest *.bak.<ts> of /boot/boot.ini and hktft-cs-ogst.dtbo
#
# Note: this does NOT remove i2c-tools / device-tree-compiler, and keeps
# /etc/cloudshell2-fan.conf (your settings). Reboot after running.
#
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "Please run as root:  sudo ./uninstall.sh"; exit 1; }

echo "[*] Removing cloudshell2-fan service ..."
systemctl disable --now cloudshell2-fan 2>/dev/null || true
rm -f /etc/systemd/system/cloudshell2-fan.service /usr/local/sbin/cloudshell2-fan-i2c
systemctl daemon-reload
echo "[ok] fan service removed (kept /etc/cloudshell2-fan.conf)"

for f in /boot/boot.ini /boot/dtb/hktft-cs-ogst.dtbo; do
  [ -f "$f" ] || continue
  b="$(ls -t "$f".bak.* 2>/dev/null | head -1 || true)"
  if [ -n "$b" ]; then
    cp -a "$b" "$f"
    echo "[ok] restored $f  <-  $b"
  else
    echo "[!] no backup found for $f (left unchanged)"
  fi
done

echo "[*] Done. Reboot to apply:  sudo reboot"

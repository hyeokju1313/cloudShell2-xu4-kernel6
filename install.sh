#!/usr/bin/env bash
#
# install.sh — Enable the ODROID CloudShell2 LCD + case fan on an
#              ODROID-XU4 running Armbian with a kernel-6.x ("current") image.
#
# Why this is needed (see README.md for the full story):
#   * Armbian's boot.ini forces  setenv cs2enable "false"  AFTER importing
#     armbianEnv.txt, so the CloudShell2 device-tree overlays never load.
#   * Armbian's stock hktft-cs-ogst overlay declares the LCD backlight
#     active-LOW; the real CloudShell2 backlight is active-HIGH -> screen
#     stays dark even though the panel is driven.
#   * The CloudShell2 CASE fan is an I2C device (addr 0x60), NOT the SoC
#     pwm-fan, so it needs i2c-tools + a small service.
#   (Optional: a marginal connection / s3c64xx DMA can need a lower SPI clock
#    or PIO — see SPI_HZ / TXBUFLEN below. Not required on a healthy connection.)
#
# What this script does (idempotent; every changed file is backed up *.bak.<ts>):
#   1. apt install i2c-tools device-tree-compiler
#   2. /boot/boot.ini        : cs2enable "false" -> "true"
#   3. hktft-cs-ogst.dtbo     : backlight active-low -> active-high  (the only required LCD fix)
#                               + optionally lower SPI clock / force PIO (SPI_HZ, TXBUFLEN)
#   4. install + enable the cloudshell2-fan systemd service (I2C 0x60)
#
# Verified on: Armbian 26.5.1, kernel 6.6.141-current-odroidxu4, XU4 + CloudShell2.
# (Controlled test: stock 40 MHz + DMA + the backlight fix is sufficient.)
#
# Usage:   sudo ./install.sh            (then reboot)
# Fallback (blank/unstable LCD on a good connection):
#          SPI_HZ=10000000 TXBUFLEN=32 sudo ./install.sh
#
set -euo pipefail

# ---- optional fallbacks (empty = keep stock) ----
# Controlled testing on a healthy connection showed the LCD works with the
# STOCK 40 MHz + DMA once the backlight polarity is fixed — so by default we do
# NOT touch the SPI clock or add txbuflen. Only set these if your LCD stays
# blank/unstable on a known-good connection (marginal cabling / DMA issues).
SPI_HZ="${SPI_HZ:-}"      # e.g. 10000000 to lower the LCD SPI clock (default: keep stock 40 MHz)
TXBUFLEN="${TXBUFLEN:-}"  # e.g. 32 to force PIO transfers (default: keep stock DMA)

c_red=$'\033[31m'; c_grn=$'\033[32m'; c_cyn=$'\033[36m'; c_yel=$'\033[33m'; c_off=$'\033[0m'
err(){  printf '%s[x]%s %s\n' "$c_red" "$c_off" "$*" >&2; }
ok(){   printf '%s[ok]%s %s\n' "$c_grn" "$c_off" "$*"; }
inf(){  printf '%s[*]%s %s\n'  "$c_cyn" "$c_off" "$*"; }
warn(){ printf '%s[!]%s %s\n'  "$c_yel" "$c_off" "$*"; }

[ "$(id -u)" -eq 0 ] || { err "Please run as root:  sudo ./install.sh"; exit 1; }

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TS="$(date +%Y%m%d-%H%M%S)"

. /etc/os-release 2>/dev/null || true
inf "Board kernel : $(uname -r)"
inf "Distribution : ${PRETTY_NAME:-unknown}"
case "$(uname -r)" in
  *odroidxu4*) ;;
  *) warn "This kernel does not look like an Armbian odroidxu4 build — continuing anyway." ;;
esac
echo

# ---------------------------------------------------------------- 1. packages
inf "Installing i2c-tools + device-tree-compiler ..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y  >/dev/null 2>&1 || warn "apt-get update reported warnings (continuing)"
apt-get install -y i2c-tools device-tree-compiler >/dev/null
ok "packages ready"

# ---------------------------------------------------- 2. boot.ini cs2enable
BOOTINI=/boot/boot.ini
if [ -f "$BOOTINI" ]; then
  if grep -q 'setenv cs2enable "true"' "$BOOTINI"; then
    ok "boot.ini: cs2enable already \"true\""
  elif grep -q 'setenv cs2enable' "$BOOTINI"; then
    cp -a "$BOOTINI" "$BOOTINI.bak.$TS"
    sed -i 's/setenv cs2enable "false"/setenv cs2enable "true"/' "$BOOTINI"
    if grep -q 'setenv cs2enable "true"' "$BOOTINI"; then
      ok "boot.ini: cs2enable -> \"true\"   (backup: $BOOTINI.bak.$TS)"
    else
      err "boot.ini: could not set cs2enable (check it manually)"
    fi
  else
    warn "boot.ini has no cs2enable line — your image differs; enable the CloudShell2 overlays manually"
  fi
else
  warn "$BOOTINI not found — skipping (non-standard boot setup)"
fi

# ----------------------------------------------------- 3. LCD overlay patch
DTBO=/boot/dtb/hktft-cs-ogst.dtbo
[ -f "$DTBO" ] || DTBO="$(ls /boot/dtb*/hktft-cs-ogst.dtbo 2>/dev/null | head -1 || true)"
if [ -n "${DTBO:-}" ] && [ -f "$DTBO" ]; then
  cp -a "$DTBO" "$DTBO.bak.$TS"
  TMP="$(mktemp -d)"
  dtc -I dtb -O dts "$DTBO" -o "$TMP/o.dts" 2>/dev/null

  # 3a. REQUIRED fix — backlight: led-gpios active-low (flag 0x01) -> active-high (0x00)
  sed -i -E 's/(led-gpios = <[^>]* )0x0?1>/\10x00>/' "$TMP/o.dts"
  # 3b. OPTIONAL — lower the SPI clock only if SPI_HZ is set (default: keep stock 40 MHz)
  if [ -n "$SPI_HZ" ]; then
    printf -v _HZ '0x%x' "$SPI_HZ"
    sed -i -E "s/(spi-max-frequency = <)0x[0-9a-fA-F]+(>)/\1${_HZ}\2/" "$TMP/o.dts"
  fi
  # 3c. OPTIONAL — force PIO via txbuflen only if TXBUFLEN is set (default: keep stock DMA)
  if [ -n "$TXBUFLEN" ]; then
    printf -v _TXB '0x%x' "$TXBUFLEN"
    if grep -q 'txbuflen' "$TMP/o.dts"; then
      sed -i -E "s/(txbuflen = <)0x[0-9a-fA-F]+(>)/\1${_TXB}\2/" "$TMP/o.dts"
    else
      sed -i -E "s/([[:space:]]*)(debug = <0x[0-9a-fA-F]+>;)/\1\2\n\1txbuflen = <${_TXB}>;/" "$TMP/o.dts"
    fi
  fi

  dtc -I dts -O dtb "$TMP/o.dts" -o "$DTBO" 2>/dev/null
  ok "patched $DTBO   (backup: $DTBO.bak.$TS)"
  dtc -I dtb -O dts "$DTBO" 2>/dev/null \
    | grep -E 'led-gpios|spi-max-frequency|txbuflen' | sed 's/^[[:space:]]*/      /'
  rm -rf "$TMP"
else
  warn "hktft-cs-ogst.dtbo not found — LCD overlay NOT patched."
  warn "  (Make sure you are on an Armbian odroidxu4 image that ships the CloudShell overlays.)"
fi

# --------------------------------------------------------- 4. case-fan service
inf "Installing CloudShell2 case-fan service (I2C 0x60) ..."
install -m 0755 "$REPO/fan/cloudshell2-fan-i2c" /usr/local/sbin/cloudshell2-fan-i2c
if [ -f /etc/cloudshell2-fan.conf ]; then
  ok "/etc/cloudshell2-fan.conf kept (already present)"
else
  install -m 0644 "$REPO/fan/cloudshell2-fan.conf" /etc/cloudshell2-fan.conf
  ok "/etc/cloudshell2-fan.conf created"
fi
install -m 0644 "$REPO/fan/cloudshell2-fan.service" /etc/systemd/system/cloudshell2-fan.service
systemctl daemon-reload
systemctl enable cloudshell2-fan >/dev/null 2>&1 || true
ok "cloudshell2-fan service installed and enabled (starts on boot)"

echo
ok "All done."
echo "    ${c_yel}Reboot to apply:${c_off}  sudo reboot"
echo
echo "    After reboot:"
echo "      * LCD  : the Linux console appears on the CloudShell2 screen"
echo "      * fan  : systemctl status cloudshell2-fan   /   journalctl -u cloudshell2-fan -f"
echo "      * tune : edit /etc/cloudshell2-fan.conf  then  systemctl restart cloudshell2-fan"

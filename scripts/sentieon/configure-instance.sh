#!/usr/bin/env bash
#
# Configure a Sentieon license server on a hardened RHEL 9 instance.
#
# Runs on the instance as root. rebuild.sh sends it through SSM
# (AWS-RunShellScript) with the variables below exported in front of it.
# Safe to run more than once.
#
# Required environment:
#   SENTIEON_URL        URL of the Sentieon release tarball
#   SENTIEON_VERSION    e.g. 202503.04 (tarball unpacks to sentieon-genomics-<version>)
#   LICENSE_B64         base64-encoded content of the .lic file
#   LICENSE_FILENAME    file name to write the license to, e.g. <name>.lic
#   LICENSE_PORT        port licsrvr listens on (from the license file), e.g. 8990
# Optional:
#   SENTIEON_SHA256     expected sha256 of the tarball
#   LICENSE_IP          private IP to ping after starting (default: this host's IP)
#   SKIP_LICENSE_START  1 = install and open the firewall, but don't start licsrvr
#                       (used by --rehearse, where the license IP doesn't match)

set -euo pipefail

#######################################################################
#   Settings
#######################################################################
: "${SENTIEON_URL:?}" "${SENTIEON_VERSION:?}"
: "${LICENSE_B64:?}" "${LICENSE_FILENAME:?}" "${LICENSE_PORT:?}"
SENTIEON_SHA256="${SENTIEON_SHA256:-}"
SKIP_LICENSE_START="${SKIP_LICENSE_START:-0}"

SENTIEON_ROOT=/opt/sentieon
SENTIEON_HOME="$SENTIEON_ROOT/sentieon-genomics-$SENTIEON_VERSION"
LICENSE_DIR="$SENTIEON_ROOT/license"
LICENSE_FILE="$LICENSE_DIR/$LICENSE_FILENAME"
LOG_DIR=/var/log/sentieon
UNIT=sentieon-licsrvr
UNIT_FILE=/etc/systemd/system/$UNIT.service

log() { echo "[configure] $*"; }
die() { echo "[configure] ERROR: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "must run as root"

WORK=$(mktemp -d /var/tmp/sentieon-setup.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

#######################################################################
#   1. Sentieon software
#######################################################################
if [ -x "$SENTIEON_HOME/bin/sentieon" ] && [ -x "$SENTIEON_HOME/libexec/licsrvr" ]; then
    log "Sentieon $SENTIEON_VERSION already installed in $SENTIEON_HOME"
else
    log "Downloading Sentieon $SENTIEON_VERSION"
    curl -fsSL "$SENTIEON_URL" -o "$WORK/sentieon.tar.gz"
    if [ -n "$SENTIEON_SHA256" ]; then
        echo "$SENTIEON_SHA256  $WORK/sentieon.tar.gz" | sha256sum -c - >/dev/null \
            || die "sha256 mismatch for $SENTIEON_URL"
        log "sha256 OK"
    fi
    mkdir -p "$SENTIEON_ROOT"
    tar -xzf "$WORK/sentieon.tar.gz" -C "$SENTIEON_ROOT"
    [ -x "$SENTIEON_HOME/libexec/licsrvr" ] \
        || die "expected $SENTIEON_HOME/libexec/licsrvr after unpacking; check SENTIEON_VERSION"
    log "Installed to $SENTIEON_HOME"
fi

#######################################################################
#   2. License file (passed in by rebuild.sh, never printed)
#######################################################################
mkdir -p "$LICENSE_DIR" "$LOG_DIR"
(
    umask 077
    printf '%s' "$LICENSE_B64" | base64 -d > "$LICENSE_FILE.new"
) || die "could not decode LICENSE_B64"
[ -s "$LICENSE_FILE.new" ] || die "license file is empty"
mv -f "$LICENSE_FILE.new" "$LICENSE_FILE"
chown root:root "$LICENSE_FILE"
chmod 600 "$LICENSE_FILE"
# Files created or unpacked here can carry the wrong SELinux label on the
# hardened image, which makes licsrvr fail with "Failed to stat ... Permission denied"
if command -v restorecon >/dev/null 2>&1; then
    restorecon -R "$SENTIEON_ROOT" "$LOG_DIR"
fi
log "License written to $LICENSE_FILE"

#######################################################################
#   3. systemd unit
#######################################################################
cat > "$UNIT_FILE.new" <<EOF
[Unit]
Description=Sentieon license server
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
ExecStart=$SENTIEON_HOME/libexec/licsrvr --start -l $LOG_DIR/licsrvr.log $LICENSE_FILE
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
mv -f "$UNIT_FILE.new" "$UNIT_FILE"
systemctl daemon-reload
systemctl enable "$UNIT" >/dev/null 2>&1
log "systemd unit $UNIT enabled"

#######################################################################
#   4. Host firewall (nftables)
#######################################################################
# The hardened image's inet filter input chain has policy drop and only
# accepts tcp/22, so remote clients time out unless the port is opened here.
RULE="tcp dport $LICENSE_PORT accept"

if systemctl is-active --quiet firewalld; then
    die "firewalld is active on this image; open $LICENSE_PORT/tcp with firewall-cmd and update this script"
fi
nft list chain inet filter input >/dev/null 2>&1 \
    || die "no 'inet filter input' nftables chain found; inspect 'nft list ruleset' and update this script"

# Live rule
if nft list chain inet filter input | grep -q "$RULE"; then
    log "nftables: live rule already present"
else
    nft add rule inet filter input $RULE
    log "nftables: live rule added"
fi

# Persistent rule, next to the SSH rule in the file loaded at boot
RULES_FILES=$(grep -rlE "tcp dport 22 accept" /etc/nftables/ /etc/sysconfig/nftables.conf 2>/dev/null || true)
[ -n "$RULES_FILES" ] || die "no nftables file with 'tcp dport 22 accept' found; inspect /etc/nftables/"
[ "$(echo "$RULES_FILES" | wc -l)" -eq 1 ] \
    || die "several nftables files contain the SSH rule, not sure which to edit: $(echo $RULES_FILES)"
RULES_FILE="$RULES_FILES"

if grep -q "$RULE" "$RULES_FILE"; then
    log "nftables: persistent rule already in $RULES_FILE"
else
    cp -p "$RULES_FILE" "$RULES_FILE.bak.$(date +%Y%m%d%H%M%S)"
    # insert after the first SSH rule, with the same indentation
    awk -v rule="$RULE" '
        { print }
        !done && /tcp dport 22 accept/ {
            match($0, /^[ \t]*/); print substr($0, 1, RLENGTH) rule; done = 1
        }' "$RULES_FILE" > "$RULES_FILE.new"
    nft -c -f "$RULES_FILE.new" || { rm -f "$RULES_FILE.new"; die "nft syntax check failed for edited $RULES_FILE"; }
    cat "$RULES_FILE.new" > "$RULES_FILE"   # keep owner, mode and SELinux label
    rm -f "$RULES_FILE.new"
    log "nftables: persistent rule added to $RULES_FILE (backup kept)"
fi
systemctl is-enabled --quiet nftables \
    || log "WARNING: nftables service is not enabled; the persistent rule won't load at boot"

#######################################################################
#   5. Start and check
#######################################################################
if [ "$SKIP_LICENSE_START" = "1" ]; then
    log "SKIP_LICENSE_START=1, not starting licsrvr"
    log "DONE"
    exit 0
fi

LICENSE_IP="${LICENSE_IP:-$(hostname -I | awk '{print $1}')}"
systemctl restart "$UNIT"
for _ in 1 2 3 4 5 6; do
    if "$SENTIEON_HOME/bin/sentieon" licclnt ping -s "$LICENSE_IP:$LICENSE_PORT"; then
        log "licclnt ping $LICENSE_IP:$LICENSE_PORT OK"
        log "DONE"
        exit 0
    fi
    sleep 5
done
tail -20 "$LOG_DIR/licsrvr.log" >&2 || true
die "licclnt ping $LICENSE_IP:$LICENSE_PORT failed"

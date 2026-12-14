#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 <your name or company>
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in
# all copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
#
# setup_unattended_security.sh
#
# Sets up nightly automatic security updates on Fedora 43 or later, using the
# dnf5 "automatic" plugin restricted to security advisories. Nothing reboots
# automatically.
#
# Usage:
#   ./setup_unattended_security.sh [-t HH:MM] [-m MAILTO] [-f]
#
#   -t HH:MM   Run the nightly update at this time (default: 06:00, plus up to
#              60 minutes of random delay).
#   -m MAILTO  Mail the update report to this address through the local "mail"
#              command (default: report goes to the journal and the MOTD).
#   -f         Run even if this host is not Fedora 43 or later.
#
# Safe to run more than once: it overwrites only the files it created.

set -euo pipefail

RUN_TIME=""
MAILTO=""
FORCE=0
MIN_VERSION=43

CONF_DIR="/etc/dnf/automatic.conf.d"
CONF_FILE="${CONF_DIR}/50-security-only.conf"
TIMER_UNIT="dnf5-automatic.timer"
TIMER_DIR="/etc/systemd/system/${TIMER_UNIT}.d"
TIMER_OVERRIDE="${TIMER_DIR}/override.conf"

usage() {
    # Inline text, not read from $0, so it also works with "curl ... | bash".
    cat <<'EOF'
Usage: setup_unattended_security.sh [-t HH:MM] [-m MAILTO] [-f]

  -t HH:MM   Run the nightly update at this time (default: 06:00, plus up to
             60 minutes of random delay).
  -m MAILTO  Mail the update report to this address through the local "mail"
             command (default: report goes to the journal and the MOTD).
  -f         Run even if this host is not Fedora 43 or later.
EOF
    exit "${1:-0}"
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

while getopts ":t:m:fh" opt; do
    case "$opt" in
        t) RUN_TIME="$OPTARG" ;;
        m) MAILTO="$OPTARG" ;;
        f) FORCE=1 ;;
        h) usage 0 ;;
        :) die "option -$OPTARG needs a value" ;;
        *) usage 1 ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "run this as root"

if [ -n "$RUN_TIME" ] && ! [[ "$RUN_TIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
    die "-t must be HH:MM in 24-hour format, got '$RUN_TIME'"
fi

if [ -n "$MAILTO" ] && ! [[ "$MAILTO" =~ ^[A-Za-z0-9._%+@-]+$ ]]; then
    die "-m contains unexpected characters: '$MAILTO'"
fi

# Atomic variants (Silverblue, CoreOS, IoT) update through rpm-ostree, and the
# timer refuses to run there, so this setup would silently do nothing.
if [ -e /run/ostree-booted ]; then
    die "this is an ostree-based system; dnf automatic does not apply here"
fi

OS_ID=""
OS_VERSION=""
if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    OS_ID="$(. /etc/os-release && echo "${ID:-}")"
    # shellcheck disable=SC1091
    OS_VERSION="$(. /etc/os-release && echo "${VERSION_ID:-}")"
fi

if [ "$FORCE" -ne 1 ]; then
    [ "$OS_ID" = "fedora" ] || die "this host is not Fedora (ID='${OS_ID}'). Use -f to run anyway."
    [[ "$OS_VERSION" =~ ^[0-9]+$ ]] || die "cannot read the Fedora version ('${OS_VERSION}'). Use -f to run anyway."
    [ "$OS_VERSION" -ge "$MIN_VERSION" ] || die "Fedora ${OS_VERSION} is older than ${MIN_VERSION}. Use -f to run anyway."
fi

command -v dnf5 >/dev/null 2>&1 || die "dnf5 not found"

echo "==> Installing dnf5-plugin-automatic"
dnf5 install -y -q dnf5-plugin-automatic

if [ -n "$MAILTO" ]; then
    EMIT_VIA="stdio,command_email"
    if ! command -v mail >/dev/null 2>&1; then
        echo "WARNING: no 'mail' command found; reports to ${MAILTO} will fail" >&2
        echo "         until you install one (for example: dnf install s-nail)" >&2
        echo "         and a working local mail relay." >&2
    fi
else
    EMIT_VIA="stdio,motd"
fi

echo "==> Writing ${CONF_FILE}"
mkdir -p "$CONF_DIR"
cat > "$CONF_FILE" <<EOF
# Managed by setup_unattended_security.sh
# Drop-in: overrides /etc/dnf/automatic.conf and the shipped defaults.
[commands]
upgrade_type = security
download_updates = yes
apply_updates = yes
reboot = never

[emitters]
emit_via = ${EMIT_VIA}
emit_no_updates = no
EOF

if [ -n "$MAILTO" ]; then
    cat >> "$CONF_FILE" <<EOF

[command_email]
email_from = root
email_to = ${MAILTO}
EOF
fi

if [ -n "$RUN_TIME" ]; then
    echo "==> Scheduling the nightly update at ${RUN_TIME}"
    mkdir -p "$TIMER_DIR"
    cat > "$TIMER_OVERRIDE" <<EOF
# Managed by setup_unattended_security.sh
[Timer]
OnCalendar=
OnCalendar=*-*-* ${RUN_TIME}
RandomizedDelaySec=15m
EOF
fi

echo "==> Enabling ${TIMER_UNIT}"
systemctl daemon-reload
systemctl enable --now "$TIMER_UNIT" >/dev/null
systemctl restart "$TIMER_UNIT"

echo "==> Pending security updates right now"
# check-upgrade exits 100 when updates are available and 0 when there are none.
set +e
dnf5 -q check-upgrade --security
RC=$?
set -e
case "$RC" in
    0) echo "None." ;;
    100) echo "(the packages above will be installed on the next run)" ;;
    *) die "dnf5 check-upgrade failed with exit code ${RC}" ;;
esac

echo
echo "==> Done. Next scheduled run:"
systemctl list-timers "$TIMER_UNIT" --no-pager || true
echo
echo "Logs: journalctl -u dnf5-automatic.service"
echo "Reminder: only packages with a security advisory are updated, so"
echo "third-party repos without advisory data are skipped. Kernel and library"
echo "fixes need a reboot or service restart to take effect."

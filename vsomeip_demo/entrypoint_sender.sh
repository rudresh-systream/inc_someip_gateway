#!/bin/bash
# =============================================================================
# entrypoint_sender.sh — Docker entrypoint for vsomeip_sender container
# =============================================================================
# This script runs INSIDE the sender container at startup.
#
# Responsibilities:
#   1. Validate that SENDER_IP env var is set
#   2. Substitute the __SENDER_IP__ placeholder in the vsomeip JSON config
#      (vsomeip's "unicast" field MUST be the real host IP — not 127.0.0.1
#       or a Docker bridge IP — so SD multicast is sent on the right interface)
#   3. Set VSOMEIP_CONFIGURATION env var so vsomeip::runtime finds the config
#   4. Exec the vsomeip_sender binary
# =============================================================================
set -e   # exit immediately on any command error
set -u   # treat unset variables as errors

TEMPLATE="/etc/vsomeip/vsomeip_sender.json.tmpl"    # template installed by Dockerfile
CONFIG="/etc/vsomeip/vsomeip_sender.json"            # final config written here

# ---------------------------------------------------------------------------
# Validate required env var
# ---------------------------------------------------------------------------
if [ -z "${SENDER_IP:-}" ]; then
    echo "[SENDER ENTRYPOINT] ERROR: SENDER_IP environment variable is not set."
    echo "  Pass it with:  docker run -e SENDER_IP=<vm_eth_ip> ..."
    exit 1
fi

echo "[SENDER ENTRYPOINT] Configuring vsomeip with unicast=${SENDER_IP}"

# ---------------------------------------------------------------------------
# Generate vsomeip config from template
# ---------------------------------------------------------------------------
# sed replaces the literal string __SENDER_IP__ with the actual IP address.
# The result is written to /etc/vsomeip/vsomeip_sender.json which vsomeip reads.
sed "s/__SENDER_IP__/${SENDER_IP}/g" "${TEMPLATE}" > "${CONFIG}"

echo "[SENDER ENTRYPOINT] Generated vsomeip config at ${CONFIG}"
cat "${CONFIG}"  # print to container log for debugging

# ---------------------------------------------------------------------------
# Point vsomeip runtime to our generated config
# ---------------------------------------------------------------------------
# VSOMEIP_CONFIGURATION is the standard env var that vsomeip::runtime::get()
# uses to locate the JSON config file when init() is called.
export VSOMEIP_CONFIGURATION="${CONFIG}"

# ---------------------------------------------------------------------------
# Start the sender — exec replaces the shell process so signals (SIGTERM from
# `docker stop`) are delivered directly to vsomeip_sender, not to bash.
# ---------------------------------------------------------------------------
echo "[SENDER ENTRYPOINT] Starting vsomeip_sender on IP ${SENDER_IP} ..."
exec /usr/local/bin/vsomeip_sender "$@"

#!/bin/bash
# =============================================================================
# entrypoint_receiver.sh — Docker entrypoint for vsomeip_receiver container
# =============================================================================
# Runs INSIDE the receiver container on the Jetson Nano at startup.
#
# Responsibilities:
#   1. Validate RECEIVER_IP env var
#   2. Fill vsomeip JSON config with the real Jetson Ethernet IP
#   3. Set VSOMEIP_CONFIGURATION and exec the receiver binary
# =============================================================================
set -e
set -u

TEMPLATE="/etc/vsomeip/vsomeip_receiver.json.tmpl"
CONFIG="/etc/vsomeip/vsomeip_receiver.json"

# ---------------------------------------------------------------------------
# Validate required env var
# ---------------------------------------------------------------------------
if [ -z "${RECEIVER_IP:-}" ]; then
    echo "[RECEIVER ENTRYPOINT] ERROR: RECEIVER_IP environment variable is not set."
    echo "  Pass it with:  docker run -e RECEIVER_IP=<jetson_eth_ip> ..."
    exit 1
fi

echo "[RECEIVER ENTRYPOINT] Configuring vsomeip with unicast=${RECEIVER_IP}"

# ---------------------------------------------------------------------------
# Generate vsomeip config
# ---------------------------------------------------------------------------
sed "s/__RECEIVER_IP__/${RECEIVER_IP}/g" "${TEMPLATE}" > "${CONFIG}"

echo "[RECEIVER ENTRYPOINT] Generated vsomeip config at ${CONFIG}"
cat "${CONFIG}"

export VSOMEIP_CONFIGURATION="${CONFIG}"

echo "[RECEIVER ENTRYPOINT] Starting vsomeip_receiver on IP ${RECEIVER_IP} ..."
exec /usr/local/bin/vsomeip_receiver "$@"

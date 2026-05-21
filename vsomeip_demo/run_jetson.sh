#!/bin/bash
# =============================================================================
# run_jetson.sh — One-shot script for Jetson Nano (aarch64, kernel 4.9.337-tegra)
# =============================================================================
# Systream Tech India Pvt. Ltd.
#
# PRE-REQUISITES (done on VM first):
#   1. Run ./run_vm.sh on the VM — it builds the image and saves it as .tar.gz
#   2. Copy files to Jetson:
#        scp vsomeip_receiver_arm64.tar.gz systream@<JETSON_IP>:~/
#        scp run_jetson.sh                 systream@<JETSON_IP>:~/
#
# USAGE ON JETSON:
#   SENDER_IP=192.168.1.100 RECEIVER_IP=192.168.1.200 ./run_jetson.sh
#
# WHAT THIS SCRIPT DOES:
#   1. Checks Docker installation (JetPack usually ships Docker)
#   2. Loads the arm64 Docker image from vsomeip_receiver_arm64.tar.gz
#       → Load is skipped if image already in Docker daemon (idempotent)
#   3. Sets up multicast route for SOME/IP Service Discovery
#   4. Starts the receiver container (blocking — Ctrl-C to stop)
#       → Uses --network host so SD multicast works on the physical Ethernet
#       → RECEIVER_IP is injected into vsomeip config inside the container
# =============================================================================

set -e

# ---------------------------------------------------------------------------
# Configuration — edit or pass as env vars
# ---------------------------------------------------------------------------
RECEIVER_IP="${RECEIVER_IP:-192.168.1.200}"   # THIS Jetson's Ethernet IP
SENDER_IP="${SENDER_IP:-192.168.1.100}"       # VM's Ethernet IP (for multicast route)

RECEIVER_IMAGE="systream-vsomeip-receiver:arm64"
RECEIVER_TAR="vsomeip_receiver_arm64.tar.gz"
RECEIVER_CONTAINER="vsomeip_receiver_demo"

# Script directory — where run_jetson.sh lives (same place tar.gz should be)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------------------
# Colour helpers
# ---------------------------------------------------------------------------
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${GREEN}[JETSON]${NC} $*"; }
warn()  { echo -e "${YELLOW}[JETSON]${NC} $*"; }
step()  { echo -e "${CYAN}[JETSON] ===== $* =====${NC}"; }
error() { echo -e "\033[0;31m[JETSON] ERROR:${NC} $*"; exit 1; }

get_docker_cmd() {
    if docker info &>/dev/null 2>&1; then echo "docker"; else echo "sudo docker"; fi
}

# ==========================================================================
# STEP 1 — Docker installation check
# ==========================================================================
step "Step 1/4 — Docker check"

if ! command -v docker &>/dev/null; then
    warn "Docker not found. Installing (requires internet)..."
    # JetPack-compatible Docker install
    curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
    sudo sh /tmp/get-docker.sh
    sudo usermod -aG docker "$USER"
    warn "Docker installed. Re-running under 'sg docker'..."
    exec sg docker "$0"
fi

DC=$(get_docker_cmd)
info "Docker: $(${DC} --version)"

# ==========================================================================
# STEP 2 — Load receiver image (skip if already loaded)
# ==========================================================================
step "Step 2/4 — Load receiver Docker image"

if ${DC} image inspect "${RECEIVER_IMAGE}" &>/dev/null 2>&1; then
    info "Image '${RECEIVER_IMAGE}' already loaded — skipping."
    info "  (To reload: ${DC} rmi ${RECEIVER_IMAGE} and re-run)"
else
    TAR_PATH="${SCRIPT_DIR}/${RECEIVER_TAR}"

    # Check the tar exists — if not, give a clear message
    if [ ! -f "${TAR_PATH}" ]; then
        error "Receiver tar not found at: ${TAR_PATH}
  Copy it from the VM first:
    scp <vm_user>@${SENDER_IP}:~/vsomeip_demo/vsomeip_receiver_arm64.tar.gz ~/"
    fi

    info "Loading image from ${TAR_PATH} ..."
    # 'gunzip -c' decompresses on the fly; 'docker load' imports all layers
    gunzip -c "${TAR_PATH}" | ${DC} load
    info "Image loaded: $(${DC} images ${RECEIVER_IMAGE} --format '{{.Repository}}:{{.Tag}} ({{.Size}})')"
fi

# ==========================================================================
# STEP 3 — Set up multicast route for SOME/IP Service Discovery
# ==========================================================================
step "Step 3/4 — Network setup"

# Detect which Ethernet interface routes to the sender (VM)
IFACE=$(ip route get "${SENDER_IP}" 2>/dev/null \
    | awk '/dev/{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')

if [ -z "${IFACE}" ]; then
    # Fallback: find interface that has RECEIVER_IP
    IFACE=$(ip addr | awk "/inet ${RECEIVER_IP}\//{ print \$NF }")
fi

if [ -z "${IFACE}" ]; then
    # Last resort: Jetson Nano's physical Ethernet is typically eth0
    IFACE="eth0"
    warn "Could not auto-detect interface — defaulting to '${IFACE}'."
    warn "If SD doesn't work, run: sudo ip route add 224.0.0.0/4 dev <your_iface>"
fi

info "Ethernet interface: ${IFACE}"
# SOME/IP SD multicast 224.244.224.245:30490 must route out the right interface
sudo ip route add 224.0.0.0/4 dev "${IFACE}" 2>/dev/null \
    && info "Multicast route added: 224.0.0.0/4 dev ${IFACE}" \
    || info "Multicast route already present."

# ==========================================================================
# STEP 4 — Start receiver container
# ==========================================================================
step "Step 4/4 — Start receiver"

# Remove old container if lingering
${DC} rm -f "${RECEIVER_CONTAINER}" 2>/dev/null && info "Removed old container." || true

info "Starting receiver on ${RECEIVER_IP}, waiting for sender at ${SENDER_IP} ..."
info "Press Ctrl-C to stop."
echo ""

# --network host : container uses the Jetson's actual network stack.
#                  SOME/IP SD multicast does NOT work over Docker bridge networking.
# -e RECEIVER_IP : entrypoint_receiver.sh substitutes this into vsomeip
#                  "unicast" field — must be the Jetson's real Ethernet IP.
${DC} run \
    --rm \
    --name "${RECEIVER_CONTAINER}" \
    --network host \
    --env RECEIVER_IP="${RECEIVER_IP}" \
    "${RECEIVER_IMAGE}"

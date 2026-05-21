#!/bin/bash
# =============================================================================
# run_vm.sh — One-shot script for VM (x86_64 Ubuntu)
# =============================================================================
# Systream Tech India Pvt. Ltd.
#
# WHAT THIS SCRIPT DOES:
#   1. Installs Docker + buildx + QEMU (first run only)
#   2. Builds systream-vsomeip-sender:latest  (x86_64 native — fast)
#   3. Builds systream-vsomeip-receiver:arm64 (cross-compiled for Jetson aarch64)
#       → All compilation is native x86 via g++-aarch64-linux-gnu toolchain
#       → Docker layer cache: only first run is slow (~15 min), subsequent runs instant
#   4. Exports the arm64 receiver image as vsomeip_receiver_arm64.tar.gz
#       → Copy this file to Jetson: scp vsomeip_receiver_arm64.tar.gz systream@<JETSON_IP>:~/
#       → Then run: ./run_jetson.sh on the Jetson
#   5. Sets up multicast route for SOME/IP Service Discovery on the Ethernet interface
#   6. Starts the sender container (blocking — Ctrl-C to stop)
#
# USAGE:
#   SENDER_IP=192.168.1.100 RECEIVER_IP=192.168.1.200 ./run_vm.sh
#
# VMWARE NETWORKING:
#   Your VM adapter MUST be set to "Bridged" (not NAT).
#   VMware → VM Settings → Network Adapter → Bridged
#   Both VM and Jetson must be on the same L2 subnet.
# =============================================================================

set -e

# ---------------------------------------------------------------------------
# Configuration — edit these or pass as env vars
# ---------------------------------------------------------------------------
SENDER_IP="${SENDER_IP:-192.168.1.100}"      # THIS VM's Ethernet IP
RECEIVER_IP="${RECEIVER_IP:-192.168.1.200}"  # Jetson Nano's Ethernet IP

SENDER_IMAGE="systream-vsomeip-sender:latest"
RECEIVER_IMAGE="systream-vsomeip-receiver:arm64"
RECEIVER_TAR="vsomeip_receiver_arm64.tar.gz"
SENDER_CONTAINER="vsomeip_sender_demo"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------------------
# Colour helpers
# ---------------------------------------------------------------------------
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${GREEN}[VM]${NC} $*"; }
warn()  { echo -e "${YELLOW}[VM]${NC} $*"; }
step()  { echo -e "${CYAN}[VM] ===== $* =====${NC}"; }

# ---------------------------------------------------------------------------
# Helper: detect whether sudo is needed for docker
# ---------------------------------------------------------------------------
get_docker_cmd() {
    if docker info &>/dev/null 2>&1; then
        echo "docker"
    else
        echo "sudo docker"
    fi
}

# ==========================================================================
# STEP 1 — Install Docker if missing
# ==========================================================================
step "Step 1/6 — Docker installation check"

if ! command -v docker &>/dev/null; then
    warn "Docker not found. Installing via get.docker.com ..."
    curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
    sudo sh /tmp/get-docker.sh
    sudo usermod -aG docker "$USER"
    warn "Docker installed. Re-running this script under 'sg docker' to pick up group."
    exec sg docker "$0"
fi

DC=$(get_docker_cmd)
info "Docker: $(${DC} --version)"

# ==========================================================================
# STEP 2 — Set up Docker buildx with arm64 / QEMU support
# ==========================================================================
step "Step 2/6 — buildx + QEMU setup for arm64 cross-build"

# Install qemu-user-static so the kernel can run arm64 ELF (needed for the
# runtime stage of Dockerfile.receiver, which runs as arm64 under QEMU for
# the 'apt-get install' step)
if ! dpkg -l qemu-user-static &>/dev/null 2>&1; then
    info "Installing qemu-user-static..."
    sudo apt-get install -y --no-install-recommends qemu-user-static binfmt-support
fi

# Register QEMU interpreters with the kernel binfmt_misc subsystem.
# After this, the kernel can transparently execute arm64 ELF binaries via QEMU.
# The tonistiigi/binfmt image is the standard Docker-blessed way to do this.
info "Registering QEMU binfmt handlers for arm64..."
${DC} run --rm --privileged tonistiigi/binfmt:latest --install arm64 2>/dev/null || true

# Create (or reuse) a buildx builder instance that supports multi-platform.
# 'docker-container' driver is required for --platform cross-build.
if ! ${DC} buildx inspect systream-builder &>/dev/null 2>&1; then
    info "Creating buildx builder 'systream-builder'..."
    ${DC} buildx create \
        --name systream-builder \
        --driver docker-container \
        --driver-opt network=host \
        --use
    ${DC} buildx inspect --bootstrap systream-builder
else
    info "Buildx builder 'systream-builder' already exists."
    ${DC} buildx use systream-builder
fi

# ==========================================================================
# STEP 3 — Build sender image (x86_64 native)
# ==========================================================================
step "Step 3/6 — Build sender image (x86_64)"

if ${DC} image inspect "${SENDER_IMAGE}" &>/dev/null 2>&1; then
    info "Sender image '${SENDER_IMAGE}' already built — skipping."
    info "  (Force rebuild: ${DC} rmi ${SENDER_IMAGE})"
else
    info "Building sender image (x86_64 native — ~8 min first time)..."
    # Standard docker build — no buildx needed for native arch
    ${DC} build \
        --file  "${SCRIPT_DIR}/Dockerfile.sender" \
        --tag   "${SENDER_IMAGE}" \
        "${SCRIPT_DIR}"
    info "Sender image built."
fi

# ==========================================================================
# STEP 4 — Build receiver image (aarch64 cross-compiled on this VM)
# ==========================================================================
step "Step 4/6 — Build receiver image (aarch64 cross-compiled)"

if ${DC} image inspect "${RECEIVER_IMAGE}" &>/dev/null 2>&1; then
    info "Receiver image '${RECEIVER_IMAGE}' already built — skipping."
    info "  (Force rebuild: ${DC} rmi ${RECEIVER_IMAGE})"
else
    info "Cross-compiling receiver for aarch64 (~15 min first time)..."
    info "All compilation is native x86 speed via g++-aarch64-linux-gnu."
    info "Only the final 'apt-get install' step runs under QEMU (fast)."

    # --platform linux/arm64 : target architecture for the runtime stage
    # --load                 : import the image into the local Docker daemon
    #                          so we can 'docker save' it afterwards
    ${DC} buildx build \
        --platform linux/arm64 \
        --file    "${SCRIPT_DIR}/Dockerfile.receiver" \
        --tag     "${RECEIVER_IMAGE}" \
        --load \
        "${SCRIPT_DIR}"

    info "Receiver image built."
fi

# ==========================================================================
# STEP 5 — Export receiver image as tar.gz for Jetson
# ==========================================================================
step "Step 5/6 — Export arm64 image for Jetson"

TAR_PATH="${SCRIPT_DIR}/${RECEIVER_TAR}"

if [ -f "${TAR_PATH}" ]; then
    info "Receiver tar already exists: ${TAR_PATH}"
    info "  Delete it to re-export: rm ${TAR_PATH}"
else
    info "Saving receiver image to ${TAR_PATH} ..."
    # docker save outputs a tar stream; gzip compresses it (~50% smaller)
    ${DC} save "${RECEIVER_IMAGE}" | gzip > "${TAR_PATH}"
    info "Saved: ${TAR_PATH}  ($(du -sh "${TAR_PATH}" | cut -f1))"
fi

echo ""
echo "=================================================================="
echo " NEXT STEP — Copy image to Jetson Nano"
echo "------------------------------------------------------------------"
echo " Run on this VM:"
echo "   scp ${TAR_PATH} systream@${RECEIVER_IP}:~/"
echo "   scp ${SCRIPT_DIR}/run_jetson.sh systream@${RECEIVER_IP}:~/"
echo ""
echo " Then on Jetson run:"
echo "   SENDER_IP=${SENDER_IP} RECEIVER_IP=${RECEIVER_IP} ./run_jetson.sh"
echo "=================================================================="
echo ""

# ==========================================================================
# STEP 6 — Multicast route + start sender
# ==========================================================================
step "Step 6/6 — Setup network and start sender"

# Detect Ethernet interface that routes to the Jetson
IFACE=$(ip route get "${RECEIVER_IP}" 2>/dev/null \
    | awk '/dev/{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')

if [ -z "${IFACE}" ]; then
    IFACE=$(ip addr | awk "/inet ${SENDER_IP}\//{ print \$NF }")
fi

if [ -n "${IFACE}" ]; then
    info "Ethernet interface: ${IFACE}"
    # SOME/IP SD multicast 224.244.224.245:30490/UDP must egress on this interface
    sudo ip route add 224.0.0.0/4 dev "${IFACE}" 2>/dev/null \
        && info "Multicast route added: 224.0.0.0/4 dev ${IFACE}" \
        || info "Multicast route already present."
else
    warn "Could not detect interface. Add manually: sudo ip route add 224.0.0.0/4 dev <eth_iface>"
fi

# Remove old sender container if lingering
${DC} rm -f "${SENDER_CONTAINER}" 2>/dev/null && info "Removed old sender container." || true

info "Starting sender on ${SENDER_IP} — Ctrl-C to stop"
echo ""

# --network host : container shares the host network stack.
#                  CRITICAL: SOME/IP SD multicast does NOT work over Docker bridge.
# -e SENDER_IP   : entrypoint_sender.sh injects this into vsomeip config "unicast" field
${DC} run \
    --rm \
    --name "${SENDER_CONTAINER}" \
    --network host \
    --env SENDER_IP="${SENDER_IP}" \
    "${SENDER_IMAGE}"

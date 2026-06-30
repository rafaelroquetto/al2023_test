#!/usr/bin/env bash
# Boot a self-contained repro VM (grafana/alloy#6085 context-propagation
# truncation). Default kernel is the exact confirmed-buggy AL2023 6.12.77,
# extracted from the RPM; you can also boot any other kernel via KERNEL=.
#
#   ./run.sh                              # AL2023 6.12.77-99.140.amzn2023, kernel6.12
#   ./run.sh 6.12.88-119.157.amzn2023     # another AL2023 NVR
#   ./run.sh 6.1.119-129.201.amzn2023 kernel   # an AL2023 6.1 (pkg "kernel")
#
#   # any non-Amazon kernel (vmlinuz + optional /lib/modules/<rel> tree):
#   KERNEL=/path/vmlinuz MODULES_DIR=/path/modules ./run.sh
#   # e.g. an LVH kernel pulled via the OBI tree (great for a known-good 5.15):
#   #   cd ~/dev/obi-main/internal/test/vm && bash lvh/pull-kernel.sh 5.15-lts amd64
#   #   KERNEL=$PWD/lvh/out/vmlinuz-5.15-lts-amd64 \
#   #   MODULES_DIR=$PWD/lvh/out/modules-5.15-lts-amd64 ~/dev/al2023_test/run.sh
#
# Then, from the host (VM stays on this terminal's serial console):
#   scp -P 2222 -o StrictHostKeyChecking=no ./bin/obi root@localhost:/root/obi
#   ssh -p 2222 -o StrictHostKeyChecking=no root@localhost /cp-repro.sh   # password: obi
#
# Requires: docker (with buildx), qemu-system-x86_64. KVM used if present.
set -euo pipefail

KERNEL_NVR="${1:-6.12.77-99.140.amzn2023}"
KERNEL_PKG="${2:-kernel6.12}"
KERNEL_IMG="${KERNEL:-}"            # explicit vmlinuz; overrides AL2023 extraction
MODULES_DIR="${MODULES_DIR:-}"     # /lib/modules/<rel> tree to bake (optional)
SSH_PORT="${SSH_PORT:-2222}"
MEM="${MEM:-8G}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${HERE}/out"
mkdir -p "$OUT"

MODSRC=""
if [ -n "$KERNEL_IMG" ]; then
    echo "==> using provided kernel: ${KERNEL_IMG}"
    [ -f "$KERNEL_IMG" ] || { echo "KERNEL not found: ${KERNEL_IMG}" >&2; exit 1; }
    cp "$KERNEL_IMG" "${OUT}/vmlinuz"
    MODSRC="$MODULES_DIR"
    if [ -n "$MODSRC" ]; then echo "    modules: ${MODSRC}"; else echo "    no MODULES_DIR (assuming built-in virtio_net)"; fi
else
    echo "==> extracting AL2023 kernel ${KERNEL_NVR} (${KERNEL_PKG})"
    KSTAGE="${OUT}/kernel"
    rm -rf "$KSTAGE"; mkdir -p "$KSTAGE"
    docker buildx build --platform linux/amd64 \
        --build-arg "KERNEL_NVR=${KERNEL_NVR}" \
        --build-arg "KERNEL_PKG=${KERNEL_PKG}" \
        -f "${HERE}/kernel.Dockerfile" \
        --output "type=local,dest=${KSTAGE}" "${HERE}"
    KVER_DIR="$(ls -d ${KSTAGE}/data/kernels/*/ | head -1)"
    KREL="$(basename "$KVER_DIR")"
    cp "${KVER_DIR}boot/vmlinuz-${KREL}" "${OUT}/vmlinuz"
    MODSRC="${KVER_DIR}lib/modules/${KREL}"
    echo "    kernel release: ${KREL}"
fi

echo "==> building rootfs image"
docker build --platform linux/amd64 \
    -f "${HERE}/rootfs.Dockerfile" -t cprepro-rootfs:latest "${HERE}"

echo "==> assembling initramfs (modules staged at /lib/modules/staged; no host sudo)"
DOCKER_ARGS=(--rm --platform linux/amd64 -v "${OUT}":/out)
[ -n "$MODSRC" ] && DOCKER_ARGS+=(-v "${MODSRC}:/newmods:ro")
docker run "${DOCKER_ARGS[@]}" cprepro-rootfs:latest sh -c '
    set -e
    if [ -d /newmods ]; then mkdir -p /lib/modules/staged; cp -a /newmods/. /lib/modules/staged/; fi
    cd /
    find . -xdev -print | cpio -o -H newc 2>/dev/null | gzip -1 > /out/initramfs.cpio.gz
'

echo "==> booting VM (Ctrl-a x to quit, Ctrl-a c for QEMU monitor)"
echo "    SSH:  ssh -p ${SSH_PORT} -o StrictHostKeyChecking=no root@localhost   (password: obi)"
echo "    OBI:  scp -P ${SSH_PORT} -o StrictHostKeyChecking=no ./bin/obi root@localhost:/root/obi"
echo "    run:  ssh -p ${SSH_PORT} -o StrictHostKeyChecking=no root@localhost /cp-repro.sh"
if [ -e /dev/kvm ]; then
    ACCEL="-enable-kvm -cpu host"
else
    ACCEL="-accel tcg,thread=multi -cpu Skylake-Client"
fi
exec qemu-system-x86_64 ${ACCEL} -m "${MEM}" -smp 2 \
    -kernel "${OUT}/vmlinuz" -initrd "${OUT}/initramfs.cpio.gz" \
    -append "console=ttyS0 rdinit=/init panic=10" \
    -netdev "user,id=net0,hostfwd=tcp::${SSH_PORT}-:22" \
    -device virtio-net-pci,netdev=net0 \
    -no-reboot -nographic

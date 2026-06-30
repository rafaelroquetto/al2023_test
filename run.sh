#!/usr/bin/env bash
# Boot a self-contained AL2023 VM (exact confirmed-buggy kernel) for the
# context-propagation truncation repro (grafana/alloy#6085).
#
# One command:
#   ./run.sh                              # default 6.12.77-99.140.amzn2023, kernel6.12
#   ./run.sh 6.12.88-119.157.amzn2023     # another NVR
#
# It (1) extracts the exact AL2023 kernel+modules from the RPM, (2) builds an
# Alpine rootfs (nginx + sshd + baked /cp-repro.sh), (3) packs it -- with the
# AL2023 modules baked in -- into a RAM initramfs, (4) boots QEMU with the
# kernel + initramfs and forwards SSH. No 9p, no disk, no host mounts.
#
# Then, from the host (VM stays running on this terminal's serial console):
#   scp -P 2222 -o StrictHostKeyChecking=no ./bin/obi root@localhost:/root/obi
#   ssh -p 2222 -o StrictHostKeyChecking=no root@localhost /cp-repro.sh   # password: obi
#
# Requires: docker (with buildx), qemu-system-x86_64. KVM used if present.
set -euo pipefail

KERNEL_NVR="${1:-6.12.77-99.140.amzn2023}"
KERNEL_PKG="${2:-kernel6.12}"
SSH_PORT="${SSH_PORT:-2222}"
MEM="${MEM:-8G}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${HERE}/out"
mkdir -p "$OUT"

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
echo "    kernel release: ${KREL}"

echo "==> building rootfs image"
docker build --platform linux/amd64 \
    -f "${HERE}/rootfs.Dockerfile" -t cprepro-rootfs:latest "${HERE}"

echo "==> assembling initramfs (modules baked in; root-owned, no host sudo)"
docker run --rm --platform linux/amd64 \
    -v "${KVER_DIR}lib/modules/${KREL}":/newmods:ro \
    -v "${OUT}":/out \
    -e KREL="${KREL}" \
    cprepro-rootfs:latest sh -c '
        set -e
        mkdir -p "/lib/modules/${KREL}"
        cp -a /newmods/. "/lib/modules/${KREL}/"
        depmod "${KREL}" 2>/dev/null || true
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
    -append "console=ttyS0 rdinit=/sbin/init panic=10" \
    -netdev "user,id=net0,hostfwd=tcp::${SSH_PORT}-:22" \
    -device virtio-net-pci,netdev=net0 \
    -no-reboot -nographic

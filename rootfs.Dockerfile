# Self-contained Alpine rootfs for the AL2023 context-propagation repro VM.
# Exported (by run.sh) into a RAM initramfs; the AL2023 kernel boots it with
# rdinit=/sbin/init. No 9p, no disk, no host mounts. SSH in, scp OBI, run
# /cp-repro.sh.
FROM alpine:3.23

RUN apk add --no-cache \
    agetty \
    bash \
    ca-certificates \
    curl \
    ifupdown-ng \
    kmod \
    nginx \
    openrc \
    openssh

# busybox init (PID1) -> /etc/inittab -> openrc. Write a known-good inittab so
# we don't depend on the package shipping one, and autologin root on serial.
RUN [ -e /sbin/init ] || ln -s /bin/busybox /sbin/init
RUN printf '%s\n' \
    '::sysinit:/sbin/openrc sysinit' \
    '::sysinit:/sbin/openrc boot' \
    '::wait:/sbin/openrc default' \
    'ttyS0::respawn:/sbin/agetty --autologin root ttyS0 vt100' \
    '::ctrlaltdel:/sbin/reboot' \
    '::shutdown:/sbin/openrc shutdown' \
    > /etc/inittab

# SSH: root login + known password; host keys generated on first sshd start.
RUN rc-update add sshd default \
 && echo 'root:obi' | chpasswd \
 && sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config

# Networking: eth0 via DHCP from QEMU user-net.
RUN printf 'auto lo\niface lo inet loopback\n\nauto eth0\niface eth0 inet dhcp\n' \
        > /etc/network/interfaces \
 && rc-update add networking default

# Early setup: load the virtio NIC modules (so eth0/DHCP/sshd come up) and
# mount bpffs/tracefs/debugfs. Runs in the boot runlevel, before networking.
RUN printf '%s\n' \
    '#!/sbin/openrc-run' \
    'description="cp-repro setup: virtio net + bpffs"' \
    'depend() { before networking; }' \
    'start() {' \
    '  for m in virtio_pci virtio_net net_failover failover; do modprobe "$m" 2>/dev/null || true; done' \
    '  mkdir -p /sys/fs/bpf' \
    '  mountpoint -q /sys/fs/bpf || mount -t bpf bpf /sys/fs/bpf' \
    '  mount -t debugfs none /sys/kernel/debug 2>/dev/null || true' \
    '  mount -t tracefs none /sys/kernel/tracing 2>/dev/null || true' \
    '  return 0' \
    '}' \
    > /etc/init.d/cprepro-setup \
 && chmod +x /etc/init.d/cprepro-setup \
 && rc-update add cprepro-setup boot

RUN echo cp-repro > /etc/hostname

# Baked repro driver.
COPY cp-repro.sh /cp-repro.sh
RUN chmod +x /cp-repro.sh

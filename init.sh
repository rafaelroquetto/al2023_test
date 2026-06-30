#!/bin/sh
# PID 1 for the RAM-initramfs AL2023 repro VM. Mounts the essential virtual
# filesystems (the initramfs ships an empty /dev, so devtmpfs is mandatory or
# nothing has device nodes), loads the virtio NIC, brings networking up
# statically (QEMU user-net is always 10.0.2.15/24 via gw 10.0.2.2), starts
# sshd, then keeps a console shell alive. No openrc, no inittab.
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

mount -t devtmpfs dev /dev 2>/dev/null
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t tmpfs tmp /tmp 2>/dev/null
mount -t tmpfs run /run 2>/dev/null
mkdir -p /dev/pts && mount -t devpts devpts /dev/pts 2>/dev/null
mkdir -p /sys/fs/bpf && mount -t bpf bpf /sys/fs/bpf 2>/dev/null
mount -t debugfs none /sys/kernel/debug 2>/dev/null
mount -t tracefs none /sys/kernel/tracing 2>/dev/null

# Modules: run.sh stages any provided modules tree at /lib/modules/staged.
# Point the running kernel's release at it so modprobe finds them. A no-op if
# the kernel has the NIC built in and no modules were baked.
KREL="$(uname -r)"
if [ ! -e "/lib/modules/$KREL/modules.dep" ] && [ -d /lib/modules/staged ]; then
    ln -sf staged "/lib/modules/$KREL"
fi
depmod "$KREL" 2>/dev/null
for m in virtio_pci virtio_net net_failover failover; do modprobe "$m" 2>/dev/null; done

# Static config matching QEMU SLIRP (DHCP would also work, but this needs no
# udhcpc default.script and is deterministic). SSH reaches us via hostfwd.
ip link set lo up 2>/dev/null
ip link set eth0 up 2>/dev/null
ip addr add 10.0.2.15/24 dev eth0 2>/dev/null
ip route add default via 10.0.2.2 2>/dev/null

# sshd: host keys on first boot, root login enabled in the image.
ssh-keygen -A 2>/dev/null
mkdir -p /var/empty /run/sshd
/usr/sbin/sshd 2>/dev/null

echo
echo "=== cp-repro VM ready ($(uname -r)) ==="
echo "  ssh  -p 2222 -o StrictHostKeyChecking=no root@localhost            (password: obi)"
echo "  scp  -P 2222 -o StrictHostKeyChecking=no ./bin/obi root@localhost:/root/obi"
echo "  then  ssh ... root@localhost /cp-repro.sh"
echo "  ip addr: $(ip -o -4 addr show eth0 2>/dev/null | awk '{print $4}')"
echo

# PID 1 must never exit. Respawn an interactive console shell on ttyS0.
while true; do
    cttyhack /bin/sh -l 2>/dev/null || setsid -c /bin/sh -l <>/dev/ttyS0 >&0 2>&0 || /bin/sh -l
    sleep 1
done

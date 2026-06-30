# al2023_test — context-propagation truncation repro VM

Self-contained QEMU VM that boots the **exact confirmed-buggy Amazon Linux 2023
kernel** (`6.12.77-99.140.amzn2023`) to reproduce
[grafana/alloy#6085](https://github.com/grafana/alloy/issues/6085): with
`context_propagation: all`, OBI truncates HTTP responses larger than ~16 KB and
the TCP stream hangs.

This is a throwaway debug repo — **not upstream**.

## The bug, briefly

OBI's `tpinjector` `sk_msg` program injects a `traceparent` into an outgoing
HTTP/1 **request** (`bpf_msg_push_data`, request-only). On the buggy kernel that
desyncs the connection, so the large **response** returning on the same socket
truncates. So the instrumented process must be a **client/proxy** that emits the
request — not a pure server. We reproduce with nginx as a reverse proxy (the
report's `fake-name-ngx`).

## One command

```sh
./run.sh                            # 6.12.77-99.140.amzn2023, pkg kernel6.12
./run.sh 6.12.88-119.157.amzn2023   # a different NVR if 6.12.77 is gone from the repos
```

`run.sh` extracts the kernel from the RPM, builds the rootfs, packs a RAM
initramfs (with the AL2023 modules baked in), and boots QEMU with SSH forwarded.
The VM stays up on the serial console.

Requires `docker` (with `buildx`) and `qemu-system-x86_64`. KVM is used if
present. First run pulls images and the kernel RPM (needs network); later runs
are docker-cached.

### A different kernel (incl. non-Amazon)

The rootfs is distro-agnostic — only the kernel + its modules change.

Another AL2023 NVR/package (still extracted from the RPM):

```sh
./run.sh 6.12.88-119.157.amzn2023            # another 6.12
./run.sh 6.1.119-129.201.amzn2023 kernel     # a 6.1 (package "kernel")
```

Any non-Amazon kernel — pass a `vmlinuz` (and, if its `virtio_net` is a module
rather than built-in, its `/lib/modules/<release>` tree). The modules are staged
at `/lib/modules/staged` and `/init` symlinks the running release to them, so
the exact release name doesn't matter:

```sh
KERNEL=/path/to/vmlinuz MODULES_DIR=/path/to/modules ./run.sh
```

Handy for a **known-good comparison** (the issue reports 5.15 is clean) using the
LVH kernels already wired into the OBI tree:

```sh
cd ~/dev/obi-main/internal/test/vm
bash lvh/pull-kernel.sh 5.15-lts amd64    # -> lvh/out/{vmlinuz-5.15-lts-amd64,modules-5.15-lts-amd64/}
KERNEL=$PWD/lvh/out/vmlinuz-5.15-lts-amd64 \
MODULES_DIR=$PWD/lvh/out/modules-5.15-lts-amd64 \
~/dev/al2023_test/run.sh
```

Same scp+run flow afterwards. Expect `RESULT: clean` on 5.15 vs `REPRODUCED` on
6.12.77 — that bounds the regression.

## Then: deliver OBI and run

OBI is **not** baked in — build it yourself and copy it over so you can iterate
without rebuilding the image:

```sh
# build ./bin/obi in your OBI checkout first, then from the host:
scp -P 2222 -o StrictHostKeyChecking=no ./bin/obi root@localhost:/root/obi
ssh -p 2222 -o StrictHostKeyChecking=no root@localhost /cp-repro.sh
# password: obi
```

`/cp-repro.sh` stands up `curl → nginx :8081 (proxy, instrumented) → nginx :9000
(backend, 1 MB body)`, runs OBI with `context_propagation=all` +
`OTEL_EBPF_BPF_DEBUG=true`, drives one request, and prints a verdict:

- `RESULT: REPRODUCED` — curl truncated / hung (the bug).
- `RESULT: clean` — full 1 MB transferred. If `injection fired: YES` but it's
  clean, loopback may be masking the segmentation effect — try a real veth path.

## Topology is loopback-first

Everything is on `127.0.0.1`. The reporter's path was pod-to-pod (veth). If the
loopback run is clean despite injection firing, the next step is a real two-netns
/ container path.

## Known-fragile bits

The risky part is the AL2023 modular kernel networking from a RAM initramfs
(loading `virtio_net` before the `networking` service). The VM autologins root
on `ttyS0` regardless, so if SSH never comes up, debug on the console:

```sh
rc-status              # are networking/sshd started?
dmesg | grep -i virtio # did virtio_net load?
ip addr                # did eth0 get a DHCP lease (10.0.2.15)?
```

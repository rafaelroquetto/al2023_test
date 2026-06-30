# Self-contained Alpine rootfs for the AL2023 context-propagation repro VM.
# Exported (by run.sh) into a RAM initramfs; the AL2023 kernel boots it with
# rdinit=/init (a plain shell PID 1 -- no openrc/inittab). SSH in, scp OBI,
# run /cp-repro.sh.
FROM alpine:3.23

RUN apk add --no-cache \
    bash \
    ca-certificates \
    curl \
    kmod \
    nginx \
    openssh

# SSH: root login + known password; host keys are generated on first boot.
RUN echo 'root:obi' | chpasswd \
 && sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config

COPY init.sh /init
COPY cp-repro.sh /cp-repro.sh
RUN chmod +x /init /cp-repro.sh \
 && echo cp-repro > /etc/hostname

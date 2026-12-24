# Imitates a fresh Ubuntu 24.04 server: systemd, SSH, and password logins allowed by cloud-init.
FROM ubuntu:24.04@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09
# policy-rc.d stops packages from starting their services, which a real server does.
RUN rm /usr/sbin/policy-rc.d \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
       ca-certificates dbus openssh-server python3 sudo systemd systemd-sysv \
    && echo 'PasswordAuthentication yes' > /etc/ssh/sshd_config.d/50-cloud-init.conf \
    && useradd --create-home visitor
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]

FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    iproute2 nftables iptables wireguard-tools iputils-ping curl dnsutils jq \
    shellcheck whiptail conntrack net-tools procps kmod ca-certificates \
    tcpdump less gawk sed grep tar gzip procps systemd \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /w
CMD ["bash"]
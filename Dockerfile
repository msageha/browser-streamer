FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

LABEL org.opencontainers.image.source="https://github.com/msageha/browser-streamer" \
      org.opencontainers.image.licenses="GPL-3.0-only"

# intel-media-va-driver-non-free: main の intel-media-va-driver は、Comet Lake 等の世代の GPU の H.264 の encode を持たない。
# fonts-noto-cjk: 配信する画面の日本語を描く
RUN sed -i 's/^Components: main$/Components: main non-free/' /etc/apt/sources.list.d/debian.sources && \
    apt-get update && \
    apt-get install -y --no-install-recommends \
    chromium xvfb pipewire pipewire-pulse wireplumber pulseaudio-utils ffmpeg intel-media-va-driver-non-free fonts-noto-cjk \
    ca-certificates curl jq && \
    rm -rf /var/lib/apt/lists/*

# 題名を 100 文字に切るときに、jq と bash が UTF-8 の文字の単位で数えるようにする
ENV LANG=C.UTF-8

# 画面の上に翻訳の案内を出させない
COPY image/chromium-policy.json /etc/chromium/policies/managed/browser-streamer.json
COPY image/pipewire.conf /etc/pipewire/pipewire.conf.d/browser-streamer.conf
COPY image/pipewire.conf /etc/pipewire/pipewire-pulse.conf.d/browser-streamer.conf
COPY image/wireplumber.conf /etc/wireplumber/wireplumber.conf.d/browser-streamer.conf
COPY image/browser-streamer.sh /usr/local/bin/browser-streamer

# Chromium・PipeWire が書く profile と socket の置き場。root file system を読み取り専用にして /tmp だけを tmpfs にして動かせる
ENV HOME=/tmp
USER 65534

ENTRYPOINT ["browser-streamer"]

ARG ZIG_VERSION=0.17.1
FROM ubuntu:24.04 AS headless
ARG ZIG_VERSION
ENV DEBIAN_FRONTEND=noninteractive ZIG_GLOBAL_CACHE_DIR=/cache/zig
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl xz-utils python3 python3-pip git build-essential pkg-config && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL https://ziglang.org/download/index.json -o /tmp/zig-index.json && \
    ZIG_URL=$(python3 -c "import json; print(json.load(open('/tmp/zig-index.json'))['${ZIG_VERSION}']['x86_64-linux']['tarball'])") && \
    ZIG_SHA=$(python3 -c "import json; print(json.load(open('/tmp/zig-index.json'))['${ZIG_VERSION}']['x86_64-linux']['shasum'])") && \
    curl -fsSL "$ZIG_URL" -o /tmp/zig.tar.xz && echo "$ZIG_SHA  /tmp/zig.tar.xz" | sha256sum -c - && \
    mkdir -p /opt/zig && tar -xJf /tmp/zig.tar.xz --strip-components=1 -C /opt/zig && rm /tmp/zig.tar.xz /tmp/zig-index.json
ENV PATH=/opt/zig:$PATH
WORKDIR /workspace
CMD ["python3", "tools/ci/ci.py", "quick"]

FROM headless AS desktop
USER root
RUN apt-get update && apt-get install -y --no-install-recommends cmake ninja-build pkg-config xvfb mesa-vulkan-drivers libvulkan-dev libx11-dev libxext-dev libxrandr-dev libxcursor-dev libxi-dev libxfixes-dev libxss-dev libxtst-dev libxrender-dev libxinerama-dev libxkbcommon-dev libwayland-dev libdrm-dev libgbm-dev libgl1-mesa-dev libegl1-mesa-dev libasound2-dev libpulse-dev libudev-dev libdbus-1-dev libdecor-0-dev && rm -rf /var/lib/apt/lists/*
RUN git clone --depth 1 --branch release-3.4.20 https://github.com/libsdl-org/SDL /tmp/SDL && cmake -S /tmp/SDL -B /tmp/SDL/build -G Ninja -DCMAKE_BUILD_TYPE=Release -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF -DCMAKE_INSTALL_PREFIX=/opt/sdl3 && cmake --build /tmp/SDL/build -j4 && cmake --install /tmp/SDL/build && rm -rf /tmp/SDL
CMD ["sh", "docker/ci/desktop.sh"]

FROM headless AS distribution
RUN apt-get update && apt-get install -y --no-install-recommends file zip unzip patchelf && rm -rf /var/lib/apt/lists/*
CMD ["python3", "tools/ci/ci.py", "compile"]

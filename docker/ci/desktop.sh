#!/usr/bin/env sh
set -eu
python3 tools/wgpu/install_wgpu.py --output .deps/wgpu-native
export LD_LIBRARY_PATH="$PWD/.deps/wgpu-native/lib:/opt/sdl3/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export VK_ICD_FILENAMES="$(find /usr/share/vulkan/icd.d -name 'lvp_icd*.json' -print -quit)"
test -n "$VK_ICD_FILENAMES"
export SDL_VIDEODRIVER=x11 ZENGY_REQUIRE_GPU=1 ZENGY_WGPU_BACKEND=vulkan
xvfb-run -a zig build test-wgpu-gpu --search-prefix /opt/sdl3 -Dwgpu-root="$PWD/.deps/wgpu-native" -Doptimize=ReleaseSafe -Dzengy-profile=desktop --summary all

# stb_vorbis

Vendored Ogg Vorbis decoder used by the engine audio decoder.

- Upstream: https://github.com/nothings/stb/blob/21866938dc8288aec83f31bb02e655a0d3847cd7/stb_vorbis.c
- Version: 1.25
- License: public domain or MIT, at the user's option. The license text is in `LICENSE.txt` and at the end of `stb_vorbis.c`.

`src/audio/decode/decode_native.c` includes this file, and `build/modules.zig` compiles it into the internal audio decode module. It is not a Zig package dependency.

## Local changes

- `start_page_no_capturepattern` accepts the granule position -1, which Ogg uses on a page where no packet ends. Upstream 1.25 rejects it, so files with a comment header longer than one page, such as embedded cover art, failed to open. The change is marked `zengy patch`.

# Third-party components

Blue Bloom itself is licensed under the MIT License (see [`../LICENSE`](../LICENSE)). It includes the third-party code listed below, each under its own license. Every directory keeps the upstream license files next to the code, and a `VERSION` file records exactly where the code came from.

The app ships the same information as `ThirdPartyNotices.txt` (Settings › About › Third-Party Notices). It is generated at build time from the files in this directory by [`tools/licenses/make-notices.sh`](../tools/licenses/make-notices.sh), so it always matches the code that is compiled in.

| Directory | Component | Used for | License | Upstream |
|---|---|---|---|---|
| [`libldac`](libldac) | libldac, Sony Corporation | LDAC encoder and adaptive bitrate | Apache License 2.0 (`LICENSE`, `NOTICE`) | AOSP `platform/external/libldac` at `eeee1a3` (2025-01-10) |
| [`liblhdcv5`](liblhdcv5) | C port of the AOSP LHDC V5 encoder | LHDC V5 encoder | Apache License 2.0 (`LICENSE`); FFT under BSD 3-Clause (`LICENSE.kissfft`) | [WillyBilly06/LHDC-V5-Encoder](https://github.com/WillyBilly06/LHDC-V5-Encoder) at `3f9d198` (2026-07-25), ported from AOSP `system/audio/codecs/lhdcv5` at `c77db46` |
| [`sbc`](sbc) | SBC codec from AOSP `packages/modules/Bluetooth`, Broadcom Corporation | SBC encoder (the decoder is used by tests only) | Apache License 2.0 (`NOTICE`) | AOSP `system/embdrv/sbc` at `745ee92` (2025-03-17) |
| [`libfreeaptx`](libfreeaptx) | libfreeaptx | aptX and aptX HD encoder | GNU LGPL 2.1 or later (`COPYING`) | [regularhunter/libfreeaptx](https://github.com/regularhunter/libfreeaptx) at `476e2d5` (2026-03-25) |
| [`ssc`](ssc) | samsung-ssc-encoder, William Ho; parts from libopus 1.1, Xiph.Org Foundation | SSC encoder | BSD 3-Clause (`LICENSE`) | [WillyBilly06/samsung-ssc-encoder](https://github.com/WillyBilly06/samsung-ssc-encoder) at `94f1896` (2026-11-09) |

## libldac

- Copyright (C) 2003–2017 Sony Corporation. Apache License 2.0; see [`libldac/LICENSE`](libldac/LICENSE) and [`libldac/NOTICE`](libldac/NOTICE).
- Copied unmodified from upstream: `inc/`, `src/`, `abr/`, `LICENSE`, `NOTICE`. Library version 2.0.2.
- `ldac_a2dp.h` and `ldac_a2dp.c` are Blue Bloom's own A2DP wrapper (MIT), not part of upstream.

## liblhdcv5

- Copyright (C) 2025 The Android Open Source Project. Apache License 2.0; see [`liblhdcv5/LICENSE`](liblhdcv5/LICENSE).
- A C99 port, by William Ho, of the Rust LHDC V5 encoder in AOSP `packages/modules/Bluetooth` (`system/audio/codecs/lhdcv5`, `android17-release` at `c77db46`).
- `src/lhdcv5_fft.c` is derived from KISS FFT, Copyright (c) 2003–2010 Mark Borgerding, BSD 3-Clause License. Upstream only has the SPDX identifier, so [`liblhdcv5/LICENSE.kissfft`](liblhdcv5/LICENSE.kissfft) holds the standard license text with that copyright line.
- Copied from [`WillyBilly06/LHDC-V5-Encoder`](https://github.com/WillyBilly06/LHDC-V5-Encoder) (`include/`, `src/`, `LICENSE`), with small modifications by Blue Bloom in `include/lhdcv5_enc.h`, `src/lhdcv5_api.c`, `src/lhdcv5_int.h` and `src/lhdcv5_process.c` to support intermediate 525–850 / 1000 kbps bitrates, dynamic bitrate switching and an exact MTU frame-size check (see [`liblhdcv5/VERSION`](liblhdcv5/VERSION)); the remaining upstream files—including `src/lhdcv5_fft.c` (derived from KISS FFT, BSD 3-Clause)—are unmodified.
- Compiled with `-ffp-contract=off`: with it, the output is byte-identical to the AOSP Rust encoder on arm64 and x86_64; without it, clang's fused multiply-add changes the bitstream. [`tools/codectest/lhdcv5_conformance.c`](../tools/codectest/lhdcv5_conformance.c) checks this against digests made from the Rust encoder.
- `lhdcv5_a2dp.h` and `lhdcv5_a2dp.c` are Blue Bloom's own A2DP wrapper (MIT), not part of upstream.

## sbc

- Copyright 1999–2012 Broadcom Corporation, with files from Open Interface and the Android Open Source Project. Apache License 2.0; the license text and the per-component attributions are in [`sbc/NOTICE`](sbc/NOTICE), taken from the root of the source repository at the same commit.
- Copied unmodified from upstream: `encoder/include` (without the unused `sbc_if.h`), `encoder/srce`, `decoder/include`, `decoder/srce`.
- `sbc_a2dp.h` and `sbc_a2dp.c` are Blue Bloom's own A2DP wrapper (MIT), not part of upstream.
- The decoder is only used by the codec tests and is not part of the app.

## libfreeaptx

- Copyright (C) 2017 Aurelien Jacobs; (C) 2018–2020 Pali Rohár; (C) 2025 Hunter Wardlaw. GNU Lesser General Public License, version 2.1 or (at your option) any later version; see [`libfreeaptx/COPYING`](libfreeaptx/COPYING).
- `freeaptx.c`, `freeaptx.h` and `COPYING` are identical to the upstream commit above.
- Blue Bloom links libfreeaptx statically. The complete source code of libfreeaptx as used in the build is in this directory; you may modify it and rebuild Blue Bloom from source to use your modified version.

## ssc

- Copyright (c) 2026 William Ho. BSD 3-Clause License. Parts are adapted from the CELT layer of libopus 1.1 (Copyright 2001–2011 Xiph.Org, Skype Limited, Octasic, Jean-Marc Valin, Timothy B. Terriberry, CSIRO, Gregory Maxwell, Mark Borgerding, Erik de Castro Lopo), also BSD 3-Clause; see [`ssc/LICENSE`](ssc/LICENSE) for both.
- Copied unmodified from upstream: `include/`, `src/`, `LICENSE`.
- An independent encoder for the Samsung Scalable Codec, not Samsung code. According to its author, the format's tables (band layout, bit allocation) were worked out by studying Samsung's encoder, for interoperability.
- The license covers copyright only. The patent grants `ssc/LICENSE` links to are the ones for Opus.

## Test-only code outside this directory

[`tools/codectest/ldacdec`](../tools/codectest/ldacdec) contains the decoder part of [libldacdec](https://github.com/hegdi/libldacdec) (Copyright (c) 2021 Dirk Helbig, MIT License, see its `LICENSE`). It is used only by the codec tests to check the LDAC bitstream and is not part of the app.

[`tools/codectest/sscdec`](../tools/codectest/sscdec) contains the SSC decoder that samsung-ssc-encoder ships for its own tests (BSD 3-Clause, see its `LICENSE` and `COPYING.opus`). It is used only by the codec tests to check the SSC bitstream and is not part of the app.

## Trademarks

LDAC is a trademark of Sony Corporation. LHDC is a trademark of Savitech Corporation. aptX is a trademark of Qualcomm Technologies, Inc. Samsung and Galaxy Buds are trademarks of Samsung Electronics Co., Ltd. Bluetooth is a registered trademark of Bluetooth SIG, Inc. Other names are trademarks of their respective owners. Blue Bloom is not affiliated with, endorsed by or certified by any of them.

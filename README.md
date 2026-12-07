# Flagon

> **莫使金樽空对月**
> *"Don't leave your golden flagon staring at the moon with nothing inside."* — Li Bai (trans. Arthur Cooper)

A clean, native macOS app for running Windows games and PC storefronts on Apple Silicon — without managing Wine bottles by hand.

## Highlights

- **Zero-config program grid** — Install Steam or other PC storefronts, or add any Windows executable directly; each app gets its own isolated environment automatically.
- **Drag-and-drop companion runner** — Drop an installer, mod, or patch onto any app card (or right-click → *Run File with…*) to launch it inside that app's environment.
- **Self-contained native stack** — Built with Apple Command Line Tools (`swiftc`) and LLVM 23 (zero Xcode.app dependency), featuring a static C++26 `libcurl` + GnuTLS multi-connection downloader, custom Metal fluid/droplet launch & download animations, and an FFmpeg-backed Windows Media (`wmvcore` / DirectShow) engine.
- **Smooth playback & high-refresh displays** — Direct3D 10/11/12 → Metal via Mullion, Direct3D 8/9 & Vulkan via DXVK + KosmicKrisp, hardware-friendly video playback, and per-app frame rate limits (*Auto / 60 / 30 fps*) for older titles on 120 Hz displays.

## Requirements

- Apple Silicon (M-series)
- macOS 26.0+ / 27.0+ (built with Command Line Tools)
- Rosetta 2 (`softwareupdate --install-rosetta`)

## Install

Download the latest release from [Releases](https://github.com/cyyever/Flagon/releases) and move `Flagon.app` to `/Applications`.

Because community builds are ad-hoc signed, clear the quarantine attribute once after downloading:

```bash
xattr -dr com.apple.quarantine /Applications/Flagon.app
```

## Build from Source

Flagon uses CMake + Ninja and Apple Command Line Tools, without Xcode.app. Build tools include Homebrew `cmake`, `ninja`, `mingw-w64`, `meson`, `pkg-config`, `autoconf`, `automake`, and Python 3. LLVM 23 is built from the pinned source in `vendor/llvm-project`; `mingw-w64` supplies the Windows headers and import libraries.

```bash
git clone https://github.com/cyyever/Flagon.git
cd Flagon
git submodule update --init
git -C vendor/mullion submodule update --init include/native/directx external/nvapi external/spdlog

# Bootstrap the host compiler, then enable the remaining build targets
cmake --preset default
cmake --build build/cmake --target llvm-host
cmake --preset default

# One-time dependency toolchain & static libraries
cmake --build build/cmake --target llvm-mingw x86-deps ffmpeg llvm-x86 host-curl
cmake --build build/cmake --target kosmickrisp

# Build & install /Applications/Flagon.app + Proton Wine + Mullion + DXVK
cmake --build build/cmake --target all-stack

# Build tests separately from the release app and runtime
cmake --preset test
cmake --build --preset tests
ctest --preset default -L host
ctest --preset default -L installed
```

If Flagon reports an incomplete installation, rebuild the app and its runtime from
this configured checkout with `cmake --build build/cmake --target all-stack`, then
choose **Retry** in the setup window. The Wine manifest and both Wine executables
must be present before setup can finish.

See [`CLAUDE.md`](CLAUDE.md) for architecture details and troubleshooting.

## Dependencies & Licenses

Flagon bundles a self-contained runtime with static third-party libraries (zero Homebrew runtime `.dylib` dependencies in the shipped app). Every dependency, its role, and its license are listed below.

### Git Submodules (`vendor/`)

| Component | Path / Version | Purpose | License |
| :--- | :--- | :--- | :--- |
| **[proton-wine](https://github.com/cyyever/proton-wine)** | `vendor/proton-wine` (Proton 11 / WineHQ) | Core Windows compatibility layer (`wine64`, `wineserver`, PE DLLs & Unix `.so` modules) | `LGPL-2.1-or-later` |
| **[Mullion](https://github.com/cyyever/mullion)** | `vendor/mullion` | Direct3D 10/11/12 → Apple Metal translator (`winemetal.so`, DXGI/D3D11/D3D12) | `LGPL-2.1-only` |
| **[DXVK](https://github.com/cyyever/dxvk)** | `vendor/dxvk` | Direct3D 8/9/10/11 → Vulkan translator | `Zlib` |
| **[Mesa (KosmicKrisp)](https://gitlab.freedesktop.org/mesa/mesa)** | `vendor/mesa` | Vulkan-on-Metal ICD (`libvulkan_kosmickrisp.dylib`) | `MIT` (with `Apache-2.0` / `BSL-1.0` / `SGI-B-2.0` components) |
| **[SDL2](https://github.com/libsdl-org/SDL)** | `vendor/sdl2` (`release-2.32.x`) | Statically linked gamepad / HID backend for Wine `winebus.so` | `Zlib` |
| **[curl](https://github.com/curl/curl)** | `vendor/curl` (`8.23.0`) | Statically linked arm64 HTTP/HTTPS transfer engine for `runtime/http` (`libflagon_http.a`) | `curl` (MIT/X-derivative) |
| **[LLVM Project](https://github.com/cyyever/llvm-project)** | `vendor/llvm-project` (LLVM 23.1.8, C++26) | Unified host Clang/LLD + Windows PE cross-toolchain with libc++ ABI v2 (`vendor/llvm23`) and x86_64 static LLVM libs for Mullion's shader compiler | `Apache-2.0 WITH LLVM-exception` |

### Built / Fetched Runtime & Build Dependencies (`cmake/scripts/`)

| Component | Version | Purpose | License |
| :--- | :--- | :--- | :--- |
| **[FFmpeg](https://ffmpeg.org)** | `n9.1` | Allowlist-pruned static x86_64 audio/video demuxer & decoder (built without `--enable-gpl` / `--enable-nonfree`) for Wine `winedmo` and `runtime/media` | `LGPL-2.1-or-later` |
| **[GnuTLS](https://www.gnutls.org)** | `3.8.14` | TLS 1.3 & X.509 stack statically linked into Wine (`secur32`/`crypt32`/`bcrypt`) and host `libcurl.a` (with macOS NativeCA) | `LGPL-2.1-or-later` |
| **[GMP](https://gmplib.org)** | `6.3.0` | Multi-precision arithmetic library statically linked for Nettle / GnuTLS | `LGPL-3.0-or-later OR GPL-2.0-or-later` |
| **[Nettle & Hogweed](https://www.lysator.liu.se/~nisse/nettle/)** | `3.10.2` | Cryptographic primitives statically linked for GnuTLS | `LGPL-3.0-or-later OR GPL-2.0-or-later` |
| **[libtasn1](https://www.gnu.org/software/libtasn1/)** | `4.21.0` | ASN.1 DER/BER parser statically linked for GnuTLS | `LGPL-2.1-or-later` |
| **[FreeType](https://freetype.org)** | `2.15.0` | Font rasterizer statically linked into Wine `win32u.so` and `dwrite.so` | `FTL OR GPL-2.0-or-later` |
| **[Vulkan-Headers & Vulkan-Loader](https://github.com/KhronosGroup/Vulkan-Loader)** | `vulkan-sdk-1.4.363.0` | x86_64 Vulkan ICD loader (`libvulkan.a`) statically linked into Wine `win32u.so` | `Apache-2.0` |
| **[mingw-w64](https://www.mingw-w64.org)** | Host build dep | Windows API headers & UCRT import libraries staged into `vendor/llvm23` (build-time only; GCC runtimes stripped) | `ZPL-2.1` |
| **[Wine Mono](https://wiki.winehq.org/Mono)** | `10.4.1` | On-demand `.NET` runtime downloaded from WineHQ (SHA-256 verified) only for platforms that require `.NET` (e.g. GOG Galaxy) | `MIT` / `LGPL-2.1` / `GPL-2.0` (upstream bundle) |

### Typography & Assets

| Asset | File | Purpose | License |
| :--- | :--- | :--- | :--- |
| **[JFZSKSealScript](https://github.com/jeffi369/JFZSKSealScript)** | `FlagonSeal.ttf` (`OFL.txt`) | Zhongshan Bronze Seal Script subset for the `"金樽"` title and `"莫使金樽空对月"` colophon | `OFL-1.1` (SIL Open Font License 1.1) |
| **[Cormorant SC / Garamond](https://github.com/CatharsisFonts/Cormorant)** | `FlagonLatinTitle.ttf`, `FlagonLatinCaption.ttf` | SemiBold small-cap titles and Regular Italic captions for Latin and Cyrillic UI text | `OFL-1.1` |
| **[Noto Serif SC / TC](https://github.com/notofonts/noto-cjk)** | `FlagonChineseSC.ttf`, `FlagonChineseTC.ttf` | SemiBold Simplified / Traditional Chinese UI text | `OFL-1.1` |
| **[Shippori Mincho](https://github.com/fontdasu/ShipporiMincho)** | `FlagonJapanese.ttf` | SemiBold Japanese UI text | `OFL-1.1` |
| **[Gowun Batang](https://github.com/yangheeryu/Gowun-Batang)** | `FlagonKorean.ttf` | Bold Korean UI text | `OFL-1.1` |
| **[Noto Serif Thai](https://github.com/notofonts/thai)** | `FlagonThai.ttf` | SemiBold Thai UI text, including combining marks required during shaping | `OFL-1.1` |

These fonts are bundled in [`Flagon/Resources/Fonts`](Flagon/Resources/Fonts) with their
[copyright notices and SIL OFL 1.1 license](Flagon/Resources/Fonts/OFL.txt). Modified
font families and PostScript names are renamed to `Flagon*`. The subsets cover the
localized UI, ASCII labels, punctuation, and glyphs needed to shape decomposed text;
user-supplied program names use the system font cascade when a glyph is absent.

When changing translations, regenerate and verify the subsets with Python
`fontTools` and HarfBuzz (`hb-subset` and `hb-shape`). These tools are only needed
for font maintenance, not normal application builds:

```bash
python3 cmake/scripts/SubsetFonts.py --source-dir build/font-sources --download
python3 cmake/scripts/SubsetFonts.py --check
```

The download uses the Google Fonts commit pinned in the script. Existing source
files can be reused by omitting `--download`. Verification shapes every translated
UI string in both NFC and NFD forms, catching missing Thai marks and Korean
composition glyphs that a codepoint-only check would miss. The fixed seven-glyph
seal subset is preserved and renamed during regeneration.

## Credits

- [WineHQ](https://www.winehq.org) & [Valve Proton](https://github.com/ValveSoftware/wine)
- [Mullion](https://github.com/cyyever/mullion), [DXVK](https://github.com/doitsujin/dxvk), [KosmicKrisp / Mesa](https://gitlab.freedesktop.org/mesa/mesa), [FFmpeg](https://ffmpeg.org), and [curl](https://curl.se)
- Originally derived from the archived [Whisky](https://github.com/Whisky-App/Whisky) (GPLv3) by Isaac Marovitz and contributors

## License

Flagon is free software licensed under the **GNU General Public License v3.0 or later (`GPL-3.0-or-later`)** — see [`LICENSE`](LICENSE) for the full text.

Third-party components listed in [Dependencies & Licenses](#dependencies--licenses) remain under their respective open-source licenses (see each submodule's `LICENSE` / `COPYING` file and [`OFL.txt`](Flagon/Resources/Fonts/OFL.txt)).

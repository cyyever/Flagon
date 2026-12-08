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
- macOS 27.0+
- Rosetta 2 (`softwareupdate --install-rosetta`)

## Install

Download the latest release from [Releases](https://github.com/cyyever/Flagon/releases) and move `Flagon.app` to `/Applications`.

Because community builds are ad-hoc signed, clear the quarantine attribute once after downloading:

```bash
xattr -dr com.apple.quarantine /Applications/Flagon.app
```

## Build from Source

Flagon uses CMake + Ninja and Apple Command Line Tools, without Xcode.app. Build tools include Homebrew `cmake`, `ninja`, `mingw-w64`, `meson`, `pkg-config`, `autoconf`, `automake`, and Python 3. LLVM 23 is built from the pinned source in `vendor/llvm-project`; `mingw-w64` supplies the Windows headers and import libraries.

The GUI and native runtime use the same macOS SDK from Command Line Tools and
target macOS 27. SwiftUI state uses the existing `SwiftUI.State` property wrapper
through a type alias, avoiding the SDK's same-name macro and its plugin missing
from Command Line Tools.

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

# Build & install the complete /Applications/Flagon.app
cmake --build build/cmake --target all-stack

# Build tests separately from the release app and runtime
cmake --preset test
cmake --build --preset tests
ctest --preset default -L host
ctest --preset default -L installed
```

If Flagon reports an incomplete installation, close Windows applications and
Flagon, run `cmake --build build/cmake --target all-stack` from this configured
checkout, then reopen Flagon. `install-app` is the same complete build and
installation entry point. `proton` only stages Wine inside the selected build
directory; `runtime-bundle` adds Mullion, DXVK and KosmicKrisp and packages the
runtime without installing the GUI.

The installed app contains its entire runtime at
`Contents/Helpers/Game.app`. Its executable is `Contents/MacOS/wine`, its server
is `Contents/Helpers/wineserver`, and its manifest is
`Contents/Resources/RuntimeManifest.plist`, relative to that nested bundle.
Native modules and the Vulkan driver live in `Contents/Frameworks`; Windows
modules and Wine data live in `Contents/Resources/Wine`. Vulkan discovers the
bundled ICD directly, so moving Flagon.app does not depend on the source checkout
or a user-wide driver registration. Bottles remain outside the app.

[`cmake/BuildPolicy.cmake`](cmake/BuildPolicy.cmake) controls hidden visibility
and dead-code elimination across native CMake targets, Swift, Wine and Meson
sub-builds. Public DLL/Unix entry points remain explicit exports. Release and
MinSizeRel packaging strip symbols from distribution copies before signing;
Debug, RelWithDebInfo, sanitizer tests and original build outputs retain their
symbols. Microsoft's pinned compiler DLLs are preserved byte for byte.

Packaging downloads hash-pinned Steam client archives and extracts only the
original 32/64-bit `d3dcompiler_47.dll` files. Wine installs these during prefix
initialization, following its existing native-file protection rules. The GUI
does not manage compiler copies or DLL overrides. Package
URLs and both archive/DLL hashes are recorded in
[`cmake/SteamD3DCompiler.json`](cmake/SteamD3DCompiler.json); verified build caches
allow subsequent packaging without downloading the archives again.

See [`CLAUDE.md`](CLAUDE.md) for architecture details and troubleshooting.

Correctness analysis uses the actual CMake, Ninja, Wine and Meson compilation
commands, including separate native and Windows architecture variants:

```bash
cmake --build build/cmake --target tidy-core # runtime, native Wine, Mullion, DXVK, Mesa
cmake --build build/cmake --target tidy      # additionally analyze every Wine PE variant
```

These explicit targets never run during normal builds or apply suggested fixes.
Build the components first so their compilation databases and generated headers
exist. Reports under `build/cmake/analysis/` record selected translation units,
excluded entries, failures, compiler profiles and the analyzer version. LLVM
builders, Mesa host generators, downloaded dependencies and script-only tests
without compilation databases are outside this product scan. The runner requires
both Static Analyzer and `bugprone` checks; it prefers the vendored clang-tidy and
can use a compatible installed Homebrew analyzer when the vendored build lacks
Static Analyzer. Compilation flags still come from the project's LLVM toolchain.
Set `CLANG_TIDY` to choose an explicit analyzer, and `FLAGON_TIDY_JOBS` at CMake
configure time to change the default single-job memory limit.

## Dependencies & Licenses

Flagon bundles a self-contained runtime with static third-party libraries (zero Homebrew runtime `.dylib` dependencies in the shipped app). The main dependencies are listed below; individual source files and bundled upstream notices remain authoritative.

### Git Submodules (`vendor/`)

| Component | Path / Version | Purpose | License |
| :--- | :--- | :--- | :--- |
| **[proton-wine](https://github.com/cyyever/proton-wine)** | `vendor/proton-wine` (Proton 11 / WineHQ) | Core Windows compatibility layer (`wine`, `wineserver`, PE DLLs & Unix `.so` modules) | `LGPL-2.1-or-later` |
| **[Mullion](https://github.com/cyyever/mullion)** | `vendor/mullion` | Direct3D 10/11/12 → Apple Metal translator (`winemetal.so`, DXGI/D3D11/D3D12) | LGPL 2.1 text; inherited DXMT notice grants `LGPL-2.1-or-later`; separately identified MIT and other components retain their terms |
| **[DXVK](https://github.com/cyyever/dxvk)** | `vendor/dxvk` | Direct3D 8/9/10/11 → Vulkan translator | `Zlib` |
| **[Mesa (KosmicKrisp)](https://gitlab.freedesktop.org/mesa/mesa)** | `vendor/mesa` | Vulkan-on-Metal ICD (`libvulkan_kosmickrisp.dylib`) | `MIT` (with `Apache-2.0` / `BSL-1.0` / `SGI-B-2.0` components) |
| **[SDL2](https://github.com/libsdl-org/SDL)** | `vendor/sdl2` (`release-2.32.x`) | Statically linked gamepad / HID backend for Wine `winebus.so` | `Zlib` |
| **[curl](https://github.com/curl/curl)** | `vendor/curl` (`8.23.0`) | Statically linked arm64 HTTP/HTTPS transfer engine for `runtime/http` (`libflagon_http.a`) | `curl` (MIT/X-derivative) |
| **[LLVM Project](https://github.com/cyyever/llvm-project)** | `vendor/llvm-project` (LLVM 23.1.8, C++26) | Unified host Clang/LLD + Windows PE cross-toolchain with libc++ ABI v2 (`vendor/llvm23`) and x86_64 static LLVM libs for Mullion's shader compiler | `Apache-2.0 WITH LLVM-exception` |

### Built / Fetched Runtime & Build Dependencies (`cmake/scripts/`)

| Component | Version | Purpose | License |
| :--- | :--- | :--- | :--- |
| **Microsoft D3DCompiler** | Steam's pinned 32/64-bit `d3dcompiler_47.dll` | Native HLSL compiler | Proprietary binary; [provenance notice](licenses/D3DCompiler-NOTICE.txt) |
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

Commercial use and paid distribution are allowed. If you distribute a covered
modified version, you must preserve the required notices, keep the covered
derivative work under the GPL, and provide its Corresponding Source as the GPL
requires. Recipients retain the right to modify and redistribute it. These
requirements do not require a donation, an upstream pull request, or acceptance
of your changes by this project.

Private modifications do not by themselves require publication. GPLv3 does not
impose an AGPL-style source offer solely for network use, and independent software
is not automatically covered just because it runs with Flagon. See
[`COPYING.NOTICE`](COPYING.NOTICE) for the project's scope statement; it adds no
restrictions to the standard license.

Third-party components keep their own licenses. In particular, Mullion's inherited
DXMT notices credit Feifan He for CodeWeavers and include an LGPL 2.1-or-later
grant; older MIT-covered code and other components retain their existing terms.
The app includes the actual upstream license texts and notices under
`Contents/Resources/Licenses`, including the project's GPL and font OFL notices.
The collection can include upstream notices for optional code not enabled in this
build; it does not relicense any component or represent a completed legal audit.

### Contributions

Contributions use the existing license of the affected file or component; new
Flagon code uses GPL-3.0-or-later unless an appropriate existing component license
applies. Preserve existing attribution and identify third-party material with its
source and license. Contributors retain their copyright. No copyright transfer,
proprietary-relicensing CLA or mandatory donation is required.

### Source for a binary build

Each app includes `Contents/Resources/SOURCE-CODE.txt` and `SourceVersions.json`.
They record the full project revision, initialized submodule revisions and local
modification status, with links to the build definitions that pin downloaded
dependencies and their checksums. Follow those records and the build instructions
above to retrieve the matching sources. **GitHub's automatic source ZIP/tarball
does not include submodule contents**; initialize the recorded submodules as well.

These records are a source index, not a complete Corresponding Source archive or
an automatic discharge of a distributor's obligations. A release must make the
required matching source, local changes, build scripts and any required relinking
materials available under the applicable licenses. A dirty development build
cannot be reconstructed from its commit ID alone. The notices collector and its
downloaded-dependency provenance are maintained in [`licenses`](licenses).

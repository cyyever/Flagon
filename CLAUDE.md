# Flagon — Wine wrapper for macOS

Fork of [Whisky-App/Whisky](https://github.com/Whisky-App/Whisky) (archived): a SwiftUI macOS app wrapping Wine to run Windows games via Steam on Apple Silicon. Proton-locked, Steam-gaming-focused.

Keep this file high-level. Details live in `cmake/`, `patches/`, and the code — link to them, don't restate them here.

## Architecture
- **Flagon** — SwiftUI app and core Wine/bottle/process logic under `Flagon/` (built directly via CMake + CLT `swiftc`, zero Xcode dependency).
- **Wine** — x86_64 Proton-wine 11.0, built from source, runs under Rosetta 2. Source `vendor/proton-wine` (fork `cyyever/proton-wine`).
- **Mullion** — default D3D10/11/12 + DXGI provider, translated directly to Metal (`vendor/mullion`). **DXVK** — D3D9/8 over winevulkan (`vendor/dxvk`). **KosmicKrisp** — Vulkan-on-Metal (`vendor/mesa`). Transform feedback (stream output) is a backport of an unmerged MR (`patches/mesa/0004`).
- Steam CEF (`steamwebhelper.exe`) gets `--no-sandbox` appended in Proton itself (`hack_append_command_line`) — no launcher shim.

## Build
All builds are driven by CMake (`cmake --preset default`, `cmake --build build/cmake --target <name>`):
```bash
cmake --preset default
cmake --build build/cmake --target llvm-host     # fresh checkout: bootstrap host compiler
cmake --preset default                         # enable full targets after bootstrap
cmake --build build/cmake --target llvm-mingw    # unified LLVM 23 host + MinGW PE + x86_64 libs
cmake --build build/cmake --target x86-deps      # cross-build Wine's x86_64 libraries (freetype, gnutls, SDL2, Vulkan loader)
cmake --build build/cmake --target ffmpeg        # minimal x86_64 FFmpeg for winedmo
cmake --build build/cmake --target kosmickrisp   # x86_64 KosmicKrisp Vulkan-on-Metal driver
cmake --build build/cmake --target proton mullion dxvk # Wine + Metal D3D10/11/12 + Vulkan D3D8/9 builtins
cmake --build build/cmake --target install-app   # build & install /Applications/Flagon.app
cmake --build build/cmake --target all-stack     # complete runtime first, then install matching app

# Tests are excluded from the default release build
cmake --preset test
cmake --build --preset tests
ctest --preset default -L host
ctest --preset default -L installed
```
Mullion uses the pinned x86_64 LLVM libraries under `vendor/llvm23/x86_64-apple-darwin`.

## Key paths
- Wine install: `~/Library/Application Support/dev.cyyever.Flagon/Libraries/Wine/`
- Bottles: `~/Library/Containers/dev.cyyever.Flagon/Bottles/`
- x86_64 libraries: `vendor/x86-deps/` (gitignored), cross-built by clang with `-arch x86_64` — there is no x86_64 Homebrew. Build scripts: `cmake/`.

## Operational gotchas
- **Steam diagnostics**: reproduce through the Flagon GUI so bottle settings and launch environment are applied. Check the Flagon launch log and Steam logs separately; a black window does not establish a network failure.
- Native ARM64 Wine doesn't work on macOS — x86_64 + Rosetta only; WoW64 (`i386,x86_64`) because Steam is 32-bit.
- Xbox Bluetooth controllers need `SDL_JOYSTICK_MFI=0`.
- Rebuild Wine → restart Flagon/Steam (wineserver version mismatch).

## Conventions
- Swift 6 language mode, macOS 27 target, SwiftLint strict, GPL v3. `vendor/` excluded from lint.

## Distribution
- No Libraries tarball or appcast: Wine is built from this checkout by CMake `proton` target, never downloaded.
- `proton` and `install-app` both stamp the `vendor/proton-wine` commit digest (into `FlagonWineVersion.plist` and `Info.plist`). A mismatch means the installed Wine predates what the app expects — it is reported in the launch log; fix with `cmake --build build/cmake --target proton`.

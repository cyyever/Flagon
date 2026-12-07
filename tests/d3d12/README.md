# D3D12 through Mullion

The installed D3D12 path is Mullion → Metal. Flagon packages win64
`d3d12.dll` and `d3d12core.dll` together with Mullion's DXGI and Direct3D 10/11
builtins. DXVK and KosmicKrisp handle the separate D3D8/9 path.

```sh
cmake --preset default
cmake --build build/cmake --target proton mullion
tests/d3d12/run.sh
# Or through CTest after configuring tests:
cmake --preset test
ctest --preset default -R '^mullion_d3d12_gpu$'
```

The Mullion revision is pinned by the `vendor/mullion` gitlink. The build rejects
a different revision instead of resetting it. `cmake/scripts/BuildMullion.cmake`
stages the DLLs and their Unix modules; `StageProton.cmake` restores staged
Mullion builtins after reinstalling Wine.

The runner checks installed DLL provenance, creates a disposable prefix, and
uses the normal builtin load order, without native overrides or app-local DLL
copies. Each process has a timeout; crashes, nonzero exits, missing success
markers, and wrong GPU results fail the suite. Failed probe output is printed.
The temporary `.build/run.*` directory and prefix are removed after its
wineserver stops; user bottles are untouched.

| Probe | Checks |
| --- | --- |
| smoke | Device, command queue, fence completion |
| compute | DXBC compute dispatch, root raw UAV, all 64 output values |
| triangle | Fullscreen draw, all pixels including alpha |
| mrt | Two simultaneous render targets, green and blue pixel readbacks |
| depth | Green draw writes depth; equal-depth red draw must fail LESS |
| stencil | Matching reference draws green; mismatched red draw must fail EQUAL |
| streamout | VS-only stream output of 6 vertices, `BufferFilledSize`, SO statistics query |

Shaders are compiled with Wine's `d3dcompiler_47` to DXBC. This does not test
DXIL/SM6, bindless resources, geometry/tessellation shaders, stream output from a
geometry shader, presentation, or real games.

Historical smoke/compute/triangle results predate the current checkout. Current
results should be taken from a fresh run, not inferred from those old records.

## Validation on 2026-11-01

Before the KosmicKrisp transform feedback backport (`patches/mesa/0004`, mesa!44928),
every probe failed in `D3D12CreateDevice` with `E_INVALIDARG`: vkd3d-proton
requires `VK_EXT_transform_feedback`. With the backport, on an M2, all seven
probes pass, `tests/loadorder/run.sh` passes 14/14, and the KosmicKrisp bump
checks reported no failures. Those results describe the former vkd3d-proton
backend, not the current Mullion implementation; the former feature-gate probe
has been removed. `tests/vulkan/strip-cull-test.sh` remains a separate
KosmicKrisp regression test.

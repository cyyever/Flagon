/* Load differential samples after ntdll's main-executable acceleration pass. */
#include <stdio.h>
#include <windows.h>

int main(int argc, char **argv) {
  if (argc != 2)
    return 2;
  HMODULE module = LoadLibraryA(argv[1]);
  if (!module) {
    fprintf(stderr, "LoadLibrary failed: %lu\n", GetLastError());
    return 1;
  }
  int (*run)(void) = (int (*)(void))GetProcAddress(module, "flagon_test_main");
  if (!run) {
    fprintf(stderr, "Test entry point missing: %lu\n", GetLastError());
    return 1;
  }
  return run();
}

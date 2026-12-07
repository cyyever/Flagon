/* Exercise PE loading, Vulkan device discovery and child-process relaunch. */
#define VK_NO_PROTOTYPES
#include <windows.h>
#include <vulkan/vulkan.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

int main(int argc, char **argv)
{
    if (argc != 2) return 11;
    const int child = !strcmp(argv[1], "--child");
    if (!child) {
        /* Wine must protect bundled builtins even in a user-writable app copy. */
        SetLastError(0);
        BOOL changed = SetFileAttributesA(argv[1], FILE_ATTRIBUTE_NORMAL);
        DWORD error = GetLastError();
        if (changed || error != ERROR_ACCESS_DENIED) {
            printf("FAIL bundle DLL protection: changed=%d error=%lu\n", changed, error);
            return 12;
        }
        printf("PASS bundle DLL protection %u-bit\n", (unsigned)(sizeof(void *) * 8));
    }
    HMODULE library = LoadLibraryA("vulkan-1.dll");
    if (!library) return 1;
    PFN_vkGetInstanceProcAddr get_proc = (PFN_vkGetInstanceProcAddr)GetProcAddress(library, "vkGetInstanceProcAddr");
    if (!get_proc) return 2;
    PFN_vkCreateInstance create = (PFN_vkCreateInstance)get_proc(NULL, "vkCreateInstance");
    VkApplicationInfo application = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
                                    .pApplicationName = "Flagon relocation probe", .apiVersion = VK_API_VERSION_1_3};
    VkInstanceCreateInfo info = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &application};
    VkInstance instance;
    if (!create || create(&info, NULL, &instance) != VK_SUCCESS) return 3;
    PFN_vkEnumeratePhysicalDevices enumerate = (PFN_vkEnumeratePhysicalDevices)get_proc(instance, "vkEnumeratePhysicalDevices");
    PFN_vkGetPhysicalDeviceProperties properties = (PFN_vkGetPhysicalDeviceProperties)get_proc(instance, "vkGetPhysicalDeviceProperties");
    PFN_vkDestroyInstance destroy = (PFN_vkDestroyInstance)get_proc(instance, "vkDestroyInstance");
    uint32_t count = 0;
    if (!enumerate || !properties || !destroy || enumerate(instance, &count, NULL) != VK_SUCCESS || !count) return 4;
    VkPhysicalDevice *devices = calloc(count, sizeof(*devices));
    if (!devices || enumerate(instance, &count, devices) != VK_SUCCESS) return 5;
    for (uint32_t i = 0; i < count; ++i) {
        VkPhysicalDeviceProperties device;
        properties(devices[i], &device);
        printf("DEVICE %u-bit %s\n", (unsigned)(sizeof(void *) * 8), device.deviceName);
    }
    free(devices);
    if (!child) {
        WCHAR path[32768], command[32780];
        STARTUPINFOW startup = {.cb = sizeof(startup)};
        PROCESS_INFORMATION process;
        DWORD status;
        if (!GetModuleFileNameW(NULL, path, 32768)) return 6;
        if (swprintf(command, 32780, L"\"%ls\" --child", path) < 0) return 7;
        if (!CreateProcessW(NULL, command, NULL, NULL, TRUE, 0, NULL, NULL, &startup, &process)) return 8;
        if (WaitForSingleObject(process.hProcess, 30000) != WAIT_OBJECT_0) {
            TerminateProcess(process.hProcess, 9);
            return 9;
        }
        if (!GetExitCodeProcess(process.hProcess, &status) || status) return 10;
        CloseHandle(process.hThread);
        CloseHandle(process.hProcess);
        /* Let the host test observe the actual native modules in this process. */
        Sleep(2000);
    }
    destroy(instance, NULL);
    printf("PASS %u-bit %s\n", (unsigned)(sizeof(void *) * 8), child ? "child" : "parent");
    return 0;
}

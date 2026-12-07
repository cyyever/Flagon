/* SPDX-License-Identifier: GPL-3.0-or-later */
#define COBJMACROS
#include "ntstatus.h"
#define WIN32_NO_STATUS
#include <windows.h>
#include <mediaobj.h>
#include <stdio.h>
#include "wine/winedmo.h"

struct memory_stream
{
    struct winedmo_stream stream;
    const BYTE *data;
    ULONG size, position;
};

static NTSTATUS CDECL stream_seek(struct winedmo_stream *iface, UINT64 *position)
{
    struct memory_stream *stream = (struct memory_stream *)iface;
    if (*position > stream->size) return STATUS_UNSUCCESSFUL;
    stream->position = *position;
    return STATUS_SUCCESS;
}

static NTSTATUS CDECL stream_read(struct winedmo_stream *iface, BYTE *buffer, ULONG *size)
{
    struct memory_stream *stream = (struct memory_stream *)iface;
    if (*size > stream->size - stream->position) *size = stream->size - stream->position;
    memcpy(buffer, stream->data + stream->position, *size);
    stream->position += *size;
    return STATUS_SUCCESS;
}

static HRESULT WINAPI buffer_query(IMediaBuffer *iface, REFIID iid, void **object)
{
    (void)iface;
    (void)iid;
    *object = NULL;
    return E_NOINTERFACE;
}

static ULONG WINAPI buffer_ref(IMediaBuffer *iface)
{
    (void)iface;
    return 1;
}

static HRESULT WINAPI buffer_set_length(IMediaBuffer *iface, DWORD length)
{
    (void)iface;
    return length ? E_INVALIDARG : S_OK;
}

static HRESULT WINAPI buffer_max_length(IMediaBuffer *iface, DWORD *length)
{
    (void)iface;
    *length = 0;
    return S_OK;
}

static HRESULT WINAPI buffer_data(IMediaBuffer *iface, BYTE **data, DWORD *length)
{
    (void)iface;
    if (data) *data = NULL;
    if (length) *length = 0;
    return S_OK;
}

static IMediaBufferVtbl buffer_vtbl = {
    buffer_query, buffer_ref, buffer_ref, buffer_set_length, buffer_max_length, buffer_data
};

int main(void)
{
    static const BYTE wav[] = {
        'R','I','F','F', 52,0,0,0, 'W','A','V','E',
        'f','m','t',' ', 16,0,0,0, 1,0, 1,0, 0x40,0x1f,0,0,
        0x80,0x3e,0,0, 2,0, 16,0, 'd','a','t','a', 16,0,0,0,
        0,0, 1,0, 2,0, 3,0, 4,0, 3,0, 2,0, 1,0
    };
    static const BYTE invalid[] = "not a media file";
    NTSTATUS (CDECL *create)(const WCHAR *, struct winedmo_stream *, UINT64, INT64 *,
                            UINT *, WCHAR *, struct winedmo_demuxer *);
    NTSTATUS (CDECL *destroy)(struct winedmo_demuxer *);
    NTSTATUS (CDECL *read_packet)(struct winedmo_demuxer, UINT *, DMO_OUTPUT_DATA_BUFFER *, UINT *);
    HMODULE module;
    unsigned int round, failures = 0;

    /* Wine's internal stream API dispatches reads through the user32 callback table. */
    if (!LoadLibraryA("user32.dll")) { puts("FAIL: loading user32.dll"); return 1; }
    module = LoadLibraryA("winedmo.dll");
    if (!module) { printf("FAIL: loading winedmo.dll: %lu\n", GetLastError()); return 1; }
    create = (void *)GetProcAddress(module, "winedmo_demuxer_create");
    destroy = (void *)GetProcAddress(module, "winedmo_demuxer_destroy");
    read_packet = (void *)GetProcAddress(module, "winedmo_demuxer_read");
    if (!create || !destroy || !read_packet) { puts("FAIL: demuxer exports missing"); return 1; }

    for (round = 0; round < 32; ++round)
    {
        struct memory_stream stream = {{stream_seek, stream_read}, invalid, sizeof(invalid), 0};
        struct winedmo_demuxer demuxer = {0};
        IMediaBuffer buffer = {&buffer_vtbl};
        DMO_OUTPUT_DATA_BUFFER output = {&buffer, 0, 0, 0};
        WCHAR mime[256];
        INT64 duration;
        UINT count, index, size;
        NTSTATUS status;

        status = create(NULL, &stream.stream, stream.size, &duration, &count, mime, &demuxer);
        if (!status || demuxer.handle)
        {
            printf("FAIL: invalid input accepted in round %u\n", round);
            ++failures;
            if (demuxer.handle) destroy(&demuxer);
        }

        stream.data = wav;
        stream.size = sizeof(wav);
        stream.position = 0;
        status = create(L"memory.wav", &stream.stream, stream.size, &duration, &count, mime, &demuxer);
        if (status || !demuxer.handle || count != 1)
        {
            printf("FAIL: WAV creation round %u: status %#lx\n", round, status);
            ++failures;
            if (demuxer.handle) destroy(&demuxer);
            continue;
        }
        /* A zero-capacity output leaves a packet retained until destruction. */
        status = read_packet(demuxer, &index, &output, &size);
        if (status != STATUS_BUFFER_TOO_SMALL || !size)
        {
            printf("FAIL: retained packet round %u: status %#lx, size %u\n", round, status, size);
            ++failures;
        }
        status = destroy(&demuxer);
        if (status || demuxer.handle)
        {
            printf("FAIL: destruction round %u: status %#lx\n", round, status);
            ++failures;
        }
    }
    if (GetModuleHandleA("winegstreamer.dll")) { puts("FAIL: winegstreamer loaded"); ++failures; }
    FreeLibrary(module);
    printf("%s: 32 invalid inputs and 32 retained-packet lifetimes, %u failures\n",
           failures ? "FAIL" : "PASS", failures);
    return failures ? 1 : 0;
}

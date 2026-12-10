/* Host sanitizer regression test for win32u's volatile host-font session cache.
 * Compiles the real production cache functions extracted from
 * vendor/proton-wine/dlls/win32u/font.c against minimal host doubles. */

#include <assert.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef uint8_t BYTE;
typedef uint16_t WCHAR;
typedef uint32_t UINT;
typedef uint32_t DWORD;
typedef uint32_t ULONG;
typedef int BOOL;
typedef int32_t NTSTATUS;
typedef void *HKEY;
typedef size_t SIZE_T;

#define TRUE 1
#define FALSE 0
#define LF_FACESIZE 32
#define REG_BINARY 3
#define STATUS_SUCCESS 0
#define STATUS_OBJECT_NAME_NOT_FOUND ((NTSTATUS)0xC0000034)
#define STATUS_BUFFER_OVERFLOW ((NTSTATUS)0x80000005)
#define STATUS_BUFFER_TOO_SMALL ((NTSTATUS)0xC0000023)

#define ADDFONT_EXTERNAL_FONT  0x01u
#define ADDFONT_ALLOW_BITMAP   0x02u
#define ADDFONT_ADD_TO_CACHE   0x04u
#define ADDFONT_ADD_RESOURCE   0x08u
#define ADDFONT_VERTICAL_FONT  0x10u
#define ADDFONT_EXTERNAL_FOUND 0x20u

typedef struct {
    DWORD fsUsb[4];
    DWORD fsCsb[2];
} FONTSIGNATURE;

struct bitmap_font_size {
    int width;
    int height;
    int size;
    int x_ppem;
    int y_ppem;
};

typedef struct {
    uint16_t Length;
    uint16_t MaximumLength;
    WCHAR *Buffer;
} UNICODE_STRING;

typedef enum {
    KeyValuePartialInformation = 2
} KEY_VALUE_INFORMATION_CLASS;

typedef struct {
    ULONG TitleIndex;
    ULONG Type;
    ULONG DataLength;
    BYTE Data[1];
} KEY_VALUE_PARTIAL_INFORMATION;

struct list {
    struct list *next;
    struct list *prev;
};

static inline void list_init(struct list *head) { head->next = head->prev = head; }
static inline void list_add_tail(struct list *head, struct list *elem) {
    elem->next = head;
    elem->prev = head->prev;
    head->prev->next = elem;
    head->prev = elem;
}

#define LIST_ENTRY(elem, type, field) ((type *)((char *)(elem) - offsetof(type, field)))
#define LIST_FOR_EACH_ENTRY(elem, list_head, type, field) \
    for ((elem) = LIST_ENTRY((list_head)->next, type, field); \
         &(elem)->field != (list_head); \
         (elem) = LIST_ENTRY((elem)->field.next, type, field))

struct gdi_font_family {
    struct list name_entry;
    unsigned int refcount;
    WCHAR family_name[LF_FACESIZE];
    WCHAR second_name[LF_FACESIZE];
    struct list faces;
};

struct gdi_font_face {
    struct list entry;
    unsigned int refcount;
    WCHAR *style_name;
    WCHAR *full_name;
    WCHAR *file;
    void *data_ptr;
    SIZE_T data_size;
    UINT face_index;
    FONTSIGNATURE fs;
    UINT ntmFlags;
    UINT weight;
    UINT version;
    UINT flags;
    BOOL scalable;
    BOOL from_host_fonts;
    struct bitmap_font_size size;
    struct gdi_font_family *family;
};

#define WINE_RB_FOR_EACH_ENTRY(elem, tree, type, field) \
    LIST_FOR_EACH_ENTRY(elem, tree, type, field)

static struct list family_name_tree = { &family_name_tree, &family_name_tree };
static HKEY wine_fonts_cache_key = (HKEY)(uintptr_t)0x1234;

static int lstrlenW(const WCHAR *s) {
    int n = 0;
    while (s[n]) n++;
    return n;
}

static WCHAR *wstr_dup(const WCHAR *s) {
    size_t n = (size_t)lstrlenW(s) + 1;
    WCHAR *p = malloc(n * sizeof(WCHAR));
    assert(p != NULL);
    memcpy(p, s, n * sizeof(WCHAR));
    return p;
}

static WCHAR *wstr_from_ascii(const char *s, WCHAR *buf, size_t cap) {
    size_t i = 0;
    while (s[i] && i + 1 < cap) {
        buf[i] = (unsigned char)s[i];
        i++;
    }
    buf[i] = 0;
    return buf;
}

static int wstr_cmp(const WCHAR *a, const WCHAR *b) {
    while (*a && *a == *b) { a++; b++; }
    return (int)*a - (int)*b;
}

static struct gdi_font_family *find_family_from_name(const WCHAR *name) {
    struct gdi_font_family *fam;
    LIST_FOR_EACH_ENTRY(fam, &family_name_tree, struct gdi_font_family, name_entry) {
        if (!wstr_cmp(fam->family_name, name)) return fam;
    }
    return NULL;
}

static struct gdi_font_family *create_family(const WCHAR *name, const WCHAR *second_name) {
    struct gdi_font_family *fam = calloc(1, sizeof(*fam));
    assert(fam != NULL);
    fam->refcount = 1;
    size_t nlen = (size_t)lstrlenW(name);
    if (nlen >= LF_FACESIZE) nlen = LF_FACESIZE - 1;
    memcpy(fam->family_name, name, nlen * sizeof(WCHAR));
    fam->family_name[nlen] = 0;
    if (second_name && second_name[0]) {
        size_t slen = (size_t)lstrlenW(second_name);
        if (slen >= LF_FACESIZE) slen = LF_FACESIZE - 1;
        memcpy(fam->second_name, second_name, slen * sizeof(WCHAR));
        fam->second_name[slen] = 0;
    }
    list_init(&fam->faces);
    list_add_tail(&family_name_tree, &fam->name_entry);
    return fam;
}

static void release_family(struct gdi_font_family *fam) {
    assert(fam->refcount > 0);
    fam->refcount--;
}

static struct gdi_font_face *create_face(struct gdi_font_family *family, const WCHAR *style,
                                         const WCHAR *fullname, const WCHAR *file,
                                         void *data_ptr, SIZE_T data_size, UINT index,
                                         FONTSIGNATURE fs, DWORD ntmflags, DWORD weight,
                                         DWORD version, DWORD flags,
                                         const struct bitmap_font_size *size) {
    struct gdi_font_face *face = calloc(1, sizeof(*face));
    assert(face != NULL);
    face->refcount = 2; /* list + caller */
    face->style_name = wstr_dup(style);
    face->full_name = wstr_dup(fullname);
    face->file = file ? wstr_dup(file) : NULL;
    face->data_ptr = data_ptr;
    face->data_size = data_size;
    face->face_index = index;
    face->fs = fs;
    face->ntmFlags = ntmflags;
    face->weight = weight;
    face->version = version;
    face->flags = flags;
    if (size) {
        face->size = *size;
        face->scalable = FALSE;
    } else {
        face->scalable = TRUE;
    }
    face->family = family;
    family->refcount++;
    list_add_tail(&family->faces, &face->entry);
    return face;
}

static void release_face(struct gdi_font_face *face) {
    assert(face->refcount > 0);
    face->refcount--;
}

static void reset_font_tree(void) {
    while (family_name_tree.next != &family_name_tree) {
        struct gdi_font_family *fam = LIST_ENTRY(family_name_tree.next, struct gdi_font_family, name_entry);
        fam->name_entry.prev->next = fam->name_entry.next;
        fam->name_entry.next->prev = fam->name_entry.prev;
        while (fam->faces.next != &fam->faces) {
            struct gdi_font_face *face = LIST_ENTRY(fam->faces.next, struct gdi_font_face, entry);
            face->entry.prev->next = face->entry.next;
            face->entry.next->prev = face->entry.prev;
            free(face->style_name);
            free(face->full_name);
            free(face->file);
            free(face);
        }
        free(fam);
    }
}

/* Mock volatile registry value store */
static BYTE *reg_blob = NULL;
static DWORD reg_blob_size = 0;
static UINT reg_blob_type = 0;
static int reg_query_calls = 0;

static void reset_registry(void) {
    free(reg_blob);
    reg_blob = NULL;
    reg_blob_size = 0;
    reg_blob_type = 0;
    reg_query_calls = 0;
}

static BOOL set_reg_value(HKEY hkey, const WCHAR *name, UINT type, const void *value, DWORD count) {
    assert(hkey == wine_fonts_cache_key);
    assert(name != NULL);
    free(reg_blob);
    reg_blob = malloc(count ? count : 1);
    assert(reg_blob != NULL);
    if (count) memcpy(reg_blob, value, count);
    reg_blob_size = count;
    reg_blob_type = type;
    return TRUE;
}

static NTSTATUS NtQueryValueKey(HKEY handle, const UNICODE_STRING *name,
                                KEY_VALUE_INFORMATION_CLASS info_class,
                                void *info_buf, ULONG length, ULONG *result_len) {
    reg_query_calls++;
    assert(handle == wine_fonts_cache_key);
    assert(name != NULL && info_class == KeyValuePartialInformation);
    if (!reg_blob) return STATUS_OBJECT_NAME_NOT_FOUND;

    ULONG needed = (ULONG)(offsetof(KEY_VALUE_PARTIAL_INFORMATION, Data) + reg_blob_size);
    *result_len = needed;
    if (length < offsetof(KEY_VALUE_PARTIAL_INFORMATION, Data)) return STATUS_BUFFER_TOO_SMALL;

    KEY_VALUE_PARTIAL_INFORMATION *info = (KEY_VALUE_PARTIAL_INFORMATION *)info_buf;
    info->TitleIndex = 0;
    info->Type = reg_blob_type;
    info->DataLength = reg_blob_size;
    if (length < needed) return STATUS_BUFFER_OVERFLOW;
    if (reg_blob_size) memcpy(info->Data, reg_blob, reg_blob_size);
    return STATUS_SUCCESS;
}

#include "host-font-cache.inc"

static struct gdi_font_face *add_test_face(const char *fam_a, const char *sec_a, const char *style_a,
                                           const char *full_a, const char *file_a, UINT index,
                                           UINT ntmflags, UINT weight, UINT version, UINT flags,
                                           const struct bitmap_font_size *bmp, BOOL from_host) {
    WCHAR fam_w[LF_FACESIZE], sec_w[LF_FACESIZE], style_w[128], full_w[128], file_w[256];
    wstr_from_ascii(fam_a, fam_w, LF_FACESIZE);
    wstr_from_ascii(sec_a, sec_w, LF_FACESIZE);
    wstr_from_ascii(style_a, style_w, 128);
    wstr_from_ascii(full_a, full_w, 128);
    wstr_from_ascii(file_a, file_w, 256);

    FONTSIGNATURE fs = { { 1, 2, 3, 4 }, { 0x10001u, 0x20002u } };
    struct gdi_font_family *fam = find_family_from_name(fam_w);
    if (fam) fam->refcount++;
    else fam = create_family(fam_w, sec_w);
    struct gdi_font_face *face = create_face(fam, style_w, full_w, file_w, NULL, 0, index, fs,
                                             ntmflags, weight, version, flags, bmp);
    face->from_host_fonts = from_host;
    release_face(face);
    release_family(fam);
    return face;
}

static int count_total_faces(void) {
    int total = 0;
    struct gdi_font_family *fam;
    struct gdi_font_face *face;
    LIST_FOR_EACH_ENTRY(fam, &family_name_tree, struct gdi_font_family, name_entry) {
        LIST_FOR_EACH_ENTRY(face, &fam->faces, struct gdi_font_face, entry) {
            total++;
        }
    }
    return total;
}

static void test_roundtrip_and_filtering(void) {
    reset_font_tree();
    reset_registry();

    /* Non-host filesystem font: must NOT be serialized into host cache */
    add_test_face("Marlett", "", "Regular", "Marlett", "\\??\\C:\\windows\\Fonts\\marlett.ttf",
                  0, 0x40, 400, 1, 0, NULL, FALSE);

    /* Host fonts: scalable with second_name, vertical @Family, and bitmap strike */
    add_test_face("PingFang SC", "PingFangAlias", "Regular", "PingFang SC Regular",
                  "\\??\\Z:\\System\\Library\\Fonts\\PingFang.ttc", 3, 0x40, 400, 0x10002,
                  ADDFONT_EXTERNAL_FONT | ADDFONT_EXTERNAL_FOUND | ADDFONT_ADD_TO_CACHE, NULL, TRUE);
    add_test_face("@PingFang SC", "@PingFangAlias", "Regular", "@PingFang SC Regular",
                  "\\??\\Z:\\System\\Library\\Fonts\\PingFang.ttc", 3, 0x40, 400, 0x10002,
                  ADDFONT_EXTERNAL_FONT | ADDFONT_VERTICAL_FONT, NULL, TRUE);
    struct bitmap_font_size bmp = { 8, 16, 1024, 512, 1024 };
    add_test_face("FixedHost", "", "Regular", "FixedHost",
                  "\\??\\Z:\\Library\\Fonts\\FixedHost.fon", 0, 0, 400, 1,
                  ADDFONT_EXTERNAL_FONT | ADDFONT_ALLOW_BITMAP, &bmp, TRUE);

    save_host_fonts_to_cache();
    assert(reg_blob != NULL && reg_blob_type == REG_BINARY);

    /* Simulate Process #2 starting with only filesystem fonts */
    reset_font_tree();
    add_test_face("Marlett", "", "Regular", "Marlett", "\\??\\C:\\windows\\Fonts\\marlett.ttf",
                  0, 0x40, 400, 1, 0, NULL, FALSE);

    assert(load_host_fonts_from_cache() == TRUE);
    assert(reg_query_calls == 1);
    assert(count_total_faces() == 4);

    WCHAR fam_w[LF_FACESIZE], sec_w[LF_FACESIZE], file_w[256];
    struct gdi_font_family *pf = find_family_from_name(wstr_from_ascii("PingFang SC", fam_w, LF_FACESIZE));
    assert(pf != NULL);
    assert(wstr_cmp(pf->second_name, wstr_from_ascii("PingFangAlias", sec_w, LF_FACESIZE)) == 0);
    struct gdi_font_face *pf_face = LIST_ENTRY(pf->faces.next, struct gdi_font_face, entry);
    assert(pf_face->face_index == 3);
    assert(pf_face->scalable == TRUE);
    assert(pf_face->flags == ADDFONT_EXTERNAL_FONT); /* EXTERNAL_FOUND & ADD_TO_CACHE stripped */
    assert(wstr_cmp(pf_face->file, wstr_from_ascii("\\??\\Z:\\System\\Library\\Fonts\\PingFang.ttc", file_w, 256)) == 0);

    struct gdi_font_family *vpf = find_family_from_name(wstr_from_ascii("@PingFang SC", fam_w, LF_FACESIZE));
    assert(vpf != NULL);
    struct gdi_font_face *vpf_face = LIST_ENTRY(vpf->faces.next, struct gdi_font_face, entry);
    assert(vpf_face->flags == (ADDFONT_EXTERNAL_FONT | ADDFONT_VERTICAL_FONT));

    struct gdi_font_family *fh = find_family_from_name(wstr_from_ascii("FixedHost", fam_w, LF_FACESIZE));
    assert(fh != NULL);
    struct gdi_font_face *fh_face = LIST_ENTRY(fh->faces.next, struct gdi_font_face, entry);
    assert(fh_face->scalable == FALSE);
    assert(fh_face->size.width == 8 && fh_face->size.height == 16 && fh_face->size.y_ppem == 1024);

    puts("PASS roundtrip preserves families, aliases, vertical flags, bitmap metrics and strips transient flags");
}

static void test_empty_and_missing_and_memory_font(void) {
    /* Missing value -> returns FALSE so caller falls back */
    reset_font_tree();
    reset_registry();
    assert(load_host_fonts_from_cache() == FALSE);

    /* Empty host font set -> valid 0-face header */
    save_host_fonts_to_cache();
    assert(reg_blob != NULL && reg_blob_size == sizeof(struct host_font_cache_header));
    assert(load_host_fonts_from_cache() == TRUE);
    assert(count_total_faces() == 0);

    /* Memory-backed host font -> serialize refuses to drop it */
    reset_font_tree();
    reset_registry();
    struct gdi_font_face *f = add_test_face("MemFont", "", "Regular", "MemFont",
                                            "\\??\\Z:\\mem", 0, 0, 400, 1, ADDFONT_EXTERNAL_FONT, NULL, TRUE);
    int dummy = 42;
    f->data_ptr = &dummy;
    f->data_size = sizeof(dummy);
    BYTE *data = NULL;
    size_t sz = 0;
    assert(host_font_cache_serialize(&data, &sz) == FALSE);
    assert(data == NULL);

    puts("PASS empty cache, missing value fallback, and memory-font guard");
}

static void test_large_cache_buffer_growth(void) {
    /* Generate > 256 KB cache to exercise NtQueryValueKey STATUS_BUFFER_OVERFLOW retry */
    reset_font_tree();
    reset_registry();
    char fam[32], full[64], file[160];
    for (int i = 0; i < 1200; i++) {
        snprintf(fam, sizeof(fam), "FontFamily_%04d", i);
        snprintf(full, sizeof(full), "FontFamily_%04d Regular", i);
        snprintf(file, sizeof(file), "\\??\\Z:\\System\\Library\\Fonts\\Supplemental\\FontFamily_%04d_LongName.ttc", i);
        add_test_face(fam, "", "Regular", full, file, (UINT)(i % 4), 0x40, 400, 1, ADDFONT_EXTERNAL_FONT, NULL, TRUE);
    }
    save_host_fonts_to_cache();
    assert(reg_blob_size > 256u * 1024u);

    reset_font_tree();
    reg_query_calls = 0;
    assert(load_host_fonts_from_cache() == TRUE);
    assert(reg_query_calls == 2); /* initial 256 KB probe + resized retry */
    assert(count_total_faces() == 1200);

    puts("PASS large cache (>256 KB) retries and loads all 1200 faces cleanly");
}

static void test_corrupt_payloads_rejected_atomically(void) {
    reset_font_tree();
    reset_registry();
    add_test_face("ValidA", "", "Regular", "ValidA", "\\??\\Z:\\a.ttf", 0, 0x40, 400, 1, ADDFONT_EXTERNAL_FONT, NULL, TRUE);
    add_test_face("ValidB", "", "Bold", "ValidB Bold", "\\??\\Z:\\b.ttf", 0, 0x20, 700, 1, ADDFONT_EXTERNAL_FONT, NULL, TRUE);
    BYTE *good = NULL;
    size_t good_size = 0;
    assert(host_font_cache_serialize(&good, &good_size) == TRUE);

    /* 1. Truncated at every possible boundary */
    for (size_t cut = 0; cut < good_size; cut++) {
        reset_font_tree();
        assert(host_font_cache_deserialize(good, cut) == FALSE);
        assert(count_total_faces() == 0);
    }

    /* 2. Bad magic, bad version, non-zero reserved */
    BYTE *bad = malloc(good_size + 4);
    assert(bad != NULL);
    memcpy(bad, good, good_size);
    bad[0] ^= 0xff;
    assert(host_font_cache_deserialize(bad, good_size) == FALSE);
    assert(count_total_faces() == 0);

    memcpy(bad, good, good_size);
    struct host_font_cache_header hdr;
    memcpy(&hdr, bad, sizeof(hdr));
    hdr.version = 99;
    memcpy(bad, &hdr, sizeof(hdr));
    assert(host_font_cache_deserialize(bad, good_size) == FALSE);

    /* 3. Trailing garbage bytes */
    memcpy(bad, good, good_size);
    memset(bad + good_size, 0, 4);
    assert(host_font_cache_deserialize(bad, good_size + 4) == FALSE);

    /* 4. Unaligned buffer pointer */
    memcpy(bad + 1, good, good_size);
    assert(host_font_cache_deserialize(bad + 1, good_size) == FALSE);

    /* 5. Missing NUL terminator in second face must NOT partially insert first face */
    memcpy(bad, good, good_size);
    bad[good_size - 4] = 'X';
    bad[good_size - 3] = 'X';
    bad[good_size - 2] = 'X';
    bad[good_size - 1] = 'X';
    reset_font_tree();
    assert(host_font_cache_deserialize(bad, good_size) == FALSE);
    assert(count_total_faces() == 0);

    free(bad);
    free(good);
    puts("PASS corrupt, truncated, unaligned, and non-terminated payloads rejected with zero partial mutations");
}

int main(void) {
    test_roundtrip_and_filtering();
    test_empty_and_missing_and_memory_font();
    test_large_cache_buffer_growth();
    test_corrupt_payloads_rejected_atomically();
    reset_font_tree();
    reset_registry();
    return 0;
}

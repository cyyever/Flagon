/* Exercise the real cache-selection helper with deterministic allocation failures. */
#include <dirent.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "util/list.h"

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #c); exit(1); } } while (0)
static void *live[64];
static size_t attempts, fail_at = (size_t)-1, live_count;
static unsigned directories;

static void remember(void *ptr) {
   if (!ptr) return;
   for (size_t i = 0; i < 64; i++) {
      if (!live[i]) { live[i] = ptr; live_count++; return; }
   }
   CHECK(false);
}
static void forget(void *ptr) {
   if (!ptr) return;
   for (size_t i = 0; i < 64; i++) {
      if (live[i] == ptr) { live[i] = NULL; live_count--; return; }
   }
   CHECK(false);
}
static bool fail_allocation(void) { return attempts++ == fail_at; }
static void *test_malloc(size_t size) {
   if (fail_allocation()) return NULL;
   void *ptr = malloc(size); remember(ptr); return ptr;
}
static void *test_calloc(size_t count, size_t size) {
   if (fail_allocation()) return NULL;
   void *ptr = calloc(count, size); remember(ptr); return ptr;
}
static void *test_realloc(void *ptr, size_t size) {
   if (fail_allocation()) return NULL;
   forget(ptr);
   void *replacement = realloc(ptr, size);
   remember(replacement ? replacement : ptr);
   return replacement;
}
static void test_free(void *ptr) { forget(ptr); free(ptr); }
static int test_asprintf(char **out, const char *format, ...) {
   if (fail_allocation()) { *out = NULL; return -1; }
   va_list args;
   va_start(args, format);
   int length = vasprintf(out, format, args);
   va_end(args);
   if (length >= 0) remember(*out);
   return length;
}
static DIR *test_opendir(const char *path) {
   DIR *dir = opendir(path);
   if (dir) directories++;
   return dir;
}
static int test_closedir(DIR *dir) { directories--; return closedir(dir); }

#define malloc test_malloc
#define calloc test_calloc
#define realloc test_realloc
#define free test_free
#define asprintf test_asprintf
#define opendir test_opendir
#define closedir test_closedir
#include "lru-production.h"
#undef malloc
#undef calloc
#undef realloc
#undef free
#undef asprintf
#undef opendir
#undef closedir

static bool regular(const char *path, const struct stat *sb, const char *name, size_t length) {
   (void)path; (void)name; (void)length;
   return S_ISREG(sb->st_mode);
}
int main(void) {
   char directory[] = "/private/tmp/flagon-mesa-lru.XXXXXX";
   CHECK(mkdtemp(directory));
   char file[512];
   CHECK(snprintf(file, sizeof(file), "%s/item", directory) > 0);
   int fd = open(file, O_CREAT | O_WRONLY, 0600);
   CHECK(fd >= 0);
   CHECK(write(fd, "cache", 5) == 5);
   CHECK(close(fd) == 0);

   struct list_head *list = choose_lru_file_matching(directory, regular);
   CHECK(list);
   size_t allocations = attempts;
   CHECK(allocations == 4); /* list, entry, short name, full path */
   free_lru_file_list(list);
   CHECK(!live_count && !directories);
   for (size_t failure = 0; failure < allocations; failure++) {
      attempts = 0;
      fail_at = failure;
      CHECK(!choose_lru_file_matching(directory, regular));
      CHECK(!live_count && !directories);
   }
   CHECK(unlink(file) == 0);
   fail_at = (size_t)-1;
   CHECK(!choose_lru_file_matching(directory, regular));
   CHECK(!live_count && !directories);
   CHECK(rmdir(directory) == 0);
   printf("PASS: Mesa LRU selection, four allocation failures, and empty directory\n");
   return 0;
}

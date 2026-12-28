#include "ArchiveIO.h"
#include <errno.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

// The macOS SDK ships libarchive.tbd without the development headers. Declare only
// the library ABI used below. The system library does the ZIP and CRC processing.
struct archive;
struct archive_entry;
extern struct archive *archive_read_new(void);
extern int archive_read_support_format_zip_seekable(struct archive *);
extern int archive_read_open_fd(struct archive *, int, size_t);
extern int archive_read_next_header(struct archive *, struct archive_entry **);
extern ssize_t archive_read_data(struct archive *, void *, size_t);
extern int archive_read_free(struct archive *);
extern const char *archive_entry_pathname(struct archive_entry *);
extern const char *archive_entry_pathname_utf8(struct archive_entry *);
extern int archive_entry_is_encrypted(struct archive_entry *);
extern mode_t archive_entry_filetype(struct archive_entry *);
extern int64_t archive_entry_size(struct archive_entry *);
extern struct archive_entry *archive_entry_new(void);
extern void archive_entry_set_pathname_utf8(struct archive_entry *, const char *);
extern void archive_entry_set_size(struct archive_entry *, int64_t);
extern void archive_entry_set_mtime(struct archive_entry *, time_t, long);
extern void archive_entry_set_filetype(struct archive_entry *, unsigned int);
extern void archive_entry_set_perm(struct archive_entry *, mode_t);
extern void archive_entry_free(struct archive_entry *);
extern struct archive *archive_write_new(void);
extern int archive_write_set_format_zip(struct archive *);
extern int archive_write_set_format_option(struct archive *, const char *, const char *, const char *);
extern int archive_write_set_bytes_per_block(struct archive *, int);
extern int archive_write_open_fd(struct archive *, int);
extern int archive_write_header(struct archive *, struct archive_entry *);
extern ssize_t archive_write_data(struct archive *, const void *, size_t);
extern int archive_write_finish_entry(struct archive *);
extern int archive_write_close(struct archive *);
extern int archive_write_free(struct archive *);
extern int archive_errno(struct archive *);

enum { chunk = 65536, endOfEntries = 1 };
struct BSZipWriter { struct archive *file; };

static int failure(struct archive *file) {
    int code = archive_errno(file);
    return code == ENOSPC ? ENOSPC : EIO;
}

BSZipWriter *BSOpenZip(int output) {
    BSZipWriter *writer = calloc(1, sizeof(BSZipWriter));
    if (writer == NULL) return NULL;
    writer->file = archive_write_new();
    if (writer->file && archive_write_set_format_zip(writer->file) == 0 &&
        // Set general-purpose flag 11 so other ZIP readers do not decode UTF-8 names as CP437.
        archive_write_set_format_option(writer->file, "zip", "hdrcharset", "UTF-8") == 0 &&
        archive_write_set_bytes_per_block(writer->file, 0) == 0 &&
        archive_write_open_fd(writer->file, output) == 0) return writer;
    if (writer->file) archive_write_free(writer->file);
    free(writer);
    return NULL;
}

int BSAppendFile(BSZipWriter *writer, int input, const char *name, BSCancelCheck cancelled) {
    if (!writer || !name || !*name || strchr(name, '/') || strchr(name, '\\')) return EINVAL;
    struct stat stat = {};
    if (fstat(input, &stat) || !S_ISREG(stat.st_mode)) return EINVAL;
    struct archive_entry *entry = archive_entry_new();
    if (!entry) return ENOMEM;
    archive_entry_set_pathname_utf8(entry, name);
    archive_entry_set_filetype(entry, S_IFREG);
    archive_entry_set_perm(entry, 0600);
    archive_entry_set_size(entry, stat.st_size);
    archive_entry_set_mtime(entry, stat.st_mtime, 0);
    int code = archive_write_header(writer->file, entry);
    archive_entry_free(entry);
    if (code != 0) return failure(writer->file);
    char data[chunk];
    int64_t copied = 0;
    for (;;) {
        if (cancelled && cancelled()) return ECANCELED;
        ssize_t n = read(input, data, sizeof data);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) return errno;
        if (n == 0) break;
        if (archive_write_data(writer->file, data, n) != n) return failure(writer->file);
        copied += n;
    }
    if (copied != stat.st_size) return EIO;
    return archive_write_finish_entry(writer->file) == 0 ? 0 : failure(writer->file);
}

int BSFinishZip(BSZipWriter *writer) {
    if (!writer) return EINVAL;
    int status = archive_write_close(writer->file) == 0 ? 0 : failure(writer->file);
    if (archive_write_free(writer->file) != 0 && status == 0) status = EIO;
    free(writer);
    return status;
}

static bool safeRelativePath(const char *path) {
    if (!path || !*path || *path == '/' || *path == '\\' || path[1] == ':') return false;
    while (*path) {
        size_t len = strcspn(path, "/\\");
        if (len == 2 && path[0] == '.' && path[1] == '.') return false;
        path += len;
        if (*path) path++;
    }
    return true;
}

// Validate central directory and entry streams without extracting any filenames.
// Expansion budget is checked both on declared lengths and actual decoded bytes.
int BSCheckZip(int input, uint64_t maxUncompressed, uint64_t *decodedBytes, BSCancelCheck cancelled) {
    const uint64_t capacity = maxUncompressed;
    struct archive *a = archive_read_new();
    if (!a) return ENOMEM;
    int result = EINVAL;
    if (archive_read_support_format_zip_seekable(a) != 0 || archive_read_open_fd(a, input, chunk) != 0) goto done;
    struct archive_entry *entry = NULL;
    char data[chunk];
    int entries = 0;
    bool regular = false;
    for (;;) {
        if (cancelled && cancelled()) { result = ECANCELED; break; }
        int status = archive_read_next_header(a, &entry);
        if (status == endOfEntries) {
            result = regular ? 0 : EINVAL;
            break;
        }
        if (status != 0 || !entry || archive_entry_is_encrypted(entry)) break;
        if (++entries > 65535) { result = EFBIG; break; }
        const char *path = archive_entry_pathname_utf8(entry);
        if (!safeRelativePath(path ? path : archive_entry_pathname(entry))) break;
        if (archive_entry_filetype(entry) == S_IFDIR) continue;
        if (archive_entry_filetype(entry) != S_IFREG) break;
        regular = true;
        int64_t expected = archive_entry_size(entry);
        if (expected < 0 || (uint64_t)expected > maxUncompressed) { result = EFBIG; break; }
        int64_t decoded = 0;
        for (;;) {
            if (cancelled && cancelled()) { result = ECANCELED; goto done; }
            ssize_t n = archive_read_data(a, data, sizeof data);
            if (n < 0) goto done;
            if (n == 0) break;
            if ((uint64_t)n > maxUncompressed) { result = EFBIG; goto done; }
            maxUncompressed -= n;
            decoded += n;
        }
        if (expected != decoded) break;
    }
done:
    archive_read_free(a);
    if (result == 0 && decodedBytes) *decodedBytes = capacity - maxUncompressed;
    return result;
}

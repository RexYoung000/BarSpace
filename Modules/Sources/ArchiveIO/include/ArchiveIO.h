#pragma once

#include <stdint.h>
#include <stdbool.h>

typedef bool (*BSCancelCheck)(void);

typedef struct BSZipWriter BSZipWriter;

/// Descriptors belong to the caller. No path from an input archive is ever opened.
BSZipWriter *BSOpenZip(int output);
int BSAppendFile(BSZipWriter *writer, int input, const char *name, BSCancelCheck cancelled);
int BSFinishZip(BSZipWriter *writer);
int BSCheckZip(int input, uint64_t maxUncompressed, uint64_t *decodedBytes, BSCancelCheck cancelled);

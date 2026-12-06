#ifndef NM_AUDIO_TAG_BRIDGE_H
#define NM_AUDIO_TAG_BRIDGE_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
char *NMTagRead(const char *path);
char *NMTagReadBinary(const char *path, uint8_t **coverOut, size_t *coverLengthOut);
char *NMTagWrite(const char *path, const char *json);
char *NMTagWriteBinary(const char *path, const char *json, const uint8_t *coverData, size_t coverLength, const char *coverMime);
void NMTagFree(char *value);
void NMTagFreeBytes(uint8_t *value);
#ifdef __cplusplus
}
#endif
#endif

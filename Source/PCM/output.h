// Private transport between this output device and the paired Sonata app.
// Only metadata and PCM for this device's output pass through the HAL.
#pragma once
#include <stdint.h>
enum { outputProperty='snop', beginOutput=1, nextOutput=2, endOutput=3,
       batchFrames=1024, keySize=32 };
typedef struct {
    uint8_t key[keySize];
    uint32_t session, operation;
} OutputRequest;
typedef struct {
    uint64_t lost;
    uint32_t late, longestMS;
} OutputStatus;
_Static_assert(sizeof(OutputRequest)==40 && sizeof(OutputStatus)==16,"Output protocol");

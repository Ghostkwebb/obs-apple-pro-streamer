#pragma once
#include <stdint.h>

#define CATAP_MAGIC 0x43415450u /* 'CATP' */
#define CATAP_MAX_FRAMES 8192u

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t frames;
    uint32_t channels;    /* Always 2 (interleaved stereo float32) */
    uint32_t sample_rate; /* e.g. 48000 */
} catap_packet_header_t;

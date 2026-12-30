// SPDX-License-Identifier: GPL-3.0-or-later
// rhythm_enc_test -- host harness for firmware/adpcma_enc.c. Usage:
//   cc -O1 -o /tmp/enc_test scripts/rhythm_enc_test.c
//   /tmp/enc_test <16-bit mono|stereo wav>        # raw int16 samples in
//   /tmp/enc_test --raw <raw s16le pcm file>      # bypass resampler entirely
//   /tmp/enc_test --self                          # long full-scale input (CI)
//
// Streams the source through the firmware encoder and writes the encoded
// ADPCM-A bytes to stdout.

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../firmware/adpcma_enc.c"

static int16_t rd16(const uint8_t *p) { return (int16_t)(p[0] | (p[1] << 8)); }
static uint32_t rd32(const uint8_t *p)
{ return p[0] | (p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }

static int g_targets_only;
static void drain(adpcm_enc *e)
{
    if (!g_targets_only)
        fwrite(e->out, 1, e->out_n, stdout);
}

static void dump_target(void *ctx, int32_t t12)
{
    (void)ctx;
    uint8_t b[2] = { (uint8_t)(t12 & 0xFF), (uint8_t)((t12 >> 8) & 0xFF) };
    fwrite(b, 1, 2, stdout);
}

// The decoder as jt10_adpcm.v runs it: a 12-bit accumulator that wraps.
static int32_t dec_x, dec_step;
static int32_t decode(int nib)
{
    int32_t inc = ADPCMA_INC[dec_step * 8 + (nib & 7)];
    dec_x += (nib & 8) ? -inc : inc;
    dec_x = ((dec_x + 2048) & 4095) - 2048;
    dec_step += STEP_ADAPT[nib & 7];
    dec_step = dec_step < 0 ? 0 : dec_step > 48 ? 48 : dec_step;
    return dec_x;
}

static int32_t want[8];
static int     want_n;
static void keep_target(void *ctx, int32_t t) { (void)ctx; want[want_n++ & 7] = t; }

// A square wave at the rails, long enough to pass 65536 source samples: the
// flush must end, the length must be right and the decoder -- wrapping -- must
// never sit on the opposite rail once a plateau has settled.
static int self_test(void)
{
    const uint32_t n = 150000, half = 400;
    adpcm_enc e;
    adpcm_enc_init(&e, 44100);
    e.on_target = keep_target;
    uint32_t bytes = 0, bad = 0, since = 0;
    int32_t last = 0;
    for (uint32_t i = 0; i <= n; i++) {
        int flushing = i == n;
        for (int guard = 0;; guard++) {
            uint32_t got = flushing ? adpcm_enc_flush(&e)
                                    : adpcm_enc_push(&e, (i / half) & 1 ? 32767 : -32768);
            for (uint32_t b = 0; b < e.out_n; b++, bytes++) {
                for (int k = 4; k >= 0; k -= 4) {
                    int32_t x = decode(e.out[b] >> k);
                    since = e.last_target == last ? since + 1 : 0;
                    last = e.last_target;
                    if (!flushing && since > 60 && (x < 0) != (last < 0))
                        bad++;
                }
            }
            if (!flushing || !got)
                break;
            if (guard > 200) {
                printf("FAIL flush does not end\n");
                return 1;
            }
        }
    }
    uint32_t expect = (uint32_t)((uint64_t)n * 65536 / e.ratio / 2);
    printf("%u samples -> %u bytes (about %u), %u wrapped\n", n, bytes, expect, bad);
    if (bad || (bytes & 255) || bytes < expect || bytes > expect + 257) {
        printf("FAIL\n");
        return 1;
    }
    printf("PASS rhythm_enc_test\n");
    return 0;
}

int main(int argc, char **argv)
{
    if (argc == 2 && !strcmp(argv[1], "--self"))
        return self_test();
    if (argc < 2) {
        fprintf(stderr, "usage: %s [--raw] <file>\n", argv[0]);
        return 2;
    }
    int want_targets = !strcmp(argv[1], "--targets");
    int want_raw = !strcmp(argv[1], "--raw");
    adpcm_enc e;
    adpcm_enc_init(&e, 44100);
    if (want_targets) {
        e.on_target = dump_target;
        e.cb_ctx = 0;
        g_targets_only = 1;
    }

    FILE *f = fopen(argv[argc - 1], "rb");
    if (!f) {
        perror(argv[argc - 1]);
        return 1;
    }
    if (want_raw) {
        // --raw: s16le samples at the output rate; pretend the source rate
        // matches so the resampler degenerates to passthrough.
        e.ratio = 0x10000;
        int c;
        while ((c = getc(f)) != EOF) {
            int c2 = getc(f);
            if (c2 == EOF)
                break;
            if (adpcm_enc_push(&e, (int16_t)(c | (c2 << 8))))
                drain(&e);
        }
    } else {
        // WAV: RIFF walk for fmt + data, int16 mono/stereo.
        uint8_t hdr[12];
        if (fread(hdr, 1, 12, f) != 12 || memcmp(hdr, "RIFF", 4) ||
            memcmp(hdr + 8, "WAVE", 4)) {
            fprintf(stderr, "not a RIFF/WAVE file\n");
            return 1;
        }
        uint32_t rate = 0, dlen = 0;
        uint16_t ch = 0, bits = 0;
        for (;;) {
            uint8_t chdr[8];
            if (fread(chdr, 1, 8, f) != 8)
                break;
            uint32_t sz = rd32(chdr + 4);
            if (!memcmp(chdr, "fmt ", 4)) {
                uint8_t fmt[16];
                if (fread(fmt, 1, 16, f) != 16)
                    return 1;
                ch = (uint16_t)rd16(fmt + 2);
                rate = rd32(fmt + 4);
                bits = (uint16_t)rd16(fmt + 14);
                if (sz > 16)
                    fseek(f, sz - 16, SEEK_CUR);
            } else if (!memcmp(chdr, "data", 4)) {
                dlen = sz;
                break;
            } else {
                fseek(f, sz, SEEK_CUR);
            }
        }
        if (!rate || !dlen || bits != 16 || (ch != 1 && ch != 2)) {
            fprintf(stderr, "need 16-bit PCM mono/stereo, got ch=%d bits=%d\n",
                    ch, bits);
            return 1;
        }
        adpcm_enc_init(&e, rate);
        if (want_targets) {
            e.on_target = dump_target;
            e.cb_ctx = 0;
        }
        uint8_t buf[4096];
        while (dlen) {
            uint32_t n = dlen > sizeof buf ? sizeof buf : dlen;
            n -= n % (2 * ch);
            if (fread(buf, 1, n, f) != n)
                return 1;
            dlen -= n;
            for (uint32_t i = 0; i + 2 * ch <= n; i += 2 * ch) {
                int32_t s = rd16(buf + i);
                if (ch == 2)
                    s = (s + rd16(buf + i + 2)) / 2;
                if (adpcm_enc_push(&e, (int16_t)s))
                    drain(&e);
            }
        }
    }
    fclose(f);
    while (adpcm_enc_flush(&e))
        drain(&e);
    return 0;
}

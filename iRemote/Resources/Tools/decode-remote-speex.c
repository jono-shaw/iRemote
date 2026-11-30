// decode-remote-speex.c
//
// Decodes Speex wideband frames from a Siri Remote A1513 (PID 0x0266)
// to a 16 kHz mono WAV. The A1513 does not send Opus: each 82-byte
// voice notification on ATT handle 0x0023 carries one 70-byte Speex
// wideband frame (20 ms, 320 samples).
//
// Input format (same framing as decode-remote-opus.c):
//   Repeated <u16 BE frame_length><speex_frame>
//
// Build:
//   clang Tools/decode-remote-speex.c -lspeex -I/opt/homebrew/include \
//     -L/opt/homebrew/lib -o /tmp/decode-remote-speex
//
// Run:
//   /tmp/decode-remote-speex /tmp/iremote-remote-speex.bin /tmp/iremote-remote.wav

#include <speex/speex.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SAMPLE_RATE 16000
#define CHANNELS 1
#define MAX_FRAME_BYTES 4096
#define MAX_FRAME_PCM 640

static void put_u16_le(FILE *f, uint16_t v) {
    unsigned char b[2] = { (unsigned char)(v & 0xff), (unsigned char)((v >> 8) & 0xff) };
    fwrite(b, 1, 2, f);
}

static void put_u32_le(FILE *f, uint32_t v) {
    unsigned char b[4] = {
        (unsigned char)(v & 0xff),
        (unsigned char)((v >> 8) & 0xff),
        (unsigned char)((v >> 16) & 0xff),
        (unsigned char)((v >> 24) & 0xff)
    };
    fwrite(b, 1, 4, f);
}

static void write_wav_header(FILE *f, uint32_t sample_count) {
    uint32_t data_bytes = sample_count * CHANNELS * 2;
    fwrite("RIFF", 1, 4, f);
    put_u32_le(f, 36 + data_bytes);
    fwrite("WAVE", 1, 4, f);
    fwrite("fmt ", 1, 4, f);
    put_u32_le(f, 16);
    put_u16_le(f, 1);
    put_u16_le(f, CHANNELS);
    put_u32_le(f, SAMPLE_RATE);
    put_u32_le(f, SAMPLE_RATE * CHANNELS * 2);
    put_u16_le(f, CHANNELS * 2);
    put_u16_le(f, 16);
    fwrite("data", 1, 4, f);
    put_u32_le(f, data_bytes);
}

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "usage: %s <speex-frames.bin> <out.wav>\n", argv[0]);
        return 2;
    }

    FILE *in = fopen(argv[1], "rb");
    if (!in) {
        perror("open input");
        return 1;
    }

    FILE *tmp = tmpfile();
    if (!tmp) {
        perror("tmpfile");
        fclose(in);
        return 1;
    }

    void *dec = speex_decoder_init(speex_lib_get_mode(SPEEX_MODEID_WB));
    if (!dec) {
        fprintf(stderr, "speex_decoder_init failed\n");
        fclose(in);
        fclose(tmp);
        return 1;
    }

    int enhancement = 1;
    speex_decoder_ctl(dec, SPEEX_SET_ENH, &enhancement);
    int frame_size = 0;
    speex_decoder_ctl(dec, SPEEX_GET_FRAME_SIZE, &frame_size);
    if (frame_size <= 0 || frame_size > MAX_FRAME_PCM) {
        frame_size = 320;
    }

    SpeexBits bits;
    speex_bits_init(&bits);

    unsigned char lenbuf[2];
    unsigned char frame[MAX_FRAME_BYTES];
    spx_int16_t pcm[MAX_FRAME_PCM];

    int total = 0;
    int ok = 0;
    int failed = 0;
    uint32_t samples = 0;

    while (fread(lenbuf, 1, 2, in) == 2) {
        int len = ((int)lenbuf[0] << 8) | (int)lenbuf[1];
        if (len <= 0 || len > MAX_FRAME_BYTES) {
            fprintf(stderr, "bad frame length %d at frame %d\n", len, total + 1);
            break;
        }
        if (fread(frame, 1, len, in) != (size_t)len) break;
        total++;

        speex_bits_read_from(&bits, (char *)frame, len);
        int status = speex_decode_int(dec, &bits, pcm);
        if (status == 0) {
            ok++;
        } else {
            // Corrupt frame or early end-of-stream marker: let the
            // decoder conceal it so timing stays intact.
            speex_decode_int(dec, NULL, pcm);
            failed++;
            if (failed <= 5) {
                fprintf(stderr, "frame %d len=%d: speex status %d\n", total, len, status);
            }
        }
        fwrite(pcm, sizeof(spx_int16_t), frame_size, tmp);
        samples += (uint32_t)frame_size;
    }

    FILE *out = fopen(argv[2], "wb");
    if (!out) {
        perror("open output");
        speex_bits_destroy(&bits);
        speex_decoder_destroy(dec);
        fclose(in);
        fclose(tmp);
        return 1;
    }

    write_wav_header(out, samples);
    rewind(tmp);
    unsigned char copybuf[8192];
    size_t n = 0;
    while ((n = fread(copybuf, 1, sizeof(copybuf), tmp)) > 0) {
        fwrite(copybuf, 1, n, out);
    }

    fprintf(stderr, "frames=%d decoded=%d failed=%d duration=%.2fs output=%s\n",
            total, ok, failed, (double)samples / SAMPLE_RATE, argv[2]);

    speex_bits_destroy(&bits);
    speex_decoder_destroy(dec);
    fclose(in);
    fclose(tmp);
    fclose(out);
    return ok > 0 ? 0 : 1;
}

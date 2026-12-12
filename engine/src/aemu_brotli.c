/* Brotli decompression for OTA payloads (system.new.dat.br), built on the vendored reference decoder. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <brotli/decode.h>

int aemu_brotli_decompress_file(const char *input, const char *output) {
    if (!input || !output) return -1;
    FILE *in = fopen(input, "rb");
    if (!in) return -2;
    FILE *out = fopen(output, "wb");
    if (!out) { fclose(in); return -3; }
    BrotliDecoderState *state = BrotliDecoderCreateInstance(NULL, NULL, NULL);
    if (!state) { fclose(in); fclose(out); return -4; }
    uint8_t inbuf[65536];
    uint8_t outbuf[65536];
    size_t available_in = 0;
    const uint8_t *next_in = inbuf;
    BrotliDecoderResult result = BROTLI_DECODER_RESULT_NEEDS_MORE_INPUT;
    int status = 0;
    int atEndOfInput = 0;
    while (1) {
        if (available_in == 0 && !atEndOfInput) {
            available_in = fread(inbuf, 1, sizeof(inbuf), in);
            next_in = inbuf;
            if (available_in == 0) atEndOfInput = 1;
        }
        /* A full output buffer is not the end of the stream: call again with the bytes that are
           still pending, even when the input file has no more data to give. */
        size_t available_out = sizeof(outbuf);
        uint8_t *next_out = outbuf;
        result = BrotliDecoderDecompressStream(state, &available_in, &next_in,
                                               &available_out, &next_out, NULL);
        size_t produced = sizeof(outbuf) - available_out;
        if (produced && fwrite(outbuf, 1, produced, out) != produced) { status = -6; break; }
        if (result == BROTLI_DECODER_RESULT_SUCCESS) break;
        if (result == BROTLI_DECODER_RESULT_ERROR) { status = -7; break; }
        if (result == BROTLI_DECODER_RESULT_NEEDS_MORE_INPUT && available_in == 0 && atEndOfInput) {
            status = -5;
            break;
        }
    }
    BrotliDecoderDestroyInstance(state);
    fclose(in);
    fclose(out);
    return status;
}

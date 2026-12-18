#ifndef SNOOP_STREAM_H
#define SNOOP_STREAM_H
#ifdef __cplusplus
extern "C" {
#endif

/// Describes a media file or web address as JSON:
/// {"format":"matroska,webm","duration":5400.1,"bitrate":8000000,
///  "video":{"codec":"hevc","width":3840,"height":2160,"fps":23.976},
///  "audio":[{"codec":"ac3","channels":6,"lang":"eng","title":"…","default":1}],
///  "subtitles":1}
/// `headers` is extra HTTP headers ("Referer: …\r\n") for web addresses, or NULL.
/// Returns NULL if it can't be opened. Free with snoop_stream_free.
char *snoop_probe(const char *input, const char *headers);

enum {
    SNOOP_AUDIO_ORIGINAL = 0,   ///< copy the sound as it is
    SNOOP_AUDIO_STEREO = 1,     ///< mix down to stereo AAC
};

typedef struct {
    const char *input;          ///< path or http(s) URL
    const char *headers;        ///< extra HTTP headers, or NULL
    double start;               ///< start position, seconds
    int audio_number;           ///< which audio track (0 = first), -1 = none
    int audio_mode;             ///< SNOOP_AUDIO_*
    int audio_bitrate;          ///< for stereo, bits per second (0 = 192 kb/s)
    double *actual_start;       ///< out: where the stream really starts (the keyframe before `start`), seconds
} SnoopStreamOptions;

/// Receives the MPEG-TS bytes. Return the count written, or a negative value to stop.
typedef int (*SnoopWriteFn)(void *ctx, const unsigned char *data, int size);

/// Streams `input` as MPEG-TS (video copied, audio copied or mixed to stereo)
/// into `write` until the end, an error, *cancel != 0 or `write` refusing more.
/// Returns 0 at the end of the file, 1 if stopped, negative on error (message in `error`).
int snoop_stream(const SnoopStreamOptions *options, SnoopWriteFn write, void *ctx,
                 volatile int *cancel, char *error, int error_size);

void snoop_stream_free(char *p);

#ifdef __cplusplus
}
#endif
#endif

#ifndef ORT_SPEAKER_H
#define ORT_SPEAKER_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct OrtSpeakerHandle OrtSpeakerHandle;

OrtSpeakerHandle *ort_speaker_create(
    const char *model_path,
    int intra_threads,
    char *err_buf,
    size_t err_buf_len
);

int ort_speaker_run(
    OrtSpeakerHandle *handle,
    const float *feats,
    int64_t num_frames,
    int64_t num_mels,
    float *out_emb,
    int64_t max_emb_len,
    int64_t *out_emb_len,
    char *err_buf,
    size_t err_buf_len
);

void ort_speaker_destroy(OrtSpeakerHandle *handle);

#ifdef __cplusplus
}
#endif

#endif

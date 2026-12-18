#include "ort_speaker.h"

#include <onnxruntime_c_api.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct OrtSpeakerHandle {
    const OrtApi *api;
    OrtEnv *env;
    OrtSessionOptions *opts;
    OrtSession *session;
    OrtMemoryInfo *mem_info;
};

static void set_err(const OrtApi *api, OrtStatus *st, char *buf, size_t len) {
    if (!buf || len == 0) {
        if (st && api) api->ReleaseStatus(st);
        return;
    }
    if (st && api) {
        const char *msg = api->GetErrorMessage(st);
        snprintf(buf, len, "%s", msg ? msg : "onnxruntime error");
        api->ReleaseStatus(st);
    } else {
        buf[0] = '\0';
    }
}

OrtSpeakerHandle *ort_speaker_create(
    const char *model_path,
    int intra_threads,
    char *err_buf,
    size_t err_buf_len
) {
    if (err_buf && err_buf_len > 0) err_buf[0] = '\0';
    if (!model_path || model_path[0] == '\0') {
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "empty model path");
        return NULL;
    }

    const OrtApiBase *base = OrtGetApiBase();
    if (!base) {
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "OrtGetApiBase returned NULL");
        return NULL;
    }
    const OrtApi *api = base->GetApi(ORT_API_VERSION);
    if (!api) {
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "GetApi failed");
        return NULL;
    }

    OrtSpeakerHandle *h = (OrtSpeakerHandle *)calloc(1, sizeof(OrtSpeakerHandle));
    if (!h) return NULL;
    h->api = api;

    OrtStatus *st = api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "vd_speaker", &h->env);
    if (st) { set_err(api, st, err_buf, err_buf_len); ort_speaker_destroy(h); return NULL; }

    st = api->CreateSessionOptions(&h->opts);
    if (st) { set_err(api, st, err_buf, err_buf_len); ort_speaker_destroy(h); return NULL; }

    if (intra_threads > 0) {
        st = api->SetIntraOpNumThreads(h->opts, intra_threads);
        if (st) { api->ReleaseStatus(st); }
    }
    st = api->SetInterOpNumThreads(h->opts, 1);
    if (st) { api->ReleaseStatus(st); }

    st = api->SetSessionGraphOptimizationLevel(h->opts, ORT_ENABLE_ALL);
    if (st) { api->ReleaseStatus(st); }

    st = api->CreateSession(h->env, model_path, h->opts, &h->session);
    if (st) { set_err(api, st, err_buf, err_buf_len); ort_speaker_destroy(h); return NULL; }

    st = api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &h->mem_info);
    if (st) { set_err(api, st, err_buf, err_buf_len); ort_speaker_destroy(h); return NULL; }

    return h;
}

int ort_speaker_run(
    OrtSpeakerHandle *h,
    const float *feats,
    int64_t num_frames,
    int64_t num_mels,
    float *out_emb,
    int64_t max_emb_len,
    int64_t *out_emb_len,
    char *err_buf,
    size_t err_buf_len
) {
    if (err_buf && err_buf_len > 0) err_buf[0] = '\0';
    if (out_emb_len) *out_emb_len = 0;
    if (!h || !h->api || !h->session || !feats || num_frames <= 0 || num_mels <= 0 || !out_emb || max_emb_len <= 0) {
        return -1;
    }

    const OrtApi *api = h->api;
    int64_t shape[3] = {1, num_frames, num_mels};
    size_t byte_len = (size_t)(num_frames * num_mels) * sizeof(float);

    OrtValue *input_tensor = NULL;
    OrtStatus *st = api->CreateTensorWithDataAsOrtValue(
        h->mem_info,
        (void *)feats,
        byte_len,
        shape,
        3,
        ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
        &input_tensor
    );
    if (st) { set_err(api, st, err_buf, err_buf_len); return -2; }

    const char *input_names[1] = {"feats"};
    const char *output_names[1] = {"embs"};
    OrtValue *output_tensor = NULL;

    st = api->Run(
        h->session,
        NULL,
        input_names,
        (const OrtValue *const *)&input_tensor,
        1,
        output_names,
        1,
        &output_tensor
    );
    api->ReleaseValue(input_tensor);
    if (st) { set_err(api, st, err_buf, err_buf_len); return -3; }

    OrtTensorTypeAndShapeInfo *info = NULL;
    st = api->GetTensorTypeAndShape(output_tensor, &info);
    if (st) {
        api->ReleaseValue(output_tensor);
        set_err(api, st, err_buf, err_buf_len);
        return -4;
    }

    size_t elem_count = 0;
    st = api->GetTensorShapeElementCount(info, &elem_count);
    api->ReleaseTensorTypeAndShapeInfo(info);
    if (st) {
        api->ReleaseValue(output_tensor);
        set_err(api, st, err_buf, err_buf_len);
        return -5;
    }

    float *raw_out = NULL;
    st = api->GetTensorMutableData(output_tensor, (void **)&raw_out);
    if (st || !raw_out) {
        api->ReleaseValue(output_tensor);
        set_err(api, st, err_buf, err_buf_len);
        return -6;
    }

    int64_t copy_n = (int64_t)elem_count;
    if (copy_n > max_emb_len) copy_n = max_emb_len;
    memcpy(out_emb, raw_out, (size_t)copy_n * sizeof(float));
    if (out_emb_len) *out_emb_len = copy_n;

    api->ReleaseValue(output_tensor);
    return 0;
}

void ort_speaker_destroy(OrtSpeakerHandle *h) {
    if (!h) return;
    if (h->api) {
        if (h->mem_info) h->api->ReleaseMemoryInfo(h->mem_info);
        if (h->session) h->api->ReleaseSession(h->session);
        if (h->opts) h->api->ReleaseSessionOptions(h->opts);
        if (h->env) h->api->ReleaseEnv(h->env);
    }
    free(h);
}

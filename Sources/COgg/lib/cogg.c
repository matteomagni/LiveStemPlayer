#include "cogg.h"

#include <stdio.h>
#include <stdlib.h>

#include <opusfile.h>
#define OV_EXCLUDE_STATIC_CALLBACKS
#include <vorbis/vorbisfile.h>

struct COggReader {
    OggOpusFile *opus;      /* NULL se il file e' Vorbis */
    OggVorbis_File vorbis;
    int channels;
    int sample_rate;
};

static int is_open_failure(const char *path) {
    FILE *file = fopen(path, "rb");
    if (file == NULL) return 1;
    fclose(file);
    return 0;
}

COggReader *cogg_open(const char *path, int *error) {
    COggReader *reader;
    int opus_error = 0;
    int vorbis_error;

    *error = COGG_ERR_OPEN;
    if (is_open_failure(path)) return NULL;
    reader = calloc(1, sizeof(*reader));
    if (reader == NULL) return NULL;

    reader->opus = op_open_file(path, &opus_error);
    if (reader->opus != NULL) {
        reader->channels = op_channel_count(reader->opus, 0);
        reader->sample_rate = 48000;
        return reader;
    }

    vorbis_error = ov_fopen(path, &reader->vorbis);
    if (vorbis_error == 0) {
        const vorbis_info *info = ov_info(&reader->vorbis, 0);
        reader->channels = info->channels;
        reader->sample_rate = (int)info->rate;
        return reader;
    }

    *error = (opus_error == OP_ENOTFORMAT && vorbis_error == OV_ENOTVORBIS)
        ? COGG_ERR_FORMAT : COGG_ERR_DAMAGED;
    free(reader);
    return NULL;
}

int cogg_channels(const COggReader *reader) {
    return reader->channels;
}

int cogg_sample_rate(const COggReader *reader) {
    return reader->sample_rate;
}

/* Un buco nei dati (OP_HOLE, OV_HOLE) e' un errore: saltarlo sposterebbe
   lo stem rispetto agli altri. */
int cogg_read(COggReader *reader, float *samples, int max_frames) {
    if (reader->opus != NULL) {
        int link = 0;
        int frames = op_read_float(reader->opus, samples, max_frames * reader->channels, &link);
        if (frames < 0) return COGG_ERR_DAMAGED;
        if (frames > 0 && op_channel_count(reader->opus, link) != reader->channels) return COGG_ERR_CHANGED;
        return frames;
    } else {
        float **pcm = NULL;
        int link = 0;
        long frames = ov_read_float(&reader->vorbis, &pcm, max_frames, &link);
        const vorbis_info *info;
        long i;
        int channel;
        if (frames < 0) return COGG_ERR_DAMAGED;
        if (frames == 0) return 0;
        info = ov_info(&reader->vorbis, link);
        if (info->channels != reader->channels || info->rate != reader->sample_rate) return COGG_ERR_CHANGED;
        for (channel = 0; channel < reader->channels; channel++) {
            for (i = 0; i < frames; i++) {
                samples[i * reader->channels + channel] = pcm[channel][i];
            }
        }
        return (int)frames;
    }
}

void cogg_close(COggReader *reader) {
    if (reader == NULL) return;
    if (reader->opus != NULL) op_free(reader->opus);
    else ov_clear(&reader->vorbis);
    free(reader);
}

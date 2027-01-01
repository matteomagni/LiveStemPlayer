#ifndef COGG_H
#define COGG_H

/* Lettura di file ogg, Vorbis o Opus, come campioni float interlacciati.
   Il codec si riconosce dal contenuto, non dall'estensione. */

#ifdef __cplusplus
extern "C" {
#endif

typedef struct COggReader COggReader;

/* il file non si apre */
#define COGG_ERR_OPEN (-1)
/* non e' ogg Vorbis ne' ogg Opus */
#define COGG_ERR_FORMAT (-2)
/* dati danneggiati o mancanti */
#define COGG_ERR_DAMAGED (-3)
/* canali o frequenza cambiano a meta' file */
#define COGG_ERR_CHANGED (-4)

/* NULL se fallisce, con il motivo in *error. */
COggReader *cogg_open(const char *path, int *error);
int cogg_channels(const COggReader *reader);
/* Per Opus sempre 48000. */
int cogg_sample_rate(const COggReader *reader);
/* Frame letti in `samples` (capacita': max_frames * canali), 0 a fine file,
   un codice COGG_ERR_* in caso di errore. */
int cogg_read(COggReader *reader, float *samples, int max_frames);
void cogg_close(COggReader *reader);

#ifdef __cplusplus
}
#endif

#endif

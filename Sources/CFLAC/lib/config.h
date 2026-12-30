/* Configurazione minima per LiveStemPlayer: C puro, senza Ogg. */
#define PACKAGE_VERSION "1.4.3"
#define FLAC__NO_ASM 1
#define FLAC__HAS_OGG 0
#define HAVE_FSEEKO 1
#define HAVE_LROUND 1
#define HAVE_STDINT_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_BSWAP16 1
#define HAVE_BSWAP32 1
#define CPU_IS_BIG_ENDIAN 0
#define CPU_IS_LITTLE_ENDIAN 1
#ifndef __STDC_FORMAT_MACROS
#define __STDC_FORMAT_MACROS
#endif

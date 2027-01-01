# LiveStemPlayer

A description of this package.

## Scalette

Ogni liveset può avere la sua scaletta. Il menu col nome della scaletta permette di sceglierne
un'altra, crearla, duplicarla, rinominarla o eliminarla; "+ Brano" aggiunge gli stempack.
I brani si riordinano trascinandoli e la ✕ li toglie dalla scaletta senza cancellare i file.

Le scalette stanno in `scalette.json`, dentro la cartella StemPacks. Uno stempack nuovo
nella cartella entra da solo in fondo alla scaletta attiva.

## Importare file ogg

"Importa stempack..." accetta anche i file ogg, sia Vorbis sia Opus (`.ogg`, `.oga`, `.opus`),
mono o stereo, e li converte in WAV dentro lo stempack. I file originali non vengono toccati.

## Separazione in stem

"Separa in stem..." (menu "+ Brano" della Scaletta) chiede un brano e un titolo, e crea uno
stempack a 4 tracce (drums, bass, other, vocals sui canali 1-4) con il modello BS-RoFormer SW.

La prima build con `build_and_run.sh` prepara Python e modello accanto all'app
(`StemSeparation/`): serve [Python 3.11.9](https://www.python.org/downloads/release/python-3119/)
installato. Il modello, circa 700 MB, viene scaricato solo se non e' gia' sul Mac.

I pesi del modello non hanno una licenza dichiarata: vanno bene per uso
personale, da chiarire prima di distribuire l'app.

#!/usr/bin/env bash
# Prepara i componenti di "Separa in stem..." dentro l'app: Python, modello
# BS-RoFormer SW e separa4.py. Lo chiama build_and_run.sh a ogni build; dopo
# la prima volta copia solo separa4.py.
# Uso: Tools/prepara_separazione.sh cartella_StemSeparation
set -euo pipefail

BASE="${1:?Uso: prepara_separazione.sh cartella}"
PYTHON="${PYTHON:-python3.11}"
MODEL="roformer-model-bs-roformer-sw-by-jarredou"
CKPT_NAME="BS-Rofo-SW-Fixed.ckpt"
CKPT_SHA="24e7d35ee9c64415673d3fd33e06a67cac2c103c5df6267ba1576459c775916e"
CKPT="$BASE/models/$MODEL/$CKPT_NAME"
VPY="$BASE/venv/bin/python"
STAMP="$BASE/.pronto-1"      # cambiare il numero se cambiano le versioni

mkdir -p "$BASE/models/$MODEL"
cp "$(dirname "$0")/separa4.py" "$BASE/separa4.py"
[[ -f "$STAMP" && -x "$VPY" && -f "$CKPT" ]] && exit 0

command -v "$PYTHON" >/dev/null || {
  echo "Serve Python 3.11: https://www.python.org/downloads/release/python-3119/"
  exit 1
}

echo "Separazione in stem: installo i componenti Python (solo la prima volta)..."
[[ -x "$VPY" ]] || "$PYTHON" -m venv "$BASE/venv"
# torch 2.2.2 e' l'ultima versione per Mac Intel e richiede numpy 1.x
"$VPY" -m pip install --quiet --disable-pip-version-check \
  "torch==2.2.2" "numpy<2" certifi "bs-roformer-infer==0.1.5"

is_good_ckpt() { [[ -f "$1" ]] && [[ "$(shasum -a 256 "$1" | cut -d' ' -f1)" == "$CKPT_SHA" ]]; }

if ! is_good_ckpt "$CKPT"; then
  rm -f "$CKPT"
  # Se il modello e' gia' su questo Mac lo riusa invece di riscaricarlo.
  while IFS= read -r found; do
    if is_good_ckpt "$found"; then
      echo "Separazione in stem: riuso il modello in $found"
      # -c: clone APFS, non occupa altro spazio
      cp -c "$found" "$CKPT" 2>/dev/null || cp "$found" "$CKPT"
      break
    fi
  done < <(mdfind "kMDItemFSName == '$CKPT_NAME'" 2>/dev/null || true)
fi
if [[ ! -f "$CKPT" ]]; then
  echo "Separazione in stem: scarico il modello (circa 700 MB)..."
  # Il Python di python.org non usa i certificati di sistema
  SSL_CERT_FILE="${SSL_CERT_FILE:-$("$VPY" -m certifi)}"; export SSL_CERT_FILE
  "$VPY" -m bs_roformer.download --model "$MODEL" --output-dir "$BASE/models"
fi
is_good_ckpt "$CKPT" || { echo "Modello non scaricato correttamente."; exit 1; }
touch "$STAMP"
echo "Separazione in stem: pronta."

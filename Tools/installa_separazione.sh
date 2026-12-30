#!/usr/bin/env bash
# Installa i componenti per "Separa in stem..." (Python + modello BS-RoFormer SW).
# Uso: Tools/installa_separazione.sh [cartella]   (predefinita: ~/LiveStemSeparation)
# Serve Python 3.11: https://www.python.org/downloads/release/python-3119/
set -euo pipefail

BASE="${1:-$HOME/LiveStemSeparation}"
PYTHON="${PYTHON:-python3.11}"
MODEL="roformer-model-bs-roformer-sw-by-jarredou"
CKPT="$BASE/models/$MODEL/BS-Rofo-SW-Fixed.ckpt"
VPY="$BASE/venv/bin/python"

command -v "$PYTHON" >/dev/null || {
  echo "Serve Python 3.11: https://www.python.org/downloads/release/python-3119/"
  exit 1
}

mkdir -p "$BASE/models"
echo "== Componenti Python"
[[ -x "$VPY" ]] || "$PYTHON" -m venv "$BASE/venv"
# torch 2.2.2 e' l'ultima versione per Mac Intel e richiede numpy 1.x
"$VPY" -m pip install --quiet --upgrade pip
"$VPY" -m pip install --quiet "torch==2.2.2" "numpy<2" certifi "bs-roformer-infer==0.1.5"

if [[ ! -f "$CKPT" ]]; then
  echo "== Modello (circa 700 MB)"
  # Il Python di python.org non usa i certificati di sistema
  SSL_CERT_FILE="${SSL_CERT_FILE:-$("$VPY" -m certifi)}"; export SSL_CERT_FILE
  "$VPY" -m bs_roformer.download --model "$MODEL" --output-dir "$BASE/models"
fi
[[ -f "$CKPT" ]] || { echo "Modello non scaricato: riprova."; exit 1; }
echo "Pronto: $BASE"

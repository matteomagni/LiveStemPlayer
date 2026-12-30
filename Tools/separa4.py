#!/usr/bin/env python3
"""Separa un brano in 4 stem (drums, bass, other, vocals) con BS-RoFormer SW.

Uso:
  venv/bin/python separa4.py brano.wav cartella_uscita [--overlap 0.15] [--models models]

"other" e' la somma di other + chitarra + piano del modello. Rispetto al
comando del pacchetto: blocchi meno sovrapposti, nessun blocco sprecato sui
bordi, meno memoria, avanzamento e tempo residuo a ogni blocco.
"""
import argparse, inspect, pathlib, subprocess, sys, tempfile, time, warnings
warnings.filterwarnings("ignore")
import numpy as np
import soundfile as sf
import torch
import yaml
import bs_roformer
from bs_roformer.bs_roformer import BSRoformer

SR = 44100
CHUNK = 588800                      # 13,35 s: la lunghezza prevista dal modello
SLUG = "roformer-model-bs-roformer-sw-by-jarredou"
# Il numero decide il canale: l'app assegna i file in ordine alfabetico.
OUT = {"1 drums": ["drums"], "2 bass": ["bass"],
       "3 other": ["other", "guitar", "piano"], "4 vocals": ["vocals"]}


def in_groups(module, size):
    """Esegue il modulo a gruppi sulla dimensione batch: stesso risultato, meno RAM."""
    original = module.forward

    def forward(x, value_residual=None):
        # Il secondo valore restituito (value residual) non e' usato dal modello SW.
        out = torch.empty_like(x)
        for i in range(0, x.shape[0], size):
            out[i:i + size] = original(x[i:i + size])[0]
        return out, None

    module.forward = forward


def load_model(ckpt):
    cfg_path = pathlib.Path(bs_roformer.__file__).parent / "configs" / "BS-Rofo-SW-Fixed.yaml"
    cfg = yaml.load(cfg_path.read_text(), Loader=yaml.FullLoader)
    known = inspect.signature(BSRoformer.__init__).parameters
    args = {k: tuple(v) if isinstance(v, list) else v
            for k, v in cfg["model"].items() if k in known}
    model = BSRoformer(**args)
    try:
        state = torch.load(str(ckpt), map_location="cpu", weights_only=True, mmap=True)
    except RuntimeError:            # formato .ckpt vecchio: niente mmap
        state = torch.load(str(ckpt), map_location="cpu", weights_only=True)
    model.load_state_dict(state.get("state_dict", state))
    del state
    for t, f in model.layers:
        in_groups(t, 8)
        in_groups(f, 128)
    return model.eval(), list(cfg["training"]["instruments"])


def separate(model, mix, groups, overlap):
    """mix: (2, N). groups: indici degli stem del modello per ogni uscita."""
    total = mix.shape[1]
    fade = max(1, int(CHUNK * overlap))
    if total <= CHUNK:
        starts = [0]
    else:
        starts = list(range(0, total - CHUNK, CHUNK - fade)) + [total - CHUNK]
    ramp = torch.linspace(0, 1, fade + 2)[1:-1]
    acc = torch.zeros(len(groups), 2, total)
    weight = torch.zeros(total)
    # Un blocco dura minuti: l'avanzamento arriva a ogni strato del modello.
    # L'app legge le righe "Avanzamento".
    steps = [m for layer in model.layers for m in layer]
    done = [0]

    def on_step(*_):
        done[0] += 1
        print("Avanzamento %.4f" % (done[0] / (len(steps) * len(starts))), flush=True)

    hooks = [m.register_forward_hook(on_step) for m in steps]
    print("Blocco 1/%d, calcolo il tempo residuo..." % len(starts), flush=True)
    times, t0 = [], time.time()
    for n, s in enumerate(starts):
        part = mix[:, s:s + CHUNK]
        length = part.shape[1]
        part = torch.nn.functional.pad(part, (0, CHUNK - length))
        with torch.no_grad():
            y = model(part[None])[0]
        w = torch.ones(length)
        if n > 0:
            w[:fade] = ramp
        if n < len(starts) - 1:
            w[-fade:] = torch.minimum(w[-fade:], ramp.flip(0))
        for g, idx in enumerate(groups):
            acc[g, :, s:s + length] += y[idx].sum(0)[:, :length] * w
        weight[s:s + length] += w
        # Mediana: non si fa ingannare dalle pause durante il Live-Set
        times.append(time.time() - t0)
        t0 = time.time()
        left = float(np.median(times)) * (len(starts) - n - 1)
        print("Blocco %d/%d, mancano circa %.0f min" % (n + 1, len(starts), left / 60), flush=True)
    for h in hooks:
        h.remove()
    return acc / weight


def read_audio(path, tmp):
    wav = pathlib.Path(tmp) / "in.wav"
    subprocess.run(["afconvert", "-f", "WAVE", "-d", f"LEF32@{SR}", "-c", "2",
                    str(path), str(wav)], check=True)
    x, _ = sf.read(wav, dtype="float32", always_2d=True)
    return torch.from_numpy(x.T.copy())


def main():
    p = argparse.ArgumentParser()
    p.add_argument("song", type=pathlib.Path)
    p.add_argument("out", type=pathlib.Path)
    p.add_argument("--overlap", type=float, default=0.15, help="0.05-0.5, predefinito 0.15")
    p.add_argument("--models", type=pathlib.Path,
                   default=pathlib.Path(__file__).resolve().parent / "models")
    a = p.parse_args()
    if not 0.05 <= a.overlap <= 0.5:
        p.error("--overlap deve stare tra 0.05 e 0.5")
    if not a.song.is_file():
        p.error("file non trovato: %s" % a.song)
    ckpt = a.models / SLUG / "BS-Rofo-SW-Fixed.ckpt"
    if not ckpt.is_file():
        p.error("modello non trovato in %s: rilancia build_and_run.sh" % ckpt)
    torch.set_flush_denormal(True)
    start = time.time()
    with tempfile.TemporaryDirectory() as tmp:
        mix = read_audio(a.song, tmp)
    model, names = load_model(ckpt)
    stems = separate(model, mix, [[names.index(i) for i in v] for v in OUT.values()], a.overlap)
    a.out.mkdir(parents=True, exist_ok=True)
    for name, y in zip(OUT, stems):
        sf.write(a.out / (name + ".wav"), y.numpy().T, SR, subtype="FLOAT")
    print("Fatto in %.0f s per %.0f s di musica: %s" % (time.time() - start, mix.shape[1] / SR, a.out))


if __name__ == "__main__":
    main()

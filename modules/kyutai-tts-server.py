"""Kyutai TTS 1.6B (moshi, PyTorch) derrière l'API « OpenAI TTS » (POST /v1/audio/speech),
pour que les clients existants (plugin openai.TTS de LiveKit) s'en servent tels quels.

Réponse : PCM 16 bits mono 24 kHz, envoyé au fil de la génération (premier son ~0,4 s).
Une synthèse à la fois (une seule carte) ; si le client raccroche, la génération s'arrête.

  python serveur_kyutai.py --port 10210 --voix cml-tts/fr/2154_2576_000020-0003_enhanced.wav
"""
import argparse, asyncio, logging, re, threading, time

import numpy as np
import torch
from aiohttp import web
from moshi.models.loaders import CheckpointInfo
from moshi.models.tts import DEFAULT_DSM_TTS_REPO, TTSModel

log = logging.getLogger("kyutai")


def pour_la_voix(texte: str) -> str:
    """Ce que la voix lirait mal : « 11h00 », « 14h30 », « Dr »."""
    t = re.sub(r"\b(\d{1,2}) ?h ?00\b", r"\1 heures", texte)
    t = re.sub(r"\b(\d{1,2}) ?h ?(\d{2})\b", r"\1 heures \2", t)
    t = re.sub(r"\b(\d{1,2}) ?h\b", r"\1 heures", t)
    t = re.sub(r"\b1 heures\b", "1 heure", t)
    return re.sub(r"\bDr\.? ", "docteur ", t)


class Abandon(Exception):
    pass


class Moteur:
    def __init__(self, voix: str):
        t = time.time()
        self.m = TTSModel.from_checkpoint_info(CheckpointInfo.from_hf_repo(DEFAULT_DSM_TTS_REPO),
                                               n_q=32, temp=0.6, device="cuda")
        self.voix = voix
        self.conds = {}
        self.verrou = threading.Lock()
        log.info("modèle chargé en %.1f s", time.time() - t)

    def cond(self, voix: str):
        if voix not in self.conds:
            self.conds[voix] = self.m.make_condition_attributes([self.m.get_voice_path(voix)], cfg_coef=2.0)
        return self.conds[voix]

    def generer(self, texte: str, voix: str, sortie, arret: threading.Event):
        """Bloquant : sortie(bytes) à chaque trame de 80 ms."""
        with self.verrou, torch.no_grad(), self.m.mimi.streaming(1):
            def trame(f):
                if arret.is_set():
                    raise Abandon
                if (f != -1).all():
                    pcm = self.m.mimi.decode(f[:, 1:, :]).cpu().numpy()[0, 0]
                    sortie((np.clip(pcm, -1, 1) * 32767).astype(np.int16).tobytes())
            try:
                self.m.generate([self.m.prepare_script([texte], padding_between=1)], [self.cond(voix)],
                                on_frame=trame)
            except Abandon:
                log.info("abandon (client parti)")


async def parole(req: web.Request) -> web.StreamResponse:
    moteur: Moteur = req.app["moteur"]
    corps = await req.json()
    texte = pour_la_voix((corps.get("input") or "").strip())
    voix = corps.get("voice") if "/" in (corps.get("voice") or "") else moteur.voix
    rep = web.StreamResponse(headers={"Content-Type": "audio/pcm"})
    await rep.prepare(req)
    boucle, file, arret = asyncio.get_running_loop(), asyncio.Queue(), threading.Event()
    t0 = time.time()
    fil = boucle.run_in_executor(None, moteur.generer, texte, voix,
                                 lambda b: boucle.call_soon_threadsafe(file.put_nowait, b), arret)
    fil.add_done_callback(lambda _: boucle.call_soon_threadsafe(file.put_nowait, None))
    premier = None
    try:
        while (b := await file.get()) is not None:
            premier = premier or time.time() - t0
            await rep.write(b)
    except (ConnectionResetError, asyncio.CancelledError):
        arret.set()
        raise
    log.info("%.1f s (premier son %.2f s) : %s", time.time() - t0, premier or 0, texte[:70])
    await rep.write_eof()
    return rep


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--hote", default="0.0.0.0")
    p.add_argument("--port", type=int, default=10210)
    p.add_argument("--voix", default="cml-tts/fr/2154_2576_000020-0003_enhanced.wav")
    a = p.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    moteur = Moteur(a.voix)
    # La première synthèse est lente (noyaux compilés) : faite au démarrage, pas au premier appel.
    moteur.generer("Bonjour, ceci est un essai.", a.voix, lambda b: None, threading.Event())
    app = web.Application()
    app["moteur"] = moteur
    app.router.add_post("/v1/audio/speech", parole)
    app.router.add_get("/health", lambda r: web.Response(text="ok"))
    log.info("prêt sur %s:%d", a.hote, a.port)
    web.run_app(app, host=a.hote, port=a.port, print=None)


if __name__ == "__main__":
    main()

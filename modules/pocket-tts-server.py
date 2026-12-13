"""Pocket TTS (Kyutai, CPU) avec la route « OpenAI TTS » (POST /v1/audio/speech) en plus de
la sienne : le plugin openai.TTS de LiveKit s'en sert tel quel. Tout le reste est le
serveur d'origine (`pocket-tts serve`) ; la réponse est son WAV en flux, sans l'en-tête
(PCM 16 bits mono 24 kHz), chiffres écrits en lettres, ralentie à POCKET_VITESSE (0.92) et
montée de POCKET_GAIN_DB (6 dB) par ffmpeg.

  python serveur_pocket.py serve --host 0.0.0.0 --port 10211 --language french_24l --default-voice estelle
"""
import asyncio, os, re

from fastapi import Request
from fastapi.responses import StreamingResponse
from num2words import num2words
from pocket_tts import main as pocket


def en_lettres(t: str) -> str:
    """Pocket TTS lit mal les chiffres (« 7 décembre » → « pro décembre ») : tout en lettres."""
    t = re.sub(r"\b(\d{1,2}) ?[h:] ?00\b", r"\1 heures", t)             # 12:00
    t = re.sub(r"\b(\d{1,2}) ?[h:] ?(\d{2})\b", r"\1 heures \2", t)   # 9h30, 9:30
    t = re.sub(r"\b(\d{1,2}) ?h\b", r"\1 heures", t)                   # 16h
    t = re.sub(r"\b1 heures\b", "1 heure", t)
    t = re.sub(r"\b1(?:er|re)\b", "premier", t)
    t = re.sub(r"\d+", lambda m: num2words(int(m[0]), lang="fr"), t)
    return re.sub(r"\b(vingt et |)un heure", r"\1une heure", t)


async def sans_entete(flux):
    """Retire l'en-tête WAV (jusqu'au bloc « data ») du flux de pocket-tts."""
    tampon = b""
    async for morceau in flux:
        if tampon is None:
            yield morceau
            continue
        tampon += morceau
        if (i := tampon.find(b"data")) >= 0 and len(tampon) >= i + 8:
            yield tampon[i + 8:]
            tampon = None


VITESSE = float(os.environ.get("POCKET_VITESSE", "0.92"))  # 1 = vitesse d'origine
GAIN_DB = float(os.environ.get("POCKET_GAIN_DB", "6"))     # voix plus forte au téléphone (limiteur : pas de saturation)


async def ralentir(flux):
    """Voix un peu plus lente (même hauteur) et plus forte : filtres de ffmpeg, en flux (PCM 16 bits mono 24 kHz)."""
    if VITESSE == 1 and GAIN_DB == 0:
        async for m in flux:
            yield m
        return
    p = await asyncio.create_subprocess_exec(
        # Pas d'analyse ni de tampon à l'entrée : le premier son ressort tout de suite.
        "ffmpeg", "-loglevel", "error", "-fflags", "nobuffer", "-probesize", "32", "-analyzeduration", "0",
        "-f", "s16le", "-ar", "24000", "-ac", "1", "-i", "pipe:0",
        "-filter:a", f"atempo={VITESSE},volume={GAIN_DB}dB,alimiter=limit=0.9:level=false", "-f", "s16le", "-flush_packets", "1", "pipe:1",
        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)

    async def nourrir():
        try:
            async for m in flux:
                p.stdin.write(m)
                await p.stdin.drain()
        finally:
            p.stdin.close()
    tache = asyncio.create_task(nourrir())
    try:
        while m := await p.stdout.read(4800):
            yield m
    finally:
        tache.cancel()
        if p.returncode is None:
            p.kill()
        await p.wait()


@pocket.web_app.post("/v1/audio/speech")
async def parole(req: Request) -> StreamingResponse:
    texte = en_lettres(re.sub(r"\bDr\.? ", "docteur ", (await req.json()).get("input", "")))
    r = pocket.text_to_speech(text=texte, voice_url=None, voice_wav=None)
    return StreamingResponse(ralentir(sans_entete(r.body_iterator)), media_type="audio/pcm")


if __name__ == "__main__":
    pocket.cli_app()

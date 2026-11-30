"""Decode lyric models into labeled, nonoverlapping time intervals."""

import importlib.metadata
import importlib.util
import os
import re
import unicodedata
from dataclasses import dataclass
from pathlib import Path

import numpy as np
from scipy.special import logsumexp

from .runtime import check_memory
from .warp import AlignmentError


@dataclass(frozen=True, slots=True)
class Phone:
    start: float
    end: float
    label: str
    kind: str


@dataclass(frozen=True, slots=True)
class CTCToken:
    label: str
    kind: str
    ids: tuple[int, ...]


_EN_VOWELS = frozenset("aa ae ah ao aw ax ay eh er ey ih iy ow oy uh uw".split())
_RU_VOWELS = frozenset("аеёиоуыэюя")
_CAPTIONS = {"SP", "<SP>", "pau", "AP", "EP", "GS"}


def _kind(phone):
    language, _, name = phone.rpartition("/")
    if name in _CAPTIONS:
        return "breath"
    if language == "en":
        vowel = name.rstrip("012") in _EN_VOWELS
    else:
        vowel = any(ch in "aeiouüv" for ch in name.lower()) or name in ("y0", "ir")
    return "vowel" if vowel else "consonant"


def _dictionary(path: Path):
    result = {}
    with path.open(encoding="utf-8-sig") as stream:
        for line in stream:
            word, sep, phones = line.strip().partition("\t")
            if sep and word and phones:
                result.setdefault(word.casefold(), phones.split())
    return result


def _cjk_words(words, language, dictionary):
    words = list(words)
    if language == "zh" and any(not word.isascii() for word in words):
        from pypinyin import Style, lazy_pinyin

        result = []
        for word in words:
            if word.isascii() or word in dictionary:
                result.append(word)
            else:
                result.extend(lazy_pinyin(word, style=Style.NORMAL))
        return result
    if language == "yue" and any(not word.isascii() for word in words):
        import ToJyutping

        result = []
        for word in words:
            if word.isascii() or word in dictionary:
                result.append(word)
            else:
                result.extend(reading or char for char, reading in ToJyutping.get_jyutping_list(word))
        return result
    if language == "ja":
        romanizer = None
        if any(not word.isascii() and word not in dictionary for word in words):
            from uroman import Uroman

            romanizer = Uroman()
        result = []
        for word in words:
            if word in dictionary:
                result.append(word)
                continue
            romanized = word if word.isascii() else romanizer.romanize_string(word, lcode="jpn").lower()
            result.extend(_split_romaji(romanized, dictionary))
        return result
    return words


def _split_romaji(romanized, dictionary):
    limit = max(map(len, dictionary))
    end = len(romanized)
    following = {end: end}
    for i in range(end - 1, -1, -1):
        for j in range(min(i + limit, end), i, -1):
            if j in following and romanized[i:j] in dictionary:
                following[i] = j
                break
    if not romanized or 0 not in following:
        raise AlignmentError("unsupported_backend", f"Provide a HubertFA romaji reading for {romanized!r}.")
    moras = []
    at = 0
    while at < end:
        moras.append(romanized[at:following[at]])
        at = following[at]
    return moras


def _singing_words(profile, vocab, transcript, language, japanese_dict):
    if language not in vocab["dictionaries"]:
        raise AlignmentError("unsupported_backend", f"This HubertFA checkpoint has no {language} dictionary.")
    text = unicodedata.normalize("NFKC", transcript).casefold().replace("’", "'")
    if language == "ja" and not text.isascii() and japanese_dict is not None:
        from pyopenjtalk import OpenJTalk

        phones = OpenJTalk(dn_mecab=os.fsencode(japanese_dict)).g2p(text, join=False)
        yield [p if p == "N" else p.lower().rstrip(":") for p in phones if p != "sil"]
        return
    if language == "ja" and re.search(r"[\u3400-\u9fff]", text):
        raise AlignmentError("unsupported_backend", "Japanese kanji needs an SSD Open JTalk dictionary or a romaji reading.")
    dictionary = _dictionary(profile.file(vocab["dictionaries"][language]))
    if not dictionary:
        raise AlignmentError("unsupported_backend", f"The HubertFA {language} dictionary is empty.")
    words = re.findall(r"[^\W_]+(?:'[^\W_]+)*", text)
    if language != "en":
        words = _cjk_words(words, language, dictionary)
    for word in words:
        phones = dictionary.get(word)
        if not phones and language != "en":
            phones = dictionary.get(word.rstrip("123456789"))
        if not phones:
            raise AlignmentError("unsupported_backend", f"No {language} HubertFA pronunciation for {word!r}.")
        yield phones


def singing_sequence(profile, vocab, transcript, language, japanese_dict=None):
    sequence = ["SP"]
    for phones in _singing_words(profile, vocab, transcript, language, japanese_dict):
        for phone in phones:
            label = f"{language}/{phone}" if vocab["language_prefix"] and phone not in vocab["silent_phonemes"] else phone
            if label not in vocab["vocab"]:
                raise AlignmentError("unsupported_backend", f"HubertFA vocabulary lacks {label!r}.")
            if vocab["vocab"][label] != 0:
                sequence.append(label)
            elif sequence[-1] != "SP":
                sequence.append("SP")
        if sequence[-1] != "SP":
            sequence.append("SP")
    if len(sequence) < 3:
        raise AlignmentError("invalid_request", "Transcript contains no HubertFA phonemes.")
    return sequence


def decode_hubert(logits, edges, nonlexical, sequence, vocabulary, aspiration, *, duration, step):
    """Choose a phoneme path with optional SP states and a learned boundary score."""
    length = min(len(logits), int(np.ceil(duration / step)))
    indices = np.asarray([vocabulary[phone] for phone in sequence])
    width = len(indices)
    if np.count_nonzero(indices) > length or length < 1:
        raise AlignmentError("invalid_request", "Too many phonemes for the available singing frames.")
    check_memory(length * width + length * 32 + width * 48)
    backtrack = np.zeros((length, width), dtype=np.uint8)
    moves = np.full((3, width), -np.inf, dtype=np.float32)
    previous = np.full(width, -np.inf, dtype=np.float32)
    previous[:2] = logits[0, indices[:2]]
    skip_ok = indices[1:-1] == 0
    rise = -np.logaddexp(0, -edges[:length])
    stay = -np.logaddexp(0, edges[:length])
    columns = np.arange(width)
    for at in range(1, length):
        moves[0] = previous + stay[at]
        moves[1, 1:] = previous[:-1] + rise[at]
        moves[2, 2:] = np.where(skip_ok, previous[:-2] + rise[at], -np.inf)
        choice = np.argmax(moves, axis=0)
        backtrack[at] = choice
        previous = moves[choice, columns] + logits[at, indices]
    state = width - (2 if previous[-2] > previous[-1] else 1)
    if not np.isfinite(previous[state]):
        raise AlignmentError("stage_failed", "HubertFA could not align the transcript to this take.")
    path = np.empty(length, dtype=np.int32)
    for at in range(length - 1, -1, -1):
        path[at] = state
        state -= int(backtrack[at, state])

    breaths = np.zeros(length, dtype=bool)
    if aspiration is not None:
        classes = nonlexical[:length]
        breaths = classes[:, aspiration] - logsumexp(classes, axis=1) > np.log(0.5)
    changes = np.r_[0, np.flatnonzero(path[1:] != path[:-1]) + 1, length]
    phones = []
    for left, right in zip(changes, changes[1:]):
        label = sequence[path[left]]
        if label != "SP":
            phones.append(Phone(left * step, min(duration, right * step), label, _kind(label)))
            continue
        runs = np.flatnonzero(np.diff(np.r_[False, breaths[left:right], False])) + left
        start = left
        for a, b in zip(runs[::2], runs[1::2]):
            if (b - a) * step < 0.045:
                continue
            if a > start:
                phones.append(Phone(start * step, a * step, "SP", "breath"))
            phones.append(Phone(a * step, min(duration, b * step), "AP", "breath"))
            start = b
        if right > start:
            phones.append(Phone(start * step, min(duration, right * step), "SP", "breath"))
    return phones


def ctc_tokens(text, romanized, vocabulary, language):
    result = []
    for edge in romanized:
        original = text[edge.start:edge.end]
        rendered = unicodedata.normalize("NFKD", edge.txt.casefold())
        ids = tuple(vocabulary[c] for c in rendered if c in vocabulary)
        if ids:
            if language == "rus":
                vowel = any(char in _RU_VOWELS for char in original)
            else:
                vowel = any(char in "aeiou" for char in rendered)
            result.append(CTCToken(original, "vowel" if vowel else "consonant", ids))
        elif any(char.isalnum() for char in original) and original not in ("ь", "ъ"):
            raise AlignmentError("invalid_request", f"MMS has no romanized tokens for {original!r}.")
    if not result:
        raise AlignmentError("invalid_request", "Transcript contains no MMS tokens.")
    return result


def _ctc_decoder():
    # The pinned package's public wrapper imports Torch and Transformers. Its NumPy
    # extension implements the same decoder and keeps acoustic inference in ONNX.
    distribution = importlib.metadata.distribution("ctc-forced-aligner")
    files = [p for p in distribution.files or () if p.parent.name == "ctc_forced_aligner"
             and p.name.startswith("ctc_forced_aligner.") and p.suffix in (".so", ".pyd")]
    if len(files) != 1:
        raise AlignmentError("unsupported_backend", "The pinned ctc-forced-aligner NumPy extension is missing.")
    spec = importlib.util.spec_from_file_location("ctc_forced_aligner", distribution.locate_file(files[0]))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.forced_align


def ctc_inputs(profile, transcript, language):
    import json

    from uroman import RomFormat, Uroman

    iso3 = {"ru": "rus", "en": "eng", "zh": "cmn", "ja": "jpn"}.get(language, language)
    if len(iso3) == 2:
        from iso639 import Lang

        try:
            iso3 = Lang(iso3).pt3
        except KeyError as exc:
            raise AlignmentError("invalid_request", f"Unknown language {language!r}.") from exc
    text = unicodedata.normalize("NFC", transcript).casefold().replace("’", "'")
    vocab = json.loads(profile.file("vocab.json").read_text(encoding="utf-8"))
    edges = Uroman().romanize_string(text, lcode=iso3, rom_format=RomFormat.EDGES)
    units = ctc_tokens(text, edges, vocab, iso3)
    return units, vocab["<blank>"], _ctc_decoder()


def decode_ctc(logits, units, blank, forced_align, duration):
    ids = np.asarray([token for unit in units for token in unit.ids], dtype=np.int64)
    repeats = int(np.count_nonzero(ids[:-1] == ids[1:]))
    if (logits.ndim != 2 or not 0 <= blank < logits.shape[1]
            or np.any((ids < 0) | (ids >= logits.shape[1]) | (ids == blank))):
        raise AlignmentError("unsupported_backend", "MMS vocabulary does not match the acoustic model output.")
    minimum = len(ids) + repeats
    if len(logits) < minimum:
        raise AlignmentError("invalid_request", "Too many lyric tokens for the available MMS frames.")
    if len(logits) == minimum:
        # The shortest valid path is unique and the native traceback needs frame slack.
        path = np.full(minimum, blank, dtype=np.int64)
        occupied = np.arange(len(ids)) + np.cumsum(np.r_[False, ids[:-1] == ids[1:]])
        path[occupied] = ids
        return phones_from_ctc_path(path, units, blank=blank, duration=duration)
    # The extension keeps two traceback bits per lattice cell.
    check_memory((len(ids) + 2) * len(logits) // 2 + 5 * logits.nbytes + 32 * len(logits))
    probabilities = np.ascontiguousarray(logits - logsumexp(logits, axis=1, keepdims=True), dtype=np.float32)
    path, _ = forced_align(probabilities[None, :, :], ids[None, :], blank)
    return phones_from_ctc_path(path[0], units, blank=blank, duration=duration)


def phones_from_ctc_path(path, units, *, blank, duration):
    """Group Latin CTC tokens back into original graphemes before locking consonants."""
    changes = np.r_[0, np.flatnonzero(path[1:] != path[:-1]) + 1, len(path)]
    runs = [(int(path[a]), int(a), int(b)) for a, b in zip(changes, changes[1:]) if path[a] != blank]
    if [token for token, _, _ in runs] != [token for unit in units for token in unit.ids]:
        raise AlignmentError("stage_failed", "MMS did not return the forced lyric sequence.")
    positions = []
    index = 0
    for unit in units:
        _, initial, _ = runs[index]
        index += len(unit.ids)
        _, _, final = runs[index - 1]
        # Wav2Vec2's 400-sample receptive field is centered 40 samples past the
        # center of a nominal 320-sample frame.
        positions.append([0.02 * initial + 0.0025, min(duration, 0.02 * final + 0.0025)])
    for i in range(1, len(positions)):
        previous, current = positions[i - 1], positions[i]
        gap = max(0, current[0] - previous[1])
        previous[1] += min(gap / 2, 0.055 if units[i - 1].kind == "vowel" else 0.020)
        current[0] -= min(gap / 2, 0.055 if units[i].kind == "vowel" else 0.020)
    result = []
    end = 0.0
    for unit, (left, right) in zip(units, positions):
        left = max(end, left)
        if right <= left:
            raise AlignmentError("stage_failed", "An MMS phoneme fell outside the source WAV.")
        if left > end:
            result.append(Phone(end, left, "SP", "breath"))
        result.append(Phone(left, right, unit.label, unit.kind))
        end = right
    if end < duration:
        result.append(Phone(end, duration, "SP", "breath"))
    return result

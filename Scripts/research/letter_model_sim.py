#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Python mirror + bench of the opt-in letter model (Core/LetterModel.swift and
LanguageDetector.letterModelVerdict): letter trigrams judge a run when NEITHER
reading is a dictionary word. Change this file and the Swift side TOGETHER
(LetterModelPortParityTests).

  letter_model_sim.py --seed 101            bench: 5000 words per language hidden
                                            from the dictionary, the bigram tables
                                            and the model; half DEV, half TEST
  letter_model_sim.py --check-golden FILE   replay letter_model_golden.json

Bench rule, fixed before the first run: the margin is the smallest grid value
whose DEV false count is <= 0.75 of the shipped junk-override's; TEST is read
once. 24.12.2026, seeds 101/202/303 picked 1.6/1.2/1.2 -> shipped 1.5.
"""
import collections
import glob
import json
import math
import os
import random
import re
import sys

ARGV, sys.argv = sys.argv[1:], sys.argv[:1]
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import false_switch_sim as fs  # noqa: E402

LETTER_SMOOTHING = 20
LETTER_UNITS_PER_NAT = 16
LETTER_DECISION_MARGIN = 1.5

ROOT = os.path.normpath(os.path.join(fs.BASE, "..", ".."))
OTHER = {"ru": "en", "en": "ru"}
LETTERS = {"ru": sorted(fs.RU_AL), "en": sorted(fs.EN_AL)}
TABLE = {"ru": fs.RU2KEY, "en": fs.KEY2RU}
PUNCT = "[];',.`"
LM = {}


def train(lang):
    tri, bi, uni, tri_ctx, bi_ctx = (collections.Counter() for _ in range(5))
    known = set(LETTERS[lang])
    for w in fs.DICT[lang]:
        if len(w) < 3 or not known.issuperset(w):
            continue
        s = "^^" + w + "$"
        for i in range(2, len(s)):
            tri[s[i - 2:i + 1]] += 1
            tri_ctx[s[i - 2:i]] += 1
            bi[s[i - 1:i + 1]] += 1
            bi_ctx[s[i - 1]] += 1
            uni[s[i]] += 1
    total, nexts, k, table = sum(uni.values()), LETTERS[lang] + ["$"], LETTER_SMOOTHING, {}
    for a in ["^"] + LETTERS[lang]:
        for b in ["^"] + LETTERS[lang]:
            for x in nexts:
                p1 = (uni[x] + 1) / (total + len(nexts))
                p2 = (bi[b + x] + k * p1) / (bi_ctx[b] + k)
                p3 = (tri[a + b + x] + k * p2) / (tri_ctx[a + b] + k)
                table[a + b + x] = min(255, round(-math.log(p3) * LETTER_UNITS_PER_NAT))
    return table


def cost(word, lang):
    s = "^^" + word.lower() + "$"
    total = sum(LM[lang].get(s[i - 2:i + 1], 255) for i in range(2, len(s)))
    return total / (len(s) - 2) / LETTER_UNITS_PER_NAT


def readings(screen, lang):
    """LanguageDetector.projections(): the whole run, and the run with its
    trailing punctuation kept as typed."""
    out = []

    def add(head, tail):
        full = fs.translit(head, TABLE[lang])
        if not full or (screen[0].isalpha() and not full[0].isalpha()):
            return
        core = fs.core_of(full)
        if core:
            out.append((core, full + tail))

    add(screen, "")
    n = len(screen) - len(screen.rstrip(PUNCT))
    if 0 < n < len(screen):
        add(screen[:-n], screen[-n:])
    return out


def decide(screen, lang, context, use_model):
    """(replacement, margin) or None. `use_model` False = shipped junk-override."""
    other = OTHER[lang]
    previous = {"same": lang, "none": None, "target": other}[context]
    own, found = fs.core_of(screen), readings(screen, lang)
    best_other = max(found, key=lambda r: fs.score_word(r[0], other)) if found else None

    def fallback(point):
        if previous == lang:
            return None
        if not use_model:
            if point == "own" or own is None:
                return None
            for core, full in (found[::-1] if point == "empty" else found):
                if fs.override_fires(own, core, lang, other, previous):
                    return full, 0
            return None
        letters = "".join(ch for ch in screen if ch.isalpha())
        if len(letters) < 3 or (own and fs.score_word(own, lang)):
            return None
        costs = [(cost(core, other), full) for core, full in found if len(core) >= 4]
        if not costs:
            return None
        best_cost, full = min(costs)
        return full, cost(letters, lang) - best_cost

    candidates = []
    for l, core in ((lang, own), (other, best_other[0] if best_other else None)):
        if not core:
            continue
        in_dict = fs.score_word(core, l)
        score = in_dict + fs.ngram(core, l) + fs.freq_bonus(core, l)
        if score > 0:
            score += (5 if l == previous else 0) + (5 if l == lang else 0)
            candidates.append((score, l, in_dict > 0))
    candidates.sort(key=lambda c: -c[0])
    if not candidates:
        return fallback("empty")
    _, winner, in_dict = candidates[0]
    if winner == lang:
        return None if in_dict else fallback("own")
    if not in_dict:
        return fallback("other")
    # A dictionary winner: the same path with or without the model.
    for text in (screen, screen.rstrip(PUNCT)):
        if fs.detect_boundary(text, lang, context)[0] == "switchTo":
            return best_other[1], 99
    return None


def check_golden(path):
    with open(path, encoding="utf-8") as f:
        vectors = json.load(f)
    for lang in ("ru", "en"):
        LM[lang] = train(lang)
    bad = 0
    for v in vectors:
        screen = v["typed"] if v["layout"] == "en" else fs.translit(v["typed"], fs.KEY2RU)
        context = "none" if v["context"] == "none" else "same" if v["context"] == v["layout"] else "target"
        verdict = decide(screen, v["layout"], context, True)
        actual = verdict[0] if verdict and verdict[1] > LETTER_DECISION_MARGIN else "noSwitch"
        if actual != v["expect"]:
            bad += 1
            print(f"[letter-golden] MISMATCH {v}: got {actual}")
    print(f"[letter-golden] {len(vectors) - bad}/{len(vectors)} vectors agree with the Swift detector")
    return 1 if bad else 0


def bench(seed):
    rnd, hidden = random.Random(seed), {}
    freq = {"ru": fs.FREQ_RU, "en": fs.FREQ_EN}
    for lang in ("ru", "en"):
        pool = [w for w, _ in freq[lang][:30000] if len(w) >= 4 and w in fs.DICT[lang]]
        hidden[lang] = rnd.sample(pool, 5000)
        fs.DICT[lang] -= set(hidden[lang])
        words_with = collections.Counter()
        for w in fs.DICT[lang]:
            if len(w) >= 3:
                words_with.update({w[i:i + 2] for i in range(len(w) - 1)})
        fs.POSSIBLE[lang] = set(words_with)
        fs.PLAUSIBLE[lang] = {b for b, n in words_with.items() if n >= fs.PLAUSIBLE_MIN_WORDS}
        LM[lang] = train(lang)

    def typo(w, lang):
        i, kind, c = rnd.randrange(1, len(w)), rnd.randrange(4), rnd.choice(LETTERS[lang])
        return [w[:i] + w[i + 1:], w[:i] + c + w[i:], w[:i] + c + w[i + 1:],
                w[:i - 1] + w[i] + w[i - 1] + w[i + 1:]][kind]

    sets = {}
    for lang in ("ru", "en"):
        pairs = [(fs.translit(w, TABLE[lang]), w) for w in hidden[lang]]
        sets[f"fix {lang} unseen"] = [(s, OTHER[lang], w) for s, w in pairs]
        if lang == "ru":
            sets["fix ru unseen + comma"] = [(s + ",", "en", w + ",") for s, w in pairs]
        sets[f"false {lang} unseen"] = [(w, lang, None) for w in hidden[lang]]
        source = [w for w, _ in freq[lang][:20000] if len(w) >= 5]
        typos = (typo(w, lang) for w in rnd.choices(source, k=8000))
        sets[f"false {lang} typo"] = [(t, lang, None) for t in typos if t not in fs.DICT[lang]]
    with open(f"{ROOT}/docs/HISTORY.md", encoding="utf-8") as f:
        real = sorted(set(re.findall("[а-яё]{4,}", f.read().lower())) - fs.DICT["ru"] - set(hidden["ru"]))
    sets["fix ru real docs"] = [(fs.translit(w, fs.RU2KEY), "en", w) for w in real]
    sets["false ru real docs"] = [(w, "ru", None) for w in real]
    code = ""
    for p in sorted(glob.glob(f"{ROOT}/Sources/QwertySwitcher/[CUDSM]*/**/*.swift", recursive=True)
                    + glob.glob(f"{ROOT}/Scripts/*.sh")):
        with open(p, encoding="utf-8") as f:
            code += f.read()
    names = set(re.findall(r"(?<![A-Za-z0-9])[a-z]{3,}(?![A-Za-z0-9])", code)) - fs.DICT["en"] - set(hidden["en"])
    sets["false identifiers"] = [(w, "en", None) for w in sorted(names)
                                 if fs.translit(w, fs.KEY2RU) not in fs.DICT["ru"]]
    dotted = set(re.findall(r"(?<![A-Za-z0-9.])[a-z]+(?:[.;,'\[][a-z]+)+(?![A-Za-z0-9])", code))
    sets["false punct tokens"] = [(w, "en", None) for w in sorted(dotted) if len(w) <= 20]
    sets["false code tokens"] = [(t, lang, None) for t, lang in fs.NONLING
                                 if set(t) <= (fs.EN_AL if lang == "en" else fs.RU_AL)]
    sets = {k: rnd.sample(v, len(v)) for k, v in sets.items()}
    verdicts = {}
    for name, items in sets.items():
        for use_model in (False, True):
            rows = []
            for screen, lang, want in items:
                r = decide(screen, lang, "none", use_model)
                rows.append((r[1], r[0] == want) if r else None)
            verdicts[name, use_model] = rows

    def count(name, use_model, margin, half):
        hits = [r for r in verdicts[name, use_model][half::2] if r and (not use_model or r[0] > margin)]
        return sum(ok for _, ok in hits) if name.startswith("fix") else len(hits)

    false_sets = [n for n in sets if n.startswith("false")]
    base = sum(count(n, False, 0, 0) for n in false_sets)
    picked = next((t / 10 for t in range(80)
                   if sum(count(n, True, t / 10, 0) for n in false_sets) <= 0.75 * base), None)
    print(f"seed {seed}: DEV false junk-override={base}, picked margin={picked}, shipped={LETTER_DECISION_MARGIN}")
    print(f"{'TEST at shipped margin':24}{'n':>7}{'override':>10}{'model':>8}")
    rows = [(n, len(verdicts[n, False][1::2]), count(n, False, 0, 1),
             count(n, True, LETTER_DECISION_MARGIN, 1)) for n in sets]
    rows.append(("ALL FALSE", *[sum(r[i] for r in rows if r[0].startswith("false")) for i in (1, 2, 3)]))
    for name, n, old, new in rows:
        print(f"{name:24}{n:>7}{old:>10}{new:>8}")


if __name__ == "__main__":
    if "--check-golden" in ARGV:
        sys.exit(check_golden(ARGV[ARGV.index("--check-golden") + 1]))
    bench(int(ARGV[ARGV.index("--seed") + 1]) if "--seed" in ARGV else 101)

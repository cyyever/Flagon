#!/usr/bin/env python3
"""Maintain the checked-in UI font subsets; not required for normal builds.

Requires fontTools and HarfBuzz's hb-subset/hb-shape executables.
Use --check to verify existing assets, or --source-dir DIR to regenerate them.
--download fetches the pinned upstream fonts into DIR before regeneration.
"""

import argparse
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unicodedata
from urllib.parse import quote

from fontTools.ttLib import TTFont


ROOT = Path(__file__).resolve().parents[2]
RESOURCES = ROOT / "Flagon/Resources"
FONTS = RESOURCES / "Fonts"
GOOGLE_FONTS_REVISION = "4662aa00aa3cbe69de11428b65ead922c2ab9683"
LATIN = ("en", "de", "es", "fr", "it", "pl", "pt-BR", "ru", "tr", "uk")
# Keep horizontal shaping, language forms, kerning, marks and the UI's small-cap
# and numeral features; omit unused stylistic/vertical alternates and fractions.
LAYOUT_FEATURES = "ccmp,locl,kern,mark,mkmk,dist,abvm,blwm,calt,clig,liga,rlig,ljmo,vjmo,tjmo,smcp,c2sc,cpsp,case,tnum,lnum,palt,halt,chws"
# Output name, Google Fonts path, local source filename, locales, static axes.
SPECS = (
    ("FlagonLatinTitle", "cormorantsc/CormorantSC-SemiBold.ttf", "CormorantSC-SemiBold.ttf", LATIN, ""),
    ("FlagonLatinCaption", "cormorantgaramond/CormorantGaramond-Italic[wght].ttf", "CormorantGaramond-Italic.ttf", LATIN, "wght=400"),
    ("FlagonChineseSC", "notoserifsc/NotoSerifSC[wght].ttf", "NotoSerifSC.ttf", ("zh-Hans",), "wght=600"),
    ("FlagonChineseTC", "notoseriftc/NotoSerifTC[wght].ttf", "NotoSerifTC.ttf", ("zh-Hant",), "wght=600"),
    ("FlagonJapanese", "shipporimincho/ShipporiMincho-SemiBold.ttf", "ShipporiMincho-SemiBold.ttf", ("ja",), ""),
    ("FlagonKorean", "gowunbatang/GowunBatang-Bold.ttf", "GowunBatang-Bold.ttf", ("ko",), ""),
    ("FlagonThai", "notoserifthai/NotoSerifThai[wdth,wght].ttf", "NotoSerifThai.ttf", ("th",), "wght=600,wdth=100"),
)


def texts_by_language():
    catalog = json.loads((RESOURCES / "Localizable.xcstrings").read_text())
    result = {}
    for key, entry in catalog["strings"].items():
        for language, translation in entry["localizations"].items():
            result.setdefault(language, []).append((key, translation["stringUnit"]["value"]))
    return result


def required_codepoints(texts):
    # Include fixed UI labels, percentages, versions and ASCII program names.
    codepoints = set(range(0x20, 0x7F)) | set(map(ord, "–—‘’“”•…≠"))
    for text in texts:
        for form in ("NFC", "NFD", "NFKD"):
            codepoints.update(map(ord, unicodedata.normalize(form, text)))
    # HarfBuzz composes decomposed Korean syllables in two stages (LV then LVT).
    # Keep the intermediate LV glyph even when only the LVT occurs in UI text.
    codepoints.update(cp - (cp - 0xAC00) % 28 for cp in list(codepoints) if 0xAC00 <= cp <= 0xD7A3)
    return codepoints


def rename_font(path):
    font = TTFont(path, recalcTimestamp=False)
    family = path.stem
    italic = bool(font["OS/2"].fsSelection & 1)
    weight = font["OS/2"].usWeightClass
    style = "Italic" if italic else {600: "SemiBold", 700: "Bold"}.get(weight, "Regular")
    legacy_style = style if style in ("Italic", "Bold") else "Regular"
    names = {
        1: family,
        2: legacy_style,
        3: family + ";" + str(font["head"].fontRevision),
        4: family + (" " + style if style != "Regular" else ""),
        6: family,
        13: "Licensed under the SIL Open Font License, Version 1.1. See OFL.txt.",
        14: "https://openfontlicense.org",
        16: family,
        17: style,
        21: family,
        22: style,
    }
    # Remove stale platform/language variants as well as variable-font prefixes.
    font["name"].names = [n for n in font["name"].names if n.nameID not in {*names, 25}]
    for name_id, value in names.items():
        font["name"].setName(value, name_id, 3, 1, 0x409)
    font.save(path)


def verify_font(path, languages, translations):
    font = TTFont(path)
    for name_id in (1, 6, 16):
        assert font["name"].getDebugName(name_id) == path.stem, f"Stale font name in {path}"
    assert font["name"].getDebugName(0), f"Missing copyright in {path}"
    assert font["name"].getDebugName(13), f"Missing license notice in {path}"
    assert "fvar" not in font, f"Expected a static font: {path}"
    cmap = font.getBestCmap()
    count = 0
    for language in languages:
        strings = translations[language]
        for key, text in strings:
            missing = {c for c in text if ord(c) not in cmap and not c.isspace()}
            assert not missing, f"{path.name}/{language}/{key}: missing {missing}"
        # Test complete sentences, not sorted unique characters: Thai sara am
        # decomposes during shaping, while Korean can arrive in decomposed form.
        samples = [(key, form, unicodedata.normalize(form, text)) for key, text in strings for form in ("NFC", "NFD")]
        # hb-shape does not itemize mixed-script text like CoreText. A leading
        # Latin product name must not make it shape Korean/Thai as Latin.
        script = {"ko": "hang", "th": "thai", "ja": "hani", "zh-Hans": "hani", "zh-Hant": "hani", "ru": "cyrl", "uk": "cyrl"}.get(language, "latn")
        result = subprocess.run(
            ["hb-shape", "--output-format=json", "--no-glyph-names", "--language=" + language, "--script=" + script, str(path)],
            input="\n".join(text for _, _, text in samples) + "\n", text=True, capture_output=True, check=True,
        )
        outputs = result.stdout.splitlines()
        assert len(outputs) == len(samples), f"Unexpected shaping output for {path.name}"
        for (key, form, _), output in zip(samples, outputs):
            assert all(glyph["g"] != 0 for glyph in json.loads(output)), f"{path.name}/{language}/{key}/{form}: missing shaped glyph"
        count += len(samples)
    print(f"{path.name}: {path.stat().st_size:,} bytes; {count} shaped UI strings verified")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true")
    mode.add_argument("--source-dir", type=Path)
    parser.add_argument("--download", action="store_true", help="Download pinned originals into --source-dir")
    args = parser.parse_args()
    if args.download and args.check:
        parser.error("--download requires --source-dir")
    translations = texts_by_language()
    known_languages = {language for _, _, _, languages, _ in SPECS for language in languages}
    assert set(translations) == known_languages, "Update font language mappings for the changed catalog"
    if args.check:
        for name, _, _, languages, _ in SPECS:
            verify_font(FONTS / (name + ".ttf"), languages, translations)
        verify_font(FONTS / "FlagonSeal.ttf", ("seal",), {"seal": [("brand", "金樽莫使空对月")]})
        return
    if args.download:
        args.source_dir.mkdir(parents=True, exist_ok=True)
        for _, upstream, filename, _, _ in SPECS:
            url = f"https://raw.githubusercontent.com/google/fonts/{GOOGLE_FONTS_REVISION}/ofl/{quote(upstream)}"
            subprocess.run(["curl", "--fail", "--location", "--retry", "2", "--output", str(args.source_dir / filename), url], check=True)
    with tempfile.TemporaryDirectory(prefix="flagon-fonts-") as temporary:
        staging = Path(temporary)
        for name, _, filename, languages, axes in SPECS:
            codepoints = required_codepoints(text for language in languages for _, text in translations[language])
            path = staging / (name + ".ttf")
            command = ["hb-subset", str(args.source_dir / filename), "--output-file=" + str(path),
                       "--unicodes=" + ",".join(f"{cp:04X}" for cp in sorted(codepoints)),
                       "--layout-features=" + LAYOUT_FEATURES, "--name-IDs=*"]
            if axes:
                command.append("--variations=" + axes)
            subprocess.run(command, check=True)
            rename_font(path)
            verify_font(path, languages, translations)
        # The existing seven-glyph seal subset is sufficient for the fixed brand.
        seal = staging / "FlagonSeal.ttf"
        shutil.copyfile(FONTS / seal.name, seal)
        rename_font(seal)
        verify_font(seal, ("seal",), {"seal": [("brand", "金樽莫使空对月")]})
        for path in staging.glob("*.ttf"):
            shutil.copyfile(path, FONTS / path.name)


if __name__ == "__main__":
    main()

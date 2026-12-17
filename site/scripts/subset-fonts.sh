#!/usr/bin/env bash
# Subsets the bundled Be Vietnam Pro TTFs to Latin + Latin-Ext + Vietnamese as WOFF2.
# fonttools is installed into a throwaway venv under ${TMPDIR}, never globally.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SRC_DIR="${REPO_ROOT}/Bundle/Fonts"
OUT_DIR="${REPO_ROOT}/site/public/fonts"
FONTTOOLS_VERSION="4.69.1"
BROTLI_VERSION="1.2.1"
WEIGHTS=(SemiBold Bold)

UNICODES='U+0000-00FF,U+0102-0103,U+0110-0111,U+0128-0129,U+0168-0169,U+01A0-01A1,U+01AF-01B0,U+0300-036F,U+1EA0-1EF9,U+20AB,U+2000-206F,U+2190-21FF'

# Fresh throwaway venv per run, removed on exit.
VENV="$(mktemp -d "${TMPDIR:-/tmp}/atobar-fonttools.XXXXXX")"
trap 'rm -rf "${VENV}"' EXIT
python3 -m venv "${VENV}"
"${VENV}/bin/pip" install --quiet --disable-pip-version-check \
  "fonttools==${FONTTOOLS_VERSION}" "brotli==${BROTLI_VERSION}"

mkdir -p "${OUT_DIR}"

# 1. Every Vietnamese letter, with all five tone marks on the vowels, must be in each TTF.
for weight in "${WEIGHTS[@]}"; do
  ttf="${SRC_DIR}/BeVietnamPro-${weight}.ttf"
  "${VENV}/bin/python" - "${ttf}" <<'PY'
import sys
import unicodedata
from fontTools.ttLib import TTFont

path = sys.argv[1]
cmap = TTFont(path).getBestCmap()

consonants = "bcdđghklmnpqrstvx"
vowels = "aăâeêioôơuưy"
tones = ["\u0300", "\u0301", "\u0309", "\u0303", "\u0323"]  # huyen, sac, hoi, nga, nang (combining)

required = set()
for ch in consonants + vowels:
    required.add(ch)
    required.add(ch.upper())
for v in vowels:
    for tone in tones:
        for base in (v, v.upper()):
            required.add(unicodedata.normalize("NFC", base + tone))
for cp in (0x20AB,):  # dong sign
    required.add(chr(cp))

missing = sorted(c for c in required if ord(c) not in cmap)
if missing:
    print(f"{path}: missing {len(missing)} Vietnamese glyphs: " + " ".join(f"{c} (U+{ord(c):04X})" for c in missing))
    sys.exit(1)
print(f"{path}: all {len(required)} Vietnamese characters present")
PY
done

# 2. Subset to WOFF2.
for weight in "${WEIGHTS[@]}"; do
  "${VENV}/bin/pyftsubset" "${SRC_DIR}/BeVietnamPro-${weight}.ttf" \
    --unicodes="${UNICODES}" \
    --flavor=woff2 \
    --layout-features='*' \
    --output-file="${OUT_DIR}/BeVietnamPro-${weight}.woff2"
done

cp "${SRC_DIR}/OFL.txt" "${OUT_DIR}/OFL.txt"

ls -l "${OUT_DIR}"

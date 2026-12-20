#!/usr/bin/env bash
set -euo pipefail

SOURCE_IPA="${1:?usage: strip-ipa-symbols.sh SOURCE_IPA [OUTPUT_IPA]}"
OUTPUT_IPA="${2:-$SOURCE_IPA}"

if [[ "$SOURCE_IPA" != "$OUTPUT_IPA" ]]; then
  cp "$SOURCE_IPA" "$OUTPUT_IPA"
fi

if unzip -Z1 "$OUTPUT_IPA" | grep -q '^Symbols/'; then
  zip -dq "$OUTPUT_IPA" 'Symbols/*' 'Symbols/'
fi

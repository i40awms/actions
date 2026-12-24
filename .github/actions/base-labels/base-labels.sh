#!/usr/bin/env bash
# Vedi action.yml. Input: DOCKERFILE. Scrive labels<<EOF ... EOF in $GITHUB_OUTPUT.
set -euo pipefail
[ -f "$DOCKERFILE" ] || { echo "::warning::$DOCKERFILE non trovato: nessuna etichetta della base"; echo "labels=" >> "$GITHUB_OUTPUT"; exit 0; }
# Righe FROM (continuazioni unite, commenti esclusi) -> "immagine alias"; --platform e altre opzioni saltate.
mapfile -t froms < <(awk '/^[[:space:]]*#/ {next} { sub(/\r$/, ""); l = l $0; if (l ~ /\\[[:space:]]*$/) { sub(/\\[[:space:]]*$/, " ", l); next } print l; l = "" }' "$DOCKERFILE" \
  | awk 'toupper($1) == "FROM" { img = ""; alias = ""; for (i = 2; i <= NF; i++) { if ($i ~ /^--/) continue; if (img == "") { img = $i; continue } if (toupper($i) == "AS") { alias = $(i + 1); break } } print img, alias }')
[ ${#froms[@]} -gt 0 ] || { echo "labels=" >> "$GITHUB_OUTPUT"; exit 0; }
image=${froms[-1]%% *}
# L'ultima FROM puo' essere un altro stage: si risale finche' non e' un'immagine vera.
for _ in $(seq 1 ${#froms[@]}); do
  next=""
  for f in "${froms[@]}"; do [ "${f#* }" = "$image" ] && [ -n "${f#* }" ] && next=${f%% *}; done
  [ -n "$next" ] || break
  image=$next
done
if [[ $image =~ ^([^@]+)@(sha256:[0-9a-f]{64})$ ]]; then
  name=${BASH_REMATCH[1]}; digest=${BASH_REMATCH[2]}
  echo "Base di $DOCKERFILE: $name@$digest"
  { echo "labels<<LABELS_EOF"; echo "org.opencontainers.image.base.name=$name"; echo "org.opencontainers.image.base.digest=$digest"; echo "LABELS_EOF"; } >> "$GITHUB_OUTPUT"
else
  echo "::notice::$DOCKERFILE: la base ($image) non e' pinnata a digest, nessuna etichetta: il rescan terra' tutti i finding"
  echo "labels=" >> "$GITHUB_OUTPUT"
fi

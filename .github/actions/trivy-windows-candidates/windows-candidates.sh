#!/usr/bin/env bash
# Vedi action.yml. Uso: windows-candidates.sh <vex|""> <report.json>...  Scrive il markdown su stdout e il numero
# di candidati in $CANDIDATES_COUNT_FILE (se impostato).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
vex=$1; shift
ids='[]'
if [ -n "$vex" ] && [ -f "$vex" ]; then
  ids=$(jq -c '[.statements[]? | select(.status == "not_affected" or .status == "fixed") | .vulnerability | (.name // .["@id"]), (.aliases[]?)] | map(select(. != null)) | unique' "$vex")
fi
reports=()
for f in "$@"; do
  if [ -f "$f" ] && jq -e 'type == "object" and has("Results")' "$f" >/dev/null 2>&1; then reports+=("$f"); fi
done
if [ ${#reports[@]} -eq 0 ]; then
  candidates='[]'
else
  candidates=$(jq -n --argjson vex "$ids" -f "$here/windows-candidates.jq" "${reports[@]}")
fi
n=$(jq length <<<"$candidates")
[ -z "${CANDIDATES_COUNT_FILE:-}" ] || echo "$n" > "$CANDIDATES_COUNT_FILE"
[ "$n" -gt 0 ] || exit 0
echo "#### Possibili esclusioni da valutare (solo Windows?)"
echo
echo "Vulnerabilita' che dal testo sembrano riguardare solo Windows e non sono nella lista VEX: non sbloccano niente."
echo "Se l'advisory conferma che Linux non e' colpito, aggiungile a \`security/windows-only.openvex.json\` di base-images (vedi il README)."
echo
echo "| CVE | Pacchetti | Severita' | Titolo | Immagini |"
echo "|---|---|---|---|---|"
jq -r '.[] | "| [\(.id)](\(.url)) | \(.packages | map("`\(.)`") | join("<br>")) | \(.severity) | \(.title | gsub("\\|"; "/") | gsub("[\r\n]+"; " ")) | \(.artifacts | map(sub("^[^/]+\\.amazonaws\\.com/"; "")) | if length > 3 then (.[0:3] | join("<br>")) + "<br>+\(length - 3)" else join("<br>") end) |"' <<<"$candidates"
echo

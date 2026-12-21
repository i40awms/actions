#!/usr/bin/env bash
# Vedi action.yml. Input da env: VERSION_FILE, BRANCH, BASE_BRANCH. Scrive version=<VERSION> in $GITHUB_OUTPUT.
# Il bump: il valore suggerito qui sotto, oppure renovate/bump-version.sh di base-images (lo usa Renovate).
set -euo pipefail
f=$VERSION_FILE; d=$(dirname "$f"); base=${BASE_BRANCH:-develop}
[ -f "$f" ] || { echo "::error file=$f::$f non esiste"; exit 1; }
v=$(tr -d '[:space:]' < "$f")
[ -n "$v" ] || { echo "::error file=$f::$f e' vuoto"; exit 1; }
echo "version=$v" >> "$GITHUB_OUTPUT"
case "$BRANCH" in "$base" | main) exit 0 ;; esac

git fetch -q --prune origin "+refs/heads/*:refs/remotes/origin/*"
mb=$(git merge-base "origin/$base" HEAD)
if git diff --quiet "$mb" HEAD -- "$d"; then echo "$d non cambiata rispetto a $base"; exit 0; fi
numeric=false; [[ $v =~ ^[0-9]+(\.[0-9]+)*$ ]] && numeric=true
others=$(git for-each-ref --format='%(refname:short)' refs/remotes/origin | grep -vxF -e origin/HEAD -e origin -e "origin/$BRANCH")
# Valore da suggerire: massimo fra develop e gli altri branch, +1 sull'ultima cifra (come bump-version.sh di base-images).
suggest() {
  local top last
  top=$(for ref in $others; do { git show "$ref:$f" 2>/dev/null || true; } | tr -d '[:space:]'; echo; done \
        | grep -E '^[0-9]+(\.[0-9]+)*$' | sort -V | tail -1 || true)
  [ -n "$top" ] || { echo "una versione nuova"; return; }
  last=${top##*.}
  if [ "$top" = "$last" ]; then echo $((top + 1)); else echo "${top%.*}.$((last + 1))"; fi
}
dev=$(git show "origin/$base:$f" 2>/dev/null | tr -d '[:space:]' || true)
# Versioni non numeriche (tag stile upstream): basta che siano diverse da develop.
if [ -n "$dev" ] && { [ "$dev" = "$v" ] || { $numeric && [ "$(printf '%s\n%s\n' "$dev" "$v" | sort -V | tail -1)" != "$v" ]; }; }; then
  echo "::error file=$f::$d e' cambiata ma VERSION ($v) non e' sopra quello di $base ($dev): imposta $f a $(suggest)"
  exit 1
fi
status=0
while read -r ref; do
  other=$(git show "$ref:$f" 2>/dev/null | tr -d '[:space:]' || true)
  [ "$other" = "$v" ] || continue
  git diff --quiet "$ref" HEAD -- "$d" && continue
  echo "::error file=$f::anche ${ref#origin/} ha VERSION $v con un contenuto diverso di $d: imposta $f a $(suggest)"
  status=1
done < <(printf '%s\n' $others | grep -vxF -e "origin/$base")
exit $status

#!/usr/bin/env bash
# image-compat-check.sh — confronta un'immagine container "vecchia" e "nuova" dopo un cambio di runtime
# (es. node Alpine/musl -> Debian trixie glibc, Node 20/22 -> 24) ed esegue 7 controlli:
#   1 script shell eseguiti da sh (shellcheck -s sh + checkbashisms)   5 API Node rimosse/deprecate (grep mirato)
#   2 configurazione (docker inspect, UID/GID, WORKDIR)                   6 eslint-plugin-n n/no-deprecated-api sul sorgente
#   3 moduli nativi *.node caricati con il node dell'immagine            7 smoke test (--trace-deprecation, docker stop)
#   4 engines.node dei pacchetti vs versione Node dell'immagine
# Dipendenze host: docker, bash >= 4, jq, coreutils/find/grep/tar. Gli strumenti girano in un container
# (tools/Dockerfile), costruito al primo uso con tag = hash della cartella tools/.
#
# Uso: image-compat-check.sh --old IMG --new IMG [--repo DIR] [--env-file FILE] [--exceptions FILE]
#        [--out DIR] [--name NOME] [--work DIR] [--platform linux/ARCH] [--registry REG] [--tools-image IMG]
#        [--no-smoke] [--smoke-seconds 20] [--no-pull] [--keep-rootfs]
# Exit: 0 nessun FAIL (i WARN non bloccano), 1 almeno un FAIL, 2 uso/configurazione, 3 immagini o strumenti
# non disponibili. Output in --out: <nome>.md (report), <nome>.summary.md (sintesi), <nome>.json, <nome>/ (dati).
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TOOLS_IMG=${IMAGE_COMPAT_TOOLS_IMAGE:-}
REGISTRY=${IMAGE_COMPAT_REGISTRY:-}
PREFIX=${IMAGE_COMPAT_PREFIX:-ffcompat}
EXPECTED_ENV=${IMAGE_COMPAT_EXPECTED_ENV:-NODE_VERSION,YARN_VERSION,NGINX_VERSION,NJS_VERSION,NJS_RELEASE,PKG_RELEASE,DYNPKG_RELEASE,ACME_VERSION,OPENRESTY_VERSION}

OLD='' NEW='' REPO='' ENV_FILE='' EXC_FILE='' OUT=./image-compat-report NAME='' WORK='' SMOKE=1 SMOKE_SECS=20 PULL=1 KEEP=0 PLATFORM=''
while (($#)); do
  case $1 in
    --old) OLD=$2; shift 2 ;;
    --new) NEW=$2; shift 2 ;;
    --repo) REPO=$2; shift 2 ;;
    --env-file) ENV_FILE=$2; shift 2 ;;
    --exceptions) EXC_FILE=$2; shift 2 ;;
    --out) OUT=$2; shift 2 ;;
    --name) NAME=$2; shift 2 ;;
    --work) WORK=$2; shift 2 ;;
    --platform) PLATFORM=$2; shift 2 ;;
    --registry) REGISTRY=$2; shift 2 ;;
    --tools-image) TOOLS_IMG=$2; shift 2 ;;
    --smoke) SMOKE=1; shift ;;
    --no-smoke) SMOKE=0; shift ;;
    --smoke-seconds) SMOKE_SECS=$2; shift 2 ;;
    --no-pull) PULL=0; shift ;;
    --keep-rootfs) KEEP=1; shift ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "argomento sconosciuto: $1" >&2; exit 2 ;;
  esac
done
[[ -n $OLD && -n $NEW ]] || { echo "servono --old e --new" >&2; exit 2; }
for c in docker jq; do command -v "$c" >/dev/null || { echo "manca $c" >&2; exit 2; }; done
[[ $SMOKE_SECS =~ ^[0-9]+$ ]] || { echo "--smoke-seconds deve essere un intero" >&2; exit 2; }
[[ -z $ENV_FILE || -f $ENV_FILE ]] || { echo "env-file non trovato: $ENV_FILE" >&2; exit 2; }

# Eccezioni (falsi positivi noti): JSON {"api":[{"rule","packages","reason"}],"native":[{"path","reason"}]}.
EXC='{}'
if [[ -n $EXC_FILE ]]; then
  [[ -f $EXC_FILE ]] || { echo "file di eccezioni non trovato: $EXC_FILE" >&2; exit 2; }
  EXC=$(jq -c '.' "$EXC_FILE") || { echo "file di eccezioni non e' JSON valido: $EXC_FILE" >&2; exit 2; }
  jq -e 'type == "object" and ((.api // []) | type == "array") and ((.native // []) | type == "array")
    and all((.api // [])[]; (.rule | type == "string") and ((.packages // []) | type == "array"))
    and all((.native // [])[]; .path | type == "string")' <<<"$EXC" >/dev/null \
    || { echo "eccezioni non valide: servono {\"api\":[{\"rule\":\"...\",\"packages\":[...]}],\"native\":[{\"path\":\"<regex>\"}]}" >&2; exit 2; }
fi

# Piattaforma: quella del daemon docker (runner arm64 -> linux/arm64) se non indicata.
REGISTRY=${REGISTRY%/}
[[ -n $PLATFORM ]] || PLATFORM="linux/$(docker version -f '{{.Server.Arch}}' 2>/dev/null)"
ARCH=${PLATFORM#linux/}; ARCH=${ARCH%%/*}
case $ARCH in
  amd64) ELF_MACHINE=3e00; ARCH_PATH_RE='-x64|x86_64|amd64' ;;
  arm64) ELF_MACHINE=b700; ARCH_PATH_RE='-arm64|aarch64' ;;
  *) echo "piattaforma non supportata: $PLATFORM (linux/amd64 o linux/arm64)" >&2; exit 2 ;;
esac

NAME=${NAME:-$(basename "${NEW%%[:@]*}")}
SAFE=$(tr -c 'A-Za-z0-9_.-' '-' <<<"$NAME" | sed 's/-*$//')
mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
WORK=${WORK:-$(mktemp -d)}; mkdir -p "$WORK"; WORK=$(cd "$WORK" && pwd)
D="$OUT/$SAFE"; mkdir -p "$D"      # dati del report (json, log)
R="$WORK/$SAFE-rootfs"            # filesystem estratto: contenuto non fidato, mai eseguito sull'host
REPORT="$OUT/$SAFE.md"
[[ -n $REPO ]] && REPO=$(cd "$REPO" && pwd)

log() { printf '[%s] %s\n' "$SAFE" "$*" >&2; }
declare -A ST DET
set_status() { # $1 check  $2 OK|WARN|FAIL|N/A ; tiene il peggiore
  local -A rank=([N/A]=0 [OK]=1 [WARN]=2 [FAIL]=3)
  local cur=${ST[$1]:-}
  if [[ -z $cur ]] || ((${rank[$2]} > ${rank[$cur]})); then ST[$1]=$2; fi
}
md() { printf '%s\n' "$*" >>"$REPORT"; }
cleanup() {
  docker rm -f "$PREFIX-exp-$SAFE" "$PREFIX-smoke-$SAFE-old" "$PREFIX-smoke-$SAFE-new" >/dev/null 2>&1
  ((KEEP)) || rm -rf "$R"
  rm -f "$WORK/$SAFE-smoke.env"
}
trap cleanup EXIT

# ---------------------------------------------------------------- preparazione
# Immagine locale gia' della piattaforma giusta, altrimenti pull di quella piattaforma.
ensure_img() {
  [[ $(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$1" 2>/dev/null) == "linux/$ARCH" ]] && return 0
  ((PULL)) && docker pull -q --platform "$PLATFORM" "$1" >/dev/null \
    && [[ $(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$1" 2>/dev/null) == "linux/$ARCH" ]]
}
ensure_img "$OLD" || { echo "immagine vecchia non disponibile per $PLATFORM: $OLD" >&2; exit 3; }
ensure_img "$NEW" || { echo "immagine nuova non disponibile per $PLATFORM: $NEW" >&2; exit 3; }
# Le immagini devono essere eseguibili qui: un'altra architettura senza QEMU darebbe solo "exec format error".
for img in "$OLD" "$NEW"; do
  if [[ $(docker run --rm --network none --pull never --platform "$PLATFORM" --entrypoint /bin/sh "$img" -c true 2>&1) == *"exec format error"* ]]; then
    echo "$img ($PLATFORM) non eseguibile su questo host ($(uname -m)): serve QEMU (docker/setup-qemu-action) o un runner $ARCH" >&2; exit 3
  fi
done
# Strumenti: immagine data (--tools-image) oppure build di tools/ (architettura del daemon), tag = hash del contenuto.
if [[ -z $TOOLS_IMG ]]; then
  TOOLS_IMG="$PREFIX-tools:$(cd "$SCRIPT_DIR/tools" && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16)"
  if ! docker image inspect "$TOOLS_IMG" >/dev/null 2>&1; then
    [[ -n $REGISTRY ]] || { echo "serve --registry (registry di base-images, per la FROM di tools/Dockerfile) o --tools-image" >&2; exit 2; }
    log "build immagine strumenti $TOOLS_IMG"
    docker build -q --build-arg "IMG_REGISTRY=$REGISTRY" -t "$TOOLS_IMG" "$SCRIPT_DIR/tools" >/dev/null || { echo "build immagine strumenti fallita" >&2; exit 3; }
  fi
else
  docker image inspect "$TOOLS_IMG" >/dev/null 2>&1 || docker pull -q "$TOOLS_IMG" >/dev/null || { echo "immagine strumenti non disponibile: $TOOLS_IMG" >&2; exit 3; }
fi

# strumenti con l'utente dell'host: leggono rootfs, sorgenti e file temporanei creati dall'host
tools_run() { # -v <dir>:<mnt>:ro <comando>...
  local v=$1 mnt=$2; shift 2
  docker run --rm --network none --user "$(id -u):$(id -g)" "$v" "$mnt" "$TOOLS_IMG" "$@"
}
docker image inspect "$OLD" >"$D/inspect-old.json"; docker image inspect "$NEW" >"$D/inspect-new.json"
cfg() { jq -c ".[0].Config$2" "$D/inspect-$1.json"; }
cfgr() { jq -r ".[0].Config$2 // empty" "$D/inspect-$1.json"; }
USER_OLD=$(cfgr old .User); USER_NEW=$(cfgr new .User)
WD_OLD=$(cfgr old .WorkingDir); WD_NEW=$(cfgr new .WorkingDir); WD_NEW=${WD_NEW:-/}; WD_OLD=${WD_OLD:-/}

# esegue un comando nell'immagine, senza rete, come utente dato (default: utente dell'immagine)
run_in() { # $1 old|new  $2 user|""  $3 entrypoint  args...
  local which=$1 u=$2 ep=$3; shift 3
  local img; [[ $which == old ]] && img=$OLD || img=$NEW
  local ua=(); [[ -n $u ]] && ua=(--user "$u")
  timeout 120 docker run --rm --network none --pull never --platform "$PLATFORM" "${ua[@]}" --entrypoint "$ep" "$img" "$@"
}
in_sh() { run_in "$1" "$2" /bin/sh -c "$3" 2>/dev/null; }

NODE_OLD=$(in_sh old "" 'command -v node >/dev/null && node -v'); NODE_NEW=$(in_sh new "" 'command -v node >/dev/null && node -v')
SH_OLD=$(in_sh old "" 'readlink -f /bin/sh; (ls -l "$(readlink -f /bin/sh)" | grep -q busybox && echo "(busybox ash)")' | tr '\n' ' ')
SH_NEW=$(in_sh new "" 'readlink -f /bin/sh; (ls -l "$(readlink -f /bin/sh)" | grep -q busybox && echo "(busybox ash)")' | tr '\n' ' ')
OS_OLD=$(in_sh old "" '. /etc/os-release; echo "$PRETTY_NAME"'); OS_NEW=$(in_sh new "" '. /etc/os-release; echo "$PRETTY_NAME"')
NODE_TARGET=${NODE_NEW#v}; NODE_TARGET=${NODE_TARGET:-24.24.0}
OLD_MAJOR=${NODE_OLD#v}; OLD_MAJOR=${OLD_MAJOR%%.*}; OLD_MAJOR=${OLD_MAJOR:-20}
HAS_NODE=0; [[ -n $NODE_NEW ]] && HAS_NODE=1

log "estrazione filesystem di $NEW"
rm -rf "$R"; mkdir -p "$R"
docker rm -f "$PREFIX-exp-$SAFE" >/dev/null 2>&1
docker create --name "$PREFIX-exp-$SAFE" --pull never --platform "$PLATFORM" "$NEW" /bin/true >/dev/null
docker export "$PREFIX-exp-$SAFE" | tar -x -C "$R" --no-same-owner --no-same-permissions --exclude='proc/*' --exclude='sys/*' --exclude='dev/*' 2>/dev/null
docker rm -f "$PREFIX-exp-$SAFE" >/dev/null
chmod -R u+rwX "$R" 2>/dev/null

: >"$REPORT"
md "# image-compat-check: $NAME"; md ""
md "| | vecchia | nuova |"; md "|---|---|---|"
md "| immagine | \`$OLD\` | \`$NEW\` |"
md "| id | \`$(jq -r '.[0].Id[7:19]' "$D/inspect-old.json")\` | \`$(jq -r '.[0].Id[7:19]' "$D/inspect-new.json")\` |"
md "| creata | $(jq -r '.[0].Created[0:19]' "$D/inspect-old.json") | $(jq -r '.[0].Created[0:19]' "$D/inspect-new.json") |"
md "| OS | ${OS_OLD:-n/d} | ${OS_NEW:-n/d} |"
md "| node | ${NODE_OLD:-assente} | ${NODE_NEW:-assente} |"
md "| /bin/sh | ${SH_OLD:-n/d} | ${SH_NEW:-n/d} |"
md "| piattaforma | $PLATFORM | $PLATFORM |"
md ""
SUMMARY_POS=$(wc -l <"$REPORT")

# ---------------------------------------------------------------- 1. script shell
check1() {
  log "1 script shell"
  local S="$WORK/$SAFE-shell"; rm -rf "$S"; mkdir -p "$S"
  local -a ep cmd all; mapfile -t ep < <(jq -r '.[0].Config.Entrypoint // [] | .[]' "$D/inspect-new.json")
  mapfile -t cmd < <(jq -r '.[0].Config.Cmd // [] | .[]' "$D/inspect-new.json")
  all=("${ep[@]}" "${cmd[@]}")
  declare -A cand=() via=()
  resolve() { # path in immagine -> path assoluto in immagine se file esiste (segue symlink dentro il rootfs)
    local p=$1 i d
    if [[ $p != */* ]]; then # nome nudo: cercato nel PATH dell'immagine nuova, poi nella WORKDIR
      local path; path=$(jq -r '.[0].Config.Env // [] | map(select(startswith("PATH=")))[0] // "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" | sub("^PATH=";"")' "$D/inspect-new.json")
      for d in ${path//:/ }; do [[ -e $R$d/$p || -L $R$d/$p ]] && { p="$d/$p"; break; }; done
    fi
    [[ $p != /* ]] && p="${WD_NEW%/}/$p"
    for i in 1 2 3 4 5; do
      if [[ -L $R$p ]]; then local t; t=$(readlink "$R$p"); [[ $t == /* ]] && p=$t || p="$(dirname "$p")/$t"; else break; fi
    done
    [[ -f $R$p ]] && realpath -m -s "$p" 2>/dev/null
  }
  local i tok prev="" shellform=""
  for ((i = 0; i < ${#all[@]}; i++)); do
    tok=${all[i]}
    if [[ ($tok == /bin/sh || $tok == sh) && ${all[i+1]:-} == -c ]]; then shellform=${all[i+2]:-}; break; fi
    local rp; rp=$(resolve "$tok") || rp=""
    if [[ -n $rp ]] && { [[ $rp == *.sh ]] || [[ $(head -c2 "$R$rp" 2>/dev/null) == '#!' ]]; }; then
      cand[$rp]=1
      [[ $prev == sh || $prev == /bin/sh || $prev == dash || $prev == ash ]] && via[$rp]="invocato con $prev"
      [[ $prev == bash || $prev == /bin/bash ]] && via[$rp]="invocato con bash"
    fi
    prev=$tok
  done
  if [[ -n $shellform ]]; then
    printf '%s\n' "$shellform" >"$S/CMD-forma-shell.sh"; cand["(CMD forma shell)"]=1; via["(CMD forma shell)"]="/bin/sh -c"
    grep -oE '[^ ;&|()"'"'"']+\.sh\b' <<<"$shellform" | while read -r t; do resolve "$t"; done >"$S/.refs"
    while read -r t; do [[ -n $t ]] && cand[$t]=1; done <"$S/.refs"
  fi
  while IFS= read -r -d '' f; do cand[/${f#"$R"/}]=1; done < <(
    { [[ $WD_NEW != / ]] && find "$R$WD_NEW" -name node_modules -prune -o -type f -name '*.sh' -print0; find "$R/docker-entrypoint.d" -type f -print0; } 2>/dev/null)

  local rows=() n=0 shfiles=() f key interp shebang how bin
  for key in "${!cand[@]}"; do
    n=$((n + 1))
    if [[ $key == "(CMD forma shell)" ]]; then f="$S/CMD-forma-shell.sh"; shebang="(nessuno)"
    else f="$S/$(printf '%03d' $n)-$(basename "$key")"; cp "$R$key" "$f" 2>/dev/null || continue; shebang=$(head -1 "$f" | grep '^#!' || echo "(nessuno)"); fi
    interp=$(sed -nE '1s@^#!\s*(/usr/bin/env\s+)?([^ ]+).*@\2@p' "$f")
    how=${via[$key]:-}
    local runs_sh=0
    if [[ $how == "invocato con bash" ]]; then runs_sh=0
    elif [[ -n $how ]]; then runs_sh=1
    elif [[ $interp =~ ^(/bin/sh|/usr/bin/sh|sh|/bin/ash|/bin/dash)$ ]]; then runs_sh=1; how="shebang $interp"
    elif [[ -z $interp ]]; then runs_sh=1; how="senza shebang (eseguito da sh se sourced/invocato)"; fi
    # interprete presente nell'immagine nuova?
    if [[ -n $interp ]]; then
      bin=$interp; [[ $bin != /* ]] && bin=$(for p in /usr/local/bin /usr/bin /bin; do [[ -e $R$p/$bin ]] && echo "$p/$bin" && break; done)
      if [[ -z $bin || ! ( -e $R$bin || -L $R$bin ) ]]; then
        set_status 1 FAIL; DET[1]+="- **FAIL** \`$key\`: interprete \`$interp\` assente nell'immagine nuova"$'\n'
      fi
    fi
    ((runs_sh)) && shfiles+=("$f")
    rows+=("| \`$key\` | \`${shebang//|/\\|}\` | ${how:-${interp:-?}} | $( ((runs_sh)) && echo sì || echo no) |")
  done
  DET[1]+=$'\n'"| script | shebang | esecuzione | controllato come sh |"$'\n'"|---|---|---|---|"$'\n'
  [[ ${#rows[@]} -gt 0 ]] && DET[1]+=$(printf '%s\n' "${rows[@]}" | sort)$'\n' || DET[1]+="| (nessuno script) | | | |"$'\n'
  if ((${#shfiles[@]} == 0)); then set_status 1 OK; DET[1]+=$'\n'"Nessuno script eseguito da sh."$'\n'; return; fi
  local names=(); for f in "${shfiles[@]}"; do names+=("/mnt/$(basename "$f")"); done
  tools_run -v "$S:/mnt:ro" shellcheck -s sh -f gcc "${names[@]}" >"$D/shellcheck.txt" 2>&1
  : >"$D/checkbashisms.txt"
  for f in "${names[@]}"; do tools_run -v "$S:/mnt:ro" checkbashisms -f -x "$f" >>"$D/checkbashisms.txt" 2>&1; done
  sed -i "s#/mnt/##g" "$D/shellcheck.txt" "$D/checkbashisms.txt"
  local nb
  # FAIL: bashismi (checkbashisms, o SC3xxx di shellcheck tranne SC3043 'local', supportato da dash)
  # WARN: errori shellcheck (severità error); i warning generici (quoting, ecc.) sono solo elencati
  nb=$(grep -c '^possible bashism' "$D/checkbashisms.txt")
  local n3 ne nw; n3=$(grep -E '\[SC3[0-9]{3}\]' "$D/shellcheck.txt" | grep -vc '\[SC3043\]'); ne=$(grep -E ': error:' "$D/shellcheck.txt" | grep -vcE '\[SC3[0-9]{3}\]'); nw=$(grep -cE ': warning:' "$D/shellcheck.txt")
  if ((nb > 0 || n3 > 0)); then set_status 1 FAIL; elif ((ne > 0)); then set_status 1 WARN; else set_status 1 OK; fi
  DET[1]+=$'\n'"checkbashisms: **$nb** possibili bashismi; shellcheck -s sh: **$n3** costrutti non POSIX (SC3xxx esclusa SC3043 \`local\`), **$ne** error, $nw warning totali (solo informativi). /bin/sh nuovo: ${SH_NEW}."$'\n'
  ((nb > 0)) && DET[1]+=$'\n```\n'"$(grep -A2 '^possible bashism' "$D/checkbashisms.txt" | head -60)"$'\n```\n'
  [[ -s $D/shellcheck.txt ]] && DET[1]+=$'\n```\n'"$(grep -E ': (error|warning):' "$D/shellcheck.txt" | head -40)"$'\n```\n'
}

# ---------------------------------------------------------------- 2. configurazione
check2() {
  log "2 configurazione"
  local f a b
  set_status 2 OK
  form() { jq -r ".[0].Config | ((.Entrypoint // []) + (.Cmd // [])) | if (.[0] == \"/bin/sh\" or .[0] == \"sh\") and .[1] == \"-c\" then \"shell\" else \"exec\" end" "$D/inspect-$1.json"; }
  diffw() { set_status 2 WARN; DET[2]+="- **WARN** $1"$'\n'; }
  for f in User Entrypoint Cmd WorkingDir StopSignal Healthcheck Volumes; do
    a=$(cfg old ".$f"); b=$(cfg new ".$f")
    if [[ $f == WorkingDir ]]; then [[ $a == '""' || $a == null ]] && a='"/"'; [[ $b == '""' || $b == null ]] && b='"/"'; fi
    [[ $a != "$b" ]] && diffw "\`$f\`: \`$a\` → \`$b\`"
  done
  a=$(form old); b=$(form new); [[ $a != "$b" ]] && diffw "forma ENTRYPOINT/CMD: $a → $b (in forma shell il PID 1 è /bin/sh: SIGTERM non inoltrato)"
  [[ $b == shell && $a == shell ]] && DET[2]+="- nota: ENTRYPOINT/CMD in forma shell in entrambe (PID 1 = sh)"$'\n'
  a=$(cfg old '.ExposedPorts // {} | keys'); b=$(cfg new '.ExposedPorts // {} | keys'); [[ $a != "$b" ]] && diffw "\`ExposedPorts\`: \`$a\` → \`$b\`"
  # Env per chiave
  local envdiff; envdiff=$(jq -n -r --slurpfile o "$D/inspect-old.json" --slurpfile n "$D/inspect-new.json" --arg exp "$EXPECTED_ENV" '
    def m(x): (x[0][0].Config.Env // []) | map(capture("^(?<k>[^=]*)=(?<v>.*)$")) | map({(.k): .v}) | add // {};
    (m($o)) as $a | (m($n)) as $b | ($exp | split(",")) as $e |
    (($a|keys) + ($b|keys) | unique)[] as $k |
    if ($a[$k] == $b[$k]) then empty
    elif ($e | index($k)) then "INFO\t`\($k)`: `\($a[$k] // "(assente)")` → `\($b[$k] // "(assente)")` (atteso col cambio di base)"
    else "WARN\tEnv `\($k)`: `\($a[$k] // "(assente)")` → `\($b[$k] // "(assente)")`" end')
  while IFS=$'\t' read -r lvl txt; do
    [[ -z $lvl ]] && continue
    if [[ $lvl == WARN ]]; then diffw "$txt"; else DET[2]+="- info $txt"$'\n'; fi
  done <<<"$envdiff"
  # identità runtime e WORKDIR
  local idO idN wO wN
  idO=$(run_in old "$USER_OLD" id 2>&1 | head -1); idN=$(run_in new "$USER_NEW" id 2>&1 | head -1)
  DET[2]+="- utente runtime vecchia (\`${USER_OLD:-root}\`): \`$idO\`"$'\n'"- utente runtime nuova (\`${USER_NEW:-root}\`): \`$idN\`"$'\n'
  local nO nN; nO=$(sed -E 's/\([^)]*\)//g' <<<"$idO" | grep -oE 'uid=[0-9]+ gid=[0-9]+'); nN=$(sed -E 's/\([^)]*\)//g' <<<"$idN" | grep -oE 'uid=[0-9]+ gid=[0-9]+')
  [[ $nO != "$nN" ]] && diffw "UID/GID runtime: \`$nO\` → \`$nN\` (volumi/file con proprietario numerico, securityContext, chown)"
  [[ $idN == *"no such user"* || $idN == *"unable to find user"* ]] && { set_status 2 FAIL; DET[2]+="- **FAIL** utente \`$USER_NEW\` inesistente nell'immagine nuova"$'\n'; }
  wO=$(run_in old "" stat -c '%u:%g %a' "$WD_OLD" 2>&1 | head -1); wN=$(run_in new "" stat -c '%u:%g %a' "$WD_NEW" 2>&1 | head -1)
  DET[2]+="- WORKDIR vecchia \`$WD_OLD\` proprietario/permessi \`$wO\`; nuova \`$WD_NEW\` \`$wN\`"$'\n'
  [[ $wO != "$wN" ]] && diffw "proprietario/permessi WORKDIR: \`$wO\` → \`$wN\`"
  # directory scrivibili dall'utente runtime (WORKDIR fino a profondità 2, esclusi node_modules, + /tmp)
  if [[ $nO == "uid=0 gid=0" && $nN == "uid=0 gid=0" ]]; then DET[2]+="- utente runtime root in entrambe: confronto directory scrivibili non significativo"$'\n'; return 0; fi
  local probe='for d in "$0" "$0"/* "$0"/*/* /tmp; do case "$d" in *node_modules*) continue;; esac; [ -d "$d" ] && [ -w "$d" ] && echo "$d"; done'
  run_in old "$USER_OLD" /bin/sh -c "$probe" "$WD_OLD" 2>/dev/null | sort >"$D/writable-old.txt"
  run_in new "$USER_NEW" /bin/sh -c "$probe" "$WD_NEW" 2>/dev/null | sort >"$D/writable-new.txt"
  local lost gained
  lost=$(comm -23 "$D/writable-old.txt" "$D/writable-new.txt" | tr '\n' ' '); gained=$(comm -13 "$D/writable-old.txt" "$D/writable-new.txt" | tr '\n' ' ')
  [[ -n $lost ]] && diffw "directory non più scrivibili dall'utente runtime: \`$lost\`"
  [[ -n $gained ]] && DET[2]+="- info: directory ora scrivibili (prima no): \`$gained\`"$'\n'
  return 0
}

# ---------------------------------------------------------------- 3. moduli nativi
check3() {
  log "3 moduli nativi"
  local -a files=(); mapfile -t files < <(cd "$R" && find . -xdev -type f -name '*.node' 2>/dev/null | sed 's#^\.##' | sort)
  if ((${#files[@]} == 0)); then set_status 3 OK; DET[3]="Nessun file \`*.node\` nell'immagine."$'\n'; return; fi
  local f mach tag load=() rows=() badarch=()
  : >"$D/native.jsonl"
  for f in "${files[@]}"; do
    tag=""
    if [[ $(head -c4 "$R$f" | od -An -tx1 | tr -d ' \n') != 7f454c46 ]]; then tag="non-ELF (altra piattaforma)"
    else
      mach=$(od -An -tx1 -j18 -N2 "$R$f" | tr -d ' \n')
      if [[ $mach != "$ELF_MACHINE" ]]; then
        tag="ELF non $ARCH (e_machine $mach)"
        if [[ $f == */build/Release/* ]] || grep -qE -- "$ARCH_PATH_RE" <<<"$f"; then tag="**ELF non $ARCH in percorso $ARCH/build (e_machine $mach): architettura errata**"; badarch+=("$f"); fi
      fi
    fi
    if [[ -n $tag ]]; then rows+=("| \`$f\` | $tag | saltato |"); continue; fi
    load+=("$f")
  done
  if ((HAS_NODE == 0)); then set_status 3 WARN; DET[3]+="Node assente nell'immagine nuova: moduli non caricabili."$'\n'; return; fi
  if ((${#load[@]})); then
    timeout 600 docker run --rm --network none --pull never --platform "$PLATFORM" ${USER_NEW:+--user "$USER_NEW"} -v "$SCRIPT_DIR/inimage:/ffcompat:ro" \
      --entrypoint node "$NEW" /ffcompat/probe.cjs native "${load[@]}" >"$D/native.jsonl.raw" 2>"$D/native.err"
  else : >"$D/native.jsonl.raw"; fi
  # eccezioni (lib/exceptions-native.jq), es. varianti musl accanto alle glibc
  if ! jq -c --argjson ex "$EXC" -f "$SCRIPT_DIR/lib/exceptions-native.jq" "$D/native.jsonl.raw" >"$D/native.jsonl"; then
    set_status 3 FAIL; DET[3]+="- **FAIL** applicazione delle eccezioni fallita (regex non valida in .native?): controllo non eseguito"$'\n'; return
  fi
  rm -f "$D/native.jsonl.raw"
  local nok nfail nmusl nexc
  nok=$(jq -s '[.[]|select(.ok)]|length' "$D/native.jsonl"); nfail=$(jq -s '[.[]|select((.ok|not) and (.excepted|not))]|length' "$D/native.jsonl")
  nexc=$(jq -s '[.[]|select(.excepted)]|length' "$D/native.jsonl")
  nmusl=0; for f in $(jq -r 'select(.excepted|not)|.file' "$D/native.jsonl"); do { [[ $f == *musl* ]] || grep -qa 'libc\.musl' "$R$f"; } && nmusl=$((nmusl + 1)); done
  DET[3]+="Trovati ${#files[@]} \`*.node\`; caricati ${#load[@]}: **$nok OK, $nfail falliti** (eccezioni escluse); musl: $nmusl; esclusi da eccezioni: $nexc."$'\n\n'
  DET[3]+="| file | esito | errore |"$'\n'"|---|---|---|"$'\n'
  DET[3]+=$(jq -r '"| `\(.file)` | \(if .ok then "OK" else "**KO**" end)\(if .excepted then " (eccezione: \(.excepted | gsub("\\|";"/")))" else "" end) | \(.error // "" | gsub("\\|";"/") | .[0:220]) |"' "$D/native.jsonl")$'\n'
  ((${#rows[@]})) && DET[3]+=$(printf '%s\n' "${rows[@]}")$'\n'
  # fallimenti non-musl = FAIL; fallimenti solo di binari musl = WARN (alternativa di piattaforma non selezionata?)
  local realfail
  realfail=$(jq -r 'select((.ok|not) and (.excepted|not))|.file' "$D/native.jsonl" | while read -r f; do { [[ $f == *musl* ]] || grep -qa 'libc\.musl' "$R$f"; } || echo "$f"; done | wc -l)
  if ((realfail > 0)); then set_status 3 FAIL; elif ((nmusl > 0 || nfail > 0)); then set_status 3 WARN; else set_status 3 OK; fi
  ((${#badarch[@]})) && { set_status 3 WARN; DET[3]+=$'\n'"**WARN** ${#badarch[@]} binari di architettura errata (non $ARCH) in percorsi $ARCH/build: node_modules installati su un'altra piattaforma (es. stage \`--platform=\$BUILDPLATFORM\`)."$'\n'; }
  # prova di require() dei pacchetti che usano i moduli nativi (verità a runtime), nuova vs vecchia
  local pk=(); mapfile -t pk < <(printf '%s\n' "${files[@]}" | sed -nE 's#.*/node_modules/((@[^/]+/)?[^/]+)/.*#\1#p' | sort -u)
  local parents=(); mapfile -t parents < <(tools_run -v "$R:/rootfs:ro" node /tools/native-parents.mjs /rootfs "$WD_NEW" "${pk[@]}" 2>/dev/null | sort -u | head -40)
  if ((${#parents[@]})); then
    timeout 600 docker run --rm --network none --pull never --platform "$PLATFORM" ${USER_NEW:+--user "$USER_NEW"} -v "$SCRIPT_DIR/inimage:/ffcompat:ro" \
      --entrypoint node "$NEW" /ffcompat/probe.cjs require "$WD_NEW" "${parents[@]}" >"$D/native-require-new.jsonl" 2>/dev/null
    timeout 600 docker run --rm --network none --pull never --platform "$PLATFORM" ${USER_OLD:+--user "$USER_OLD"} -v "$SCRIPT_DIR/inimage:/ffcompat:ro" \
      --entrypoint node "$OLD" /ffcompat/probe.cjs require "$WD_OLD" "${parents[@]}" >"$D/native-require-old.jsonl" 2>/dev/null
    DET[3]+=$'\n'"require() dei pacchetti che usano moduli nativi (nuova | vecchia):"$'\n\n'"| pacchetto | nuova | vecchia |"$'\n'"|---|---|---|"$'\n'
    local pkg rn ro nnew=0 npre=0
    for pkg in "${parents[@]}"; do
      rn=$(jq -r --arg p "$pkg" 'select(.pkg==$p) | if .ok then "ok" else "KO: " + (.error // "" | gsub("\\|";"/") | .[0:160]) end' "$D/native-require-new.jsonl")
      ro=$(jq -r --arg p "$pkg" 'select(.pkg==$p) | if .ok then "ok" else "KO: " + (.error // "" | gsub("\\|";"/") | .[0:160]) end' "$D/native-require-old.jsonl" 2>/dev/null)
      DET[3]+="| \`$pkg\` | ${rn:-n/d} | ${ro:-n/d} |"$'\n'
      if [[ $rn == KO* ]]; then if [[ $ro == ok ]]; then nnew=$((nnew + 1)); else npre=$((npre + 1)); fi; fi
    done
    ((nnew > 0)) && { set_status 3 FAIL; DET[3]+=$'\n'"**FAIL** $nnew pacchetti nativi non caricabili nella nuova ma ok nella vecchia."$'\n'; }
    ((npre > 0)) && { set_status 3 WARN; DET[3]+=$'\n'"**WARN** $npre pacchetti nativi non caricabili né nella nuova né nella vecchia (preesistente)."$'\n'; }
  fi
  ((nmusl > 0)) && DET[3]+=$'\n'"Binari musl presenti: su Debian/glibc non si caricano; WARN se esiste l'alternativa glibc caricata correttamente, da verificare quale viene selezionata a runtime."$'\n'
}

# ---------------------------------------------------------------- 4. engines
check4() {
  log "4 engines"
  if [[ -z $(find "$R" -xdev -type d -name node_modules -print -quit 2>/dev/null) ]]; then set_status 4 N/A; DET[4]="Nessun node_modules nell'immagine."$'\n'; return; fi
  if ! tools_run -v "$R:/rootfs:ro" node /tools/engines.mjs /rootfs "$NODE_TARGET" "$WD_NEW" >"$D/engines.jsonl" 2>"$D/engines.err"; then
    set_status 4 WARN; DET[4]+="- **WARN** engines.mjs terminato con errore, risultati parziali: $(head -3 "$D/engines.err")"$'\n'
  fi
  local tot bad inv
  tot=$(jq -s 'length' "$D/engines.jsonl"); bad=$(jq -s '[.[]|select(.ok==false and .scope!="base")]|length' "$D/engines.jsonl")
  inv=$(jq -s '[.[]|select(.invalid)]|length' "$D/engines.jsonl")
  ((bad > 0)) && set_status 4 WARN || set_status 4 OK
  DET[4]+="$tot package.json con \`engines.node\`; **$bad** non includono $NODE_TARGET (esclusa la base npm); $inv range non validi."$'\n'
  if ((bad > 0)); then
    DET[4]+=$'\n'"| pacchetto | versione | engines.node | ambito | file |"$'\n'"|---|---|---|---|---|"$'\n'
    DET[4]+=$(jq -r 'select(.ok==false and .scope!="base") | "| \(.name) | \(.version) | `\(.range)` | \(.scope) | `\(.file)` |"' "$D/engines.jsonl" | sort -u | head -80)$'\n'
  fi
  ((inv > 0)) && DET[4]+=$'\n'"Range non validi: "$(jq -r 'select(.invalid)|"\(.name)@\(.version) `\(.range|tostring)`"' "$D/engines.jsonl" | head -10 | paste -sd ';' -)$'\n'
}

# ---------------------------------------------------------------- 5. API rimosse / deprecate
check5() {
  log "5 API rimosse/deprecate"
  local slow=0
  if ((HAS_NODE)); then
    timeout 120 docker run --rm --network none --pull never --platform "$PLATFORM" ${USER_NEW:+--user "$USER_NEW"} -v "$SCRIPT_DIR/inimage:/ffcompat:ro" \
      --entrypoint node "$NEW" /ffcompat/probe.cjs info >"$D/node-info.json" 2>/dev/null
    [[ $(jq -r '.present["buffer.SlowBuffer"]' "$D/node-info.json" 2>/dev/null) == undefined ]] && slow=1
  fi
  if ! tools_run -v "$R:/rootfs:ro" node /tools/api-scan.mjs /rootfs "$WD_NEW" "$OLD_MAJOR" "$slow" >"$D/api.jsonl.raw" 2>"$D/api.err"; then
    set_status 5 WARN; DET[5]+="- **WARN** api-scan terminato con errore, risultati parziali: $(head -3 "$D/api.err")"$'\n'
  fi
  # eccezioni (lib/exceptions-api.jq): un errore qui non deve far passare il controllo come OK
  if ! jq -c --argjson ex "$EXC" -f "$SCRIPT_DIR/lib/exceptions-api.jq" "$D/api.jsonl.raw" >"$D/api.jsonl"; then
    set_status 5 FAIL; DET[5]+="- **FAIL** applicazione delle eccezioni fallita (regex non valida in .api?): controllo non eseguito"$'\n'; return
  fi
  rm -f "$D/api.jsonl.raw"
  local nexc; nexc=$(jq -s '[.[]|select(.excepted)]|length' "$D/api.jsonl")
  if ((nexc > 0)); then
    DET[5]+="Occorrenze escluse da eccezioni: **$nexc**"$'\n\n'"$(jq -rs 'map(select(.excepted)) | group_by(.excepted)[] | "- \(.[0].excepted): " + (group_by(.rule + " " + (.pkg // "-"))
      | map("`\(.[0].rule)` in \(.[0].pkg // "-") (\(length))") | join(", "))' "$D/api.jsonl")"$'\n\n'
    jq -c 'select(.excepted|not)' "$D/api.jsonl" >"$D/api-counted.jsonl"
  else cp "$D/api.jsonl" "$D/api-counted.jsonl"; fi
  # flag CLI rimossi in Env/Entrypoint/Cmd
  local flags; flags=$(jq -r '.[0].Config | [(.Env // [])[], (.Entrypoint // [])[], (.Cmd // [])[]] | .[]' "$D/inspect-new.json" | grep -oE -- '--(trace-atomics-wait|no-experimental-fetch|no-experimental-global-webcrypto|no-experimental-global-customevent)\b' | sort -u | tr '\n' ' ')
  [[ -n $flags ]] && { set_status 5 FAIL; DET[5]+="- **FAIL** flag CLI rimossi in Env/Entrypoint/Cmd: \`$flags\`"$'\n'; }
  if [[ ! -s $D/api-counted.jsonl ]]; then set_status 5 OK; DET[5]+="Nessun uso trovato (old node major $OLD_MAJOR → $NODE_TARGET)."$'\n'; [[ -s $D/api.err ]] && DET[5]+="stderr: $(head -3 "$D/api.err")"$'\n'; return; fi
  # require() in-image dei pacchetti con chiamate ad API rimosse (verifica che almeno il caricamento non fallisca)
  local pkgs=(); mapfile -t pkgs < <(jq -r 'select(.kind=="removed" and .scope=="dep" and .newSinceOld and (.testish|not)) | .pkg' "$D/api-counted.jsonl" | sort -u | head -40)
  : >"$D/api-require.jsonl"
  if ((HAS_NODE && ${#pkgs[@]})); then
    timeout 600 docker run --rm --network none --pull never --platform "$PLATFORM" ${USER_NEW:+--user "$USER_NEW"} -v "$SCRIPT_DIR/inimage:/ffcompat:ro" \
      --entrypoint node "$NEW" /ffcompat/probe.cjs require "$WD_NEW" "${pkgs[@]}" >"$D/api-require.jsonl" 2>/dev/null
  fi
  local rem_app rem_dep run_app run_dep
  rem_app=$(jq -s '[.[]|select(.kind=="removed" and (.scope=="app" or .scope=="other") and .newSinceOld)]|length' "$D/api-counted.jsonl")
  rem_dep=$(jq -s '[.[]|select(.kind=="removed" and .scope=="dep" and .newSinceOld)]|length' "$D/api-counted.jsonl")
  run_app=$(jq -s '[.[]|select(.kind=="runtime" and (.scope=="app" or .scope=="other") and .newSinceOld)]|length' "$D/api-counted.jsonl")
  run_dep=$(jq -s '[.[]|select(.kind=="runtime" and .scope=="dep" and .newSinceOld)]|length' "$D/api-counted.jsonl")
  local strong; strong=$(jq -s '[.[]|select(.kind=="removed" and .newSinceOld and .conf=="high" and (.guarded|not) and (.testish|not) and .scope!="base")]|length' "$D/api-counted.jsonl")
  local relevant; relevant=$(jq -s '[.[]|select(.newSinceOld and .conf!="low" and (.guarded|not) and (.testish|not) and .scope!="base")]|length' "$D/api-counted.jsonl")
  if ((strong > 0)); then set_status 5 FAIL
  elif ((relevant > 0)); then set_status 5 WARN; else set_status 5 OK; fi
  DET[5]+="Regola esito: FAIL = API rimossa, confidenza alta, non protetta, fuori da test; WARN = altre occorrenze a confidenza media/alta non protette ($relevant); le occorrenze a bassa confidenza (minificato, nomi generici) sono solo elencate."$'\n'

  DET[5]+="Node vecchio major $OLD_MAJOR → $NODE_TARGET. API **rimosse**: app $rem_app, dipendenze $rem_dep (di cui $strong ad alta confidenza, non protette da feature-detection, fuori da test). **Deprecazioni runtime** nuove: app $run_app, dipendenze $run_dep."$'\n'
  [[ -s $D/node-info.json ]] && DET[5]+="Verifica empirica nel node nuovo: \`$(jq -c .present "$D/node-info.json")\`"$'\n'
  DET[5]+=$'\n'"| tipo | API | ambito | pacchetto | file:riga | protetta | test/esempio | confidenza | estratto |"$'\n'"|---|---|---|---|---|---|---|---|---|"$'\n'
  DET[5]+=$(jq -r 'select(.newSinceOld and .scope!="base") | "| \(.kind) | \(.rule) (\(.dep)) | \(.scope) | \(.pkg // "-") | `\(.file):\(.line)` | \(if .guarded then "sì" else "no" end) | \(if .testish then "sì" else "no" end) | \(.conf) | `\(.text | gsub("\\|";"/") | gsub("`";"'"'"'") | .[0:120])` |"' "$D/api-counted.jsonl" | sort | head -120)$'\n'
  local more; more=$(jq -s '[.[]|select(.newSinceOld and .scope!="base")]|length' "$D/api-counted.jsonl"); ((more > 120)) && DET[5]+="… ($more righe in totale, vedi api.jsonl)"$'\n'
  if [[ -s $D/api-require.jsonl ]]; then
    DET[5]+=$'\n'"require() dei pacchetti con API rimosse, nel node dell'immagine: "$(jq -r '"\(.pkg)=\(if .ok then "ok" else "KO: " + (.error // "" | .[0:150]) end)"' "$D/api-require.jsonl" | paste -sd ';' - | sed 's/;/; /g')$'\n'
  fi
  local pre; pre=$(jq -s '[.[]|select(.newSinceOld|not)]|length' "$D/api-counted.jsonl"); ((pre > 0)) && DET[5]+=$'\n'"($pre usi di API già rimosse/deprecate nel Node vecchio: preesistenti, in api.jsonl.)"$'\n'
}

# ---------------------------------------------------------------- 6. eslint-plugin-n
check6() {
  log "6 eslint n/no-deprecated-api"
  if [[ -z $REPO ]]; then set_status 6 N/A; DET[6]="--repo non fornito."$'\n'; return; fi
  if [[ -z $(find "$REPO" -name node_modules -prune -o -type f \( -name '*.js' -o -name '*.ts' -o -name '*.mjs' -o -name '*.cjs' \) -print -quit) ]]; then
    set_status 6 N/A; DET[6]="Nessun sorgente JS/TS nel repo."$'\n'; return
  fi
  tools_run -v "$REPO:/src:ro" node /tools/eslint-run.mjs /src "$NODE_TARGET" >"$D/eslint.jsonl" 2>"$D/eslint.err"
  local sum; sum=$(jq -c 'select(.summary)|.summary' "$D/eslint.jsonl")
  if [[ -z $sum ]]; then set_status 6 WARN; DET[6]="eslint non eseguito: $(head -5 "$D/eslint.err")"$'\n'; return; fi
  local hits files pe; hits=$(jq -r .hits <<<"$sum"); files=$(jq -r .files <<<"$sum"); pe=$(jq -r .parseErrors <<<"$sum")
  ((hits > 0)) && set_status 6 WARN || set_status 6 OK
  DET[6]+="$files file analizzati, **$hits** segnalazioni n/no-deprecated-api (versione >=$NODE_TARGET), $pe file non parsabili."$'\n'
  ((hits > 0)) && DET[6]+=$'\n'$(jq -r 'select(.file) | "- `\(.file):\(.line)` \(.message)"' "$D/eslint.jsonl" | head -60)$'\n'
  ((pe > 0)) && DET[6]+=$'\n'"File non parsabili (non analizzati): "$(jq -r '.parseErrorFiles[]' <<<"$sum" | head -5 | paste -sd ';' -)$'\n'
}

# ---------------------------------------------------------------- 7. smoke test
gen_env() { # env plausibile dal repo, senza segreti: .env.example/.sample/.template e compose
  local out=$1 f
  : >"$out.raw"
  if [[ -n $REPO ]]; then
    while IFS= read -r -d '' f; do
      grep -E '^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=' "$f" | sed -E 's/^[[:space:]]*(export[[:space:]]+)?//' >>"$out.raw"
    done < <(find "$REPO" -maxdepth 3 -name node_modules -prune -o -type f \( -name '.env.example' -o -name '.env.sample' -o -name '.env.template' -o -name 'env.example' -o -name '.env.dist' -o -name '*.env.example' \) -print0 2>/dev/null)
    while IFS= read -r -d '' f; do
      awk '/^[[:space:]]*environment:[[:space:]]*$/{e=1; ind=match($0,/[^ ]/); next}
           e { i=match($0,/[^ ]/); if (i<=ind && $0 !~ /^[[:space:]]*$/) {e=0; next}
               l=$0; sub(/^[[:space:]]*-[[:space:]]*/,"",l); sub(/^[[:space:]]*/,"",l);
               if (l ~ /^[A-Za-z_][A-Za-z0-9_]*=/) print l;
               else if (l ~ /^[A-Za-z_][A-Za-z0-9_]*:/) { k=l; sub(/:.*/,"",k); v=l; sub(/^[^:]*:[[:space:]]*/,"",v); print k "=" v } }' "$f" >>"$out.raw"
    done < <(find "$REPO" -maxdepth 3 -name node_modules -prune -o -type f \( -name 'docker-compose*.y*ml' -o -name 'compose*.y*ml' \) -print0 2>/dev/null)
  fi
  : >"$out"
  declare -A seen=()
  local line k v uk
  while IFS= read -r line; do
    k=${line%%=*}; v=${line#*=}; [[ -z $k || -n ${seen[$k]:-} ]] && continue; seen[$k]=1
    [[ $k == NODE_OPTIONS ]] && continue
    v=${v%%[[:space:]]#*}; v=${v#\"}; v=${v%\"}; v=${v#\'}; v=${v%\'}
    uk=${k^^}
    if [[ $uk =~ (PASS|SECRET|TOKEN|PRIVATE|CREDENTIAL|API_?KEY|ACCESS_KEY|_KEY$|^KEY$|SALT|SIGN|AUTH|COOKIE|DSN|WEBHOOK) ]]; then v="ffcompat-dummy-${k,,}"
    elif [[ $v == *'${'* || -z $v ]]; then
      if [[ $uk == *PORT* ]]; then v=3000; elif [[ $uk == *URL* || $uk == *URI* || $uk == *ENDPOINT* ]]; then v="http://ffcompat.invalid:1"
      elif [[ $uk == *HOST* ]]; then v=ffcompat.invalid; elif [[ $uk == NODE_ENV ]]; then v=production
      elif [[ $uk =~ (ENABLED|DEBUG|^USE_) ]]; then v=false
      elif [[ $uk =~ (_MIN$|_MINUTES|_SEC|_MS$|INTERVAL|TIMEOUT|TTL|COUNT|LIMIT|SIZE|MAX|_DAYS|_HOURS|RETRIES|CONCURRENCY|WORKERS) ]]; then v=5
      elif [[ $uk =~ (EMAIL|MAIL_FROM|_TO$) ]]; then v=ffcompat@example.invalid
      else v="ffcompat-dummy"; fi
    elif [[ $v =~ (amazonaws\.com|awmsuite\.com|azzurrodigitale) ]]; then v="http://ffcompat.invalid:1"
    fi
    printf '%s=%s\n' "$k" "$v" >>"$out"
  done <"$out.raw"
  rm -f "$out.raw"
}
smoke_one() { # $1 old|new  $2 envfile  -> scrive smoke-$1.{log,json}
  local which=$1 envf=$2 img; [[ $which == old ]] && img=$OLD || img=$NEW
  local c="$PREFIX-smoke-$SAFE-$which" no; no=$(jq -r '.[0].Config.Env // [] | map(select(startswith("NODE_OPTIONS=")))[0] // "" | sub("^NODE_OPTIONS=";"")' "$D/inspect-$which.json")
  docker rm -f "$c" >/dev/null 2>&1
  docker run -d --name "$c" --pull never --platform "$PLATFORM" --network none --env-file "$envf" -e "NODE_OPTIONS=${no:+$no }--trace-deprecation" "$img" >/dev/null 2>"$D/smoke-$which.err" || { echo '{"started":false}' >"$D/smoke-$which.json"; return; }
  local t=0 running=true
  while ((t < SMOKE_SECS)); do sleep 1; t=$((t + 1)); running=$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null); [[ $running == true ]] || break; done
  local stop_ms=null code early=false
  if [[ $running == true ]]; then
    local t0 t1; t0=$(date +%s%N); docker stop "$c" >/dev/null; t1=$(date +%s%N); stop_ms=$(((t1 - t0) / 1000000))
  else early=true; fi
  code=$(docker inspect -f '{{.State.ExitCode}}' "$c"); local oom; oom=$(docker inspect -f '{{.State.OOMKilled}}' "$c")
  docker logs "$c" >"$D/smoke-$which.log" 2>&1
  docker rm -f "$c" >/dev/null 2>&1
  # se l'app si è fermata da sola (servizi esterni mancanti), misura comunque docker stop durante l'avvio (dopo 2 s)
  local stop2=null code2=null
  if [[ $early == true ]]; then
    docker run -d --name "$c" --pull never --platform "$PLATFORM" --network none --env-file "$envf" -e "NODE_OPTIONS=${no:+$no }--trace-deprecation" "$img" >/dev/null 2>&1
    sleep 2
    if [[ $(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null) == true ]]; then
      local t0 t1; t0=$(date +%s%N); docker stop "$c" >/dev/null; t1=$(date +%s%N); stop2=$(((t1 - t0) / 1000000))
      code2=$(docker inspect -f '{{.State.ExitCode}}' "$c")
    fi
    docker rm -f "$c" >/dev/null 2>&1
  fi
  jq -n --argjson t "$t" --argjson stop "$stop_ms" --argjson code "$code" --argjson early "$early" --arg oom "$oom" --argjson stop2 "$stop2" --argjson code2 "$code2" \
    '{started:true, seconds_alive:$t, exited_early:$early, stop_ms:$stop, exit_code:$code, oom:($oom=="true"), stop_at_2s_ms:$stop2, stop_at_2s_exit:$code2}' >"$D/smoke-$which.json"
}
check7() {
  if ((SMOKE == 0)); then set_status 7 N/A; DET[7]="Smoke test disattivato (--no-smoke)."$'\n'; return; fi
  log "7 smoke test (${SMOKE_SECS}s)"
  local envf src
  # un env-file dato puo' contenere segreti: resta fuori dalla cartella del report (che diventa un artifact)
  if [[ -n $ENV_FILE ]]; then envf="$WORK/$SAFE-smoke.env"; grep -v '^NODE_OPTIONS=' "$ENV_FILE" >"$envf"; src="--env-file (non copiato nel report)"
  else envf="$D/smoke.env"; gen_env "$envf"; src="generata da .env.example/compose del repo (valori segreti sostituiti con dummy, \`smoke.env\`)"; fi
  smoke_one old "$envf" & smoke_one new "$envf" & wait
  local o n; o=$(cat "$D/smoke-old.json"); n=$(cat "$D/smoke-new.json")
  DET[7]+="Env: $src ($(wc -l <"$envf") variabili), rete disabilitata, NODE_OPTIONS += --trace-deprecation."$'\n\n'
  DET[7]+="| | vecchia | nuova |"$'\n'"|---|---|---|"$'\n'
  local k; for k in seconds_alive exited_early stop_ms exit_code oom stop_at_2s_ms stop_at_2s_exit; do DET[7]+="| $k | $(jq -r ".$k" <<<"$o") | $(jq -r ".$k" <<<"$n") |"$'\n'; done
  if [[ $(jq -r .started <<<"$n") != true ]]; then set_status 7 FAIL; DET[7]+="- **FAIL** avvio fallito: $(head -3 "$D/smoke-new.err")"$'\n'; return; fi
  local dep_re='\[DEP[0-9]+\]|DeprecationWarning'
  local ext_re='ECONNREFUSED|ENOTFOUND|EAI_AGAIN|getaddrinfo|ENETUNREACH|EHOSTUNREACH|connect ETIMEDOUT|Connection refused|ECONNRESET|host not found|could not resolve|Network is unreachable|Redis|redis|postgres|Postgres|ioredis|SequelizeConnection|MongoNetwork|KnexTimeout|Unable to connect|ffcompat\.invalid|connection to server'
  local bad_re='exec format error|not found|Cannot find module|ERR_REQUIRE|SyntaxError|is not a function|EACCES|Permission denied|ERR_DLOPEN|invalid ELF|GLIBC|musl|Segmentation|Illegal instruction|bad substitution|unexpected operator|Syntax error'
  local depsO depsN; depsO=$(grep -oE "$dep_re.*" "$D/smoke-old.log" | sed -E 's/\(node:[0-9]+\) //' | sort -u); depsN=$(grep -oE "$dep_re.*" "$D/smoke-new.log" | sed -E 's/\(node:[0-9]+\) //' | sort -u)
  local depsNew; depsNew=$(comm -13 <(printf '%s\n' "$depsO") <(printf '%s\n' "$depsN") | grep -v '^$')
  grep -nE "$dep_re" -A6 "$D/smoke-new.log" | head -80 >"$D/smoke-new-deprecations.txt"
  local badN badO; badN=$(grep -E "$bad_re" "$D/smoke-new.log" | grep -vE "$ext_re" | sort -u | head -15); badO=$(grep -E "$bad_re" "$D/smoke-old.log" | grep -vE "$ext_re" | sort -u | head -15)
  local extN; extN=$(grep -cE "$ext_re" "$D/smoke-new.log")
  set_status 7 OK
  local earlyN earlyO stop code; earlyN=$(jq -r .exited_early <<<"$n"); earlyO=$(jq -r .exited_early <<<"$o"); stop=$(jq -r .stop_ms <<<"$n"); code=$(jq -r .exit_code <<<"$n")
  if [[ $earlyN == true ]]; then
    if [[ -n $badN && $badN != "$badO" ]]; then set_status 7 FAIL; DET[7]+="- **FAIL** il container nuovo si ferma dopo $(jq -r .seconds_alive <<<"$n") s (exit $code) con errori non dovuti a servizi esterni (vedi sotto)"$'\n'
    elif [[ $earlyO == false ]]; then set_status 7 WARN; DET[7]+="- **WARN** il nuovo si ferma dopo $(jq -r .seconds_alive <<<"$n") s (exit $code), il vecchio restava su"$'\n'
    else DET[7]+="- si fermano entrambi prima di ${SMOKE_SECS}s (servizi esterni mancanti: $extN righe di errore di connessione nel nuovo)"$'\n'; fi
    local s2 c2; s2=$(jq -r .stop_at_2s_ms <<<"$n"); c2=$(jq -r .stop_at_2s_exit <<<"$n")
    if [[ $s2 != null ]]; then
      DET[7]+="- docker stop durante l'avvio (2 s): nuova ${s2} ms exit $c2; vecchia $(jq -r .stop_at_2s_ms <<<"$o") ms exit $(jq -r .stop_at_2s_exit <<<"$o")"$'\n'
      if [[ $c2 == 137 ]]; then set_status 7 WARN; DET[7]+="- **WARN** stop durante l'avvio terminato con SIGKILL (137, ${s2} ms): SIGTERM non gestito (PID 1 senza handler)"$'\n'
      elif ((s2 > 2000)); then DET[7]+="- stop a 2 s lento (${s2} ms) ma exit $c2: l'app è uscita da sola (errore di avvio), non indicativo della gestione di SIGTERM"$'\n'; fi
    else DET[7]+="- stop non misurabile (container già fermo dopo 2 s)"$'\n'; fi
  else
    if ((stop > 2000)) || [[ $code == 137 ]]; then set_status 7 WARN; DET[7]+="- **WARN** docker stop: ${stop} ms, exit $code (vecchia: $(jq -r .stop_ms <<<"$o") ms, exit $(jq -r .exit_code <<<"$o")) — SIGTERM non gestito/inoltrato"$'\n'; fi
  fi
  [[ -n $depsN ]] && { set_status 7 WARN; DET[7]+="- **WARN** warning di deprecazione nel nuovo ($(wc -l <<<"$depsN") distinti; nuovi rispetto al vecchio: $(grep -c . <<<"$depsNew")):"$'\n```\n'"$depsN"$'\n```\n'; }
  [[ -n $badN ]] && DET[7]+="Errori (esclusi connessione) nel nuovo:"$'\n```\n'"$badN"$'\n```\n'
  [[ -n $badO ]] && DET[7]+="Errori (esclusi connessione) nel vecchio:"$'\n```\n'"$badO"$'\n```\n'
  DET[7]+="Ultime righe log nuovo:"$'\n```\n'"$(tail -15 "$D/smoke-new.log" | cut -c1-300)"$'\n```\n'
}

check1; check2; check3; check4; check5; check6; check7

TITLES=([1]="Script shell (sh/dash)" [2]="Configurazione vecchia vs nuova" [3]="Moduli nativi" [4]="engines.node" [5]="API Node rimosse/deprecate" [6]="eslint-plugin-n n/no-deprecated-api" [7]="Smoke test")
LINE="SUMMARY $NAME |"; for i in 1 2 3 4 5 6 7; do LINE+=" $i:${ST[$i]:-N/A}"; done
NFAIL=0; NWARN=0
for i in 1 2 3 4 5 6 7; do case ${ST[$i]:-N/A} in FAIL) NFAIL=$((NFAIL + 1)) ;; WARN) NWARN=$((NWARN + 1)) ;; esac; done
{
  head -n "$SUMMARY_POS" "$REPORT"
  echo "**Sintesi:** \`$LINE\`"; echo
  echo "| controllo | esito |"; echo "|---|---|"
  for i in 1 2 3 4 5 6 7; do echo "| $i. ${TITLES[$i]} | ${ST[$i]:-N/A} |"; done; echo
} >"$OUT/$SAFE.summary.md"
{
  cat "$OUT/$SAFE.summary.md"
  for i in 1 2 3 4 5 6 7; do echo "## $i. ${TITLES[$i]} — ${ST[$i]:-N/A}"; echo; printf '%s\n' "${DET[$i]:-}"; done
  echo "---"; echo "Dati grezzi: cartella \`$SAFE/\` accanto a questo report."
} >"$REPORT.tmp" && mv "$REPORT.tmp" "$REPORT"
jq -n --arg name "$NAME" --arg old "$OLD" --arg new "$NEW" --arg platform "$PLATFORM" --argjson fail "$NFAIL" --argjson warn "$NWARN" \
  --arg s1 "${ST[1]:-N/A}" --arg s2 "${ST[2]:-N/A}" --arg s3 "${ST[3]:-N/A}" --arg s4 "${ST[4]:-N/A}" --arg s5 "${ST[5]:-N/A}" --arg s6 "${ST[6]:-N/A}" --arg s7 "${ST[7]:-N/A}" \
  '{name: $name, old: $old, new: $new, platform: $platform, fail: $fail, warn: $warn,
    checks: {"1": $s1, "2": $s2, "3": $s3, "4": $s4, "5": $s5, "6": $s6, "7": $s7}}' >"$OUT/$SAFE.json"
printf '%s\t' "$NAME" >>"$OUT/summary.tsv"; for i in 1 2 3 4 5 6 7; do printf '%s\t' "${ST[$i]:-N/A}"; done >>"$OUT/summary.tsv"; echo "$OLD -> $NEW" >>"$OUT/summary.tsv"
echo "$LINE"
((NFAIL == 0))

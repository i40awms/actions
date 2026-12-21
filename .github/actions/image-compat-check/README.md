# image-compat-check

Composite action che confronta un'immagine container **vecchia** e una **nuova** dopo un cambio di base o di runtime (es. node Alpine/musl -> Debian trixie glibc, Node 22 -> 24). Produce un report markdown (artifact) e una sintesi nel job summary. **Fallisce solo se almeno un controllo e' FAIL**: i WARN non bloccano.

| # | controllo | FAIL | WARN |
|---|---|---|---|
| 1 | script eseguiti da `sh` (ENTRYPOINT/CMD, `*.sh` nella WORKDIR, `/docker-entrypoint.d`): `shellcheck -s sh` + `checkbashisms` | bashismi, interprete assente | errori shellcheck |
| 2 | configurazione (`docker inspect`): User, Entrypoint/Cmd e loro forma, WorkingDir, porte, Env, UID/GID, permessi WORKDIR, directory scrivibili | utente inesistente | ogni differenza non attesa |
| 3 | moduli nativi `*.node` caricati con il node della nuova immagine, poi `require()` dei pacchetti che li usano (nuova vs vecchia) | modulo non musl non caricabile, pacchetto ok nella vecchia e KO nella nuova | binari musl, architettura errata, KO anche nella vecchia |
| 4 | `engines.node` dei pacchetti vs versione di Node della nuova | - | range che non include la versione |
| 5 | API Node rimosse o con deprecazione runtime fra il Node vecchio e il nuovo (scansione del filesystem) | API rimossa, confidenza alta, non protetta, fuori da test; flag CLI rimossi | altre occorrenze a confidenza media/alta |
| 6 | `eslint-plugin-n` `n/no-deprecated-api` sui sorgenti (`source-path`) | - | segnalazioni |
| 7 | smoke test (opzionale): avvio senza rete con `--trace-deprecation`, `docker stop` | avvio fallito o uscita con errori non di connessione | si ferma dove la vecchia restava su, SIGTERM non gestito, deprecazioni |

## Uso

```yaml
jobs:
  compat:
    runs-on: [self-hosted, linux, arm64]
    steps:
      - uses: actions/checkout@v6.0.2      # solo se si usa source-path / exceptions dal repo
      - uses: i40awms/actions/.github/actions/image-compat-check@develop
        with:
          old-image: ${{ secrets.IMG_REGISTRY }}/my-app:develop_<sha-prima>
          new-image: ${{ secrets.IMG_REGISTRY }}/my-app:develop_${{ github.sha }}
          registry: ${{ secrets.IMG_REGISTRY }}
          source-path: .
          exceptions: .github/image-compat-exceptions.json
```

Il runner deve poter fare pull delle due immagini (login al registry gia' fatto) e avere `docker`, `bash` >= 4 e `jq`.

## Input

| input | default | |
|---|---|---|
| `old-image` | (obbligatorio) | immagine di riferimento, con tag o digest |
| `new-image` | (obbligatorio) | immagine da verificare |
| `registry` | `""` | registry di base-images, per la `FROM` dell'immagine strumenti; non serve con `tools-image` |
| `name` | nome del repository della nuova | nome nel report e nell'artifact |
| `source-path` | `""` | sorgenti in checkout: abilitano il controllo 6 e l'env generata per lo smoke test |
| `env-file` | `""` | file `KEY=VALUE` per lo smoke test; **non** viene copiato nel report |
| `exceptions` | `""` | file JSON di eccezioni (vedi sotto); vuoto = nessuna eccezione |
| `smoke` | `false` | `true` = esegue il controllo 7 |
| `smoke-seconds` | `20` | durata massima dello smoke test per immagine |
| `platform` | architettura del runner | `linux/amd64` o `linux/arm64` |
| `tools-image` | `""` | immagine strumenti gia' pronta: salta la build |
| `artifact-name` | `image-compat-check-<name>` | nome dell'artifact |

Output: `result` (`ok` / `fail` / `error`), `fail`, `warn` (numero di controlli), `report` (percorso del markdown sul runner).

L'artifact contiene `<name>.md` (report completo), `<name>.summary.md`, `<name>.json` (esiti per controllo) e la cartella `<name>/` con i dati grezzi: inspect, output di shellcheck/checkbashisms/eslint, JSON lines dei controlli, log dello smoke test.

## Architettura

Le immagini si confrontano sulla piattaforma `platform`, di default quella del runner: sui runner self-hosted leggeri (arm64) si confrontano i manifest arm64 delle due immagini (tag multi-arch o tag `-arm64`). Il controllo 3 usa l'`e_machine` ELF della piattaforma (x86_64 o aarch64) per riconoscere binari dell'architettura sbagliata. Per una piattaforma diversa da quella del runner serve QEMU (`docker/setup-qemu-action` prima dell'action): senza QEMU lo script si ferma subito con un errore esplicito, invece di produrre un report pieno di `exec format error`.

## Immagine strumenti

eslint, eslint-plugin-n, semver, shellcheck e checkbashisms girano in un container costruito da [`tools/Dockerfile`](tools/Dockerfile) sul runner, per la sua architettura, al primo uso nel job. Il tag e' `ffcompat-tools:<hash della cartella tools/>`, quindi su un runner che ha gia' l'immagine la build non si ripete. La build e' riproducibile:

- `FROM` = `base-images:node-24-slim-…` pinnata a tag e digest, dal registry passato in `registry`;
- pacchetti deb pinnati (`ARG` + commento `# renovate:` come in base-images);
- dipendenze npm bloccate da `package-lock.json` (`npm ci`).

La build dura circa 25 s con la base gia' scaricata. Infra non e' coperta da Renovate, quindi le pin si aggiornano a mano: per la base si prende il digest del nuovo tag node-24-slim, per i pacchetti deb `apt-cache policy` nella base, per npm si cambia `package.json` e si rigenera il lock con `npm install --package-lock-only`. Con `tools-image` si puo' usare un'immagine gia' pubblicata, che deve corrispondere a questa versione dell'action.

## Smoke test

Disattivato di default. Avvia la vecchia e la nuova **senza rete** (`--network none`) per `smoke-seconds` secondi, con `NODE_OPTIONS += --trace-deprecation`, poi misura `docker stop`. Senza i servizi d'appoggio (database, Redis, broker, API) molte applicazioni escono subito. Lo script se ne accorge: riconosce gli errori di connessione e confronta il comportamento con quello della vecchia, e per i container gia' fermi rifa' la prova di `docker stop` dopo 2 s. Restano comunque utili soprattutto i segnali forti: avvio impossibile, `Cannot find module`, `exec format error`, errori di shell, SIGKILL allo stop.

L'env viene da `env-file` oppure, senza, dai `.env.example`/`.env.sample`/`docker-compose*.yml` sotto `source-path`, con i valori che sembrano segreti sostituiti da dummy e host/URL puntati a `ffcompat.invalid`. Un `env-file` con segreti veri non finisce nel report, ma i log dell'app (`smoke-*.log`) si': non usare segreti di produzione.

## Eccezioni

File JSON, di default nessuno. Una voce esclude dai conteggi le occorrenze che corrispondono. Le occorrenze restano nei dati grezzi e il report riporta quante ne sono state escluse e con quale motivo.

- `api[]` (controllo 5): `rule` e' una sottostringa del nome della regola (es. `SlowBuffer`, `_headers`, `util.log`); `packages` e' la lista dei pacchetti, in cui `*` vale qualsiasi sequenza (es. `@fast-csv/*`); se `packages` e' vuota o manca vale ogni pacchetto. `reason` e' facoltativo.
- `native[]` (controllo 3): `path` e' una regex sul percorso del file `.node` nell'immagine; `reason` e' facoltativo.

Esempio: i falsi positivi noti in AWMS, da mettere nel repo che usa l'action (non sono default dell'action):

```json
{
  "api": [
    {
      "rule": "SlowBuffer",
      "packages": ["safe-buffer", "safer-buffer", "iconv-lite", "buffer-equal-constant-time"],
      "reason": "uso protetto o solo in percorsi legacy: SlowBuffer e' ancora presente in Node 24 (deprecazione runtime)"
    },
    {
      "rule": "_headers",
      "packages": ["superagent", "exceljs", "@fast-csv/*", "nodemailer", "websocket-driver"],
      "reason": "_headers su oggetti propri della libreria, non su OutgoingMessage"
    }
  ],
  "native": [
    {
      "path": "musl",
      "reason": "variante musl accanto a quella glibc: a runtime viene scelta la glibc"
    }
  ]
}
```

## Uso in locale

```bash
bash image-compat-check.sh --old <img> --new <img> --registry <registry-base-images> \
  [--repo <sorgenti>] [--exceptions file.json] [--env-file file.env] [--no-smoke] [--platform linux/amd64] [--out dir]
```

Exit code: 0 = nessun FAIL, 1 = almeno un FAIL, 2 = input non validi, 3 = immagini o strumenti non disponibili.

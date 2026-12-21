# registry-allowlist

Composite action che verifica da dove vengono le immagini citate dai Dockerfile del repo. Per ogni
riferimento a un'immagine esterna

- `FROM <immagine>` (esclusi `scratch` e i nomi di stage precedenti),
- `COPY --from=<immagine>` / `ADD --from=<immagine>` (esclusi stage e indici numerici),
- `RUN --mount=...,from=<immagine>`,
- la direttiva `# syntax=<immagine>` del frontend BuildKit (es. `docker/dockerfile:1` e' su Docker Hub),

il repository normalizzato (`host/percorso`, senza tag ne' digest) deve corrispondere a una voce
dell'allowlist. Le immagini senza host sono di **Docker Hub** e diventano `docker.io/<org>/<nome>`
(`docker.io/library/<nome>` per le Docker Official Images): passano solo se l'allowlist le cita
esplicitamente, per esempio un vendor che pubblica solo su Docker Hub.

L'action non verifica il pin a digest e non scarica immagini: legge solo i Dockerfile.

## Uso

```yaml
jobs:
  registries:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v6.0.2
      - uses: <org>/actions/.github/actions/registry-allowlist@develop
        with:
          mode: report          # introduzione graduale: solo segnalazioni
```

Servono `bash`, `python3` (solo libreria standard) e `git`.

## Input

| input | default | |
|---|---|---|
| `allowlist-file` | `.github/allowed-registries.txt` | allowlist nel repo consumatore; se il file non c'e' e `allowlist` e' vuoto vale il default qui sotto |
| `allowlist` | `""` | voci in linea, una per riga, sommate a quelle del file |
| `mode` | `enforce` | `enforce` fallisce (exit 1) con almeno un riferimento fuori allowlist; `report` produce solo warning e job summary |
| `dockerfiles` | `""` | Dockerfile da verificare, uno per riga; vuoto = tutti i file tracciati da git che si chiamano `Dockerfile*`, `dockerfile*` o `*.Dockerfile` |
| `build-args` | `""` | `KEY=VALUE` per risolvere le variabili nelle `FROM`, uno per riga; le `ARG` globali con default sono gia' risolte |
| `ignore` | `""` | riferimenti da saltare, senza tag (glob), uno per riga: build context (`COPY --from=<nome>` con `--build-context`/`additional_contexts`) e immagini costruite in locale (`FROM app/test:local` -> `app/test`) |
| `path` | `.` | radice del repo |

Output: `violations` (riferimenti fuori allowlist), `unresolved` (riferimenti con variabili non risolte:
warning, non verificati).

## Allowlist

Un pattern per riga, `#` per i commenti.

- Una voce senza host vale per Docker Hub: `grafana/*` = `docker.io/grafana/*`, `node` = `docker.io/library/node`.
- `*` e `?` non attraversano `/`; un `/*` finale vale per tutto cio' che sta sotto, a ogni livello
  (`gcr.io/distroless/*` copre `gcr.io/distroless/static-debian12`, non `gcr.io/distroless`).
- `docker.io`, `index.docker.io` e `registry-1.docker.io` sono equivalenti.

Default, se il repo non ha l'allowlist e l'input `allowlist` e' vuoto:

```text
*.dkr.ecr.*.amazonaws.com/*   # ECR privati (incluse le pull-through cache)
public.ecr.aws/*              # ECR Public Gallery
```

Esempio di file nel repo consumatore:

```text
# registry interni e mirror affidabili
123456789012.dkr.ecr.eu-west-1.amazonaws.com/*
public.ecr.aws/*
gcr.io/distroless/*
mcr.microsoft.com/dotnet/*
# vendor che pubblicano solo su Docker Hub
grafana/*
prom/*
```

## Prova in locale

```bash
python3 registry-allowlist.py --root ~/src/mio-repo --mode report   # allowlist: <root>/.github/allowed-registries.txt
```

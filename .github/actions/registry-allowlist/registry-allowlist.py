#!/usr/bin/env python3
"""Vedi action.yml e README.md.

Ogni immagine esterna citata dai Dockerfile (FROM, COPY --from=<immagine>, RUN --mount=...,from=<immagine>,
direttiva # syntax=<immagine>)
deve avere registry/repository in una allowlist di pattern glob. Le immagini senza host (Docker Hub) sono
normalizzate in docker.io/<org>/<nome> (docker.io/library/<nome> per le ufficiali): passano solo con una voce
esplicita in allowlist.

Uso: registry-allowlist.py [--allowlist-file F] [--allowlist TESTO] [--build-arg K=V]... [--ignore NOME]...
                           [--mode enforce|report]
                           [--root DIR] [FILE...]
Senza FILE: i Dockerfile tracciati da git sotto --root (o tutti i file sotto --root fuori da git).
Exit: 0 ok o mode=report, 1 violazioni in mode=enforce, 2 errore d'uso.
"""
import argparse
import os
import re
import subprocess
import sys

DEFAULT_ALLOWLIST = [
    # ECR privati (qualunque account/regione) e la galleria pubblica di ECR.
    "*.dkr.ecr.*.amazonaws.com/*",
    "public.ecr.aws/*",
]
DOCKERHUB_HOSTS = {"docker.io", "index.docker.io", "registry-1.docker.io", "registry.hub.docker.com"}
DOCKERFILE_RE = re.compile(r"(^|/)([Dd]ockerfile[^/]*|[^/]+\.[Dd]ockerfile)$")
GH = bool(os.environ.get("GITHUB_ACTIONS"))


def normalize(ref):
    """Riferimento immagine -> repository normalizzato host/path, senza tag ne' digest."""
    ref = ref.split("@", 1)[0]
    first, _, rest = ref.partition("/")
    if rest and ("." in first or ":" in first or first == "localhost"):
        host, path = first.lower(), rest
    else:
        host, path = "docker.io", ref
    if host in DOCKERHUB_HOSTS:
        host = "docker.io"
    # Il tag e' dopo l'ultimo ':' dell'ultimo componente (la porta sta nell'host, gia' separato).
    last = path.rsplit("/", 1)
    if ":" in last[-1]:
        last[-1] = last[-1].split(":", 1)[0]
    path = "/".join(last)
    if host == "docker.io" and "/" not in path:
        path = "library/" + path
    return f"{host}/{path}"


def name_only(ref):
    """Riferimento senza tag ne' digest, cosi' come scritto (per l'opzione --ignore)."""
    ref = ref.split("@", 1)[0]
    head, _, last = ref.rpartition("/")
    return (head + "/" if head else "") + last.split(":", 1)[0]


def normalize_pattern(pat):
    """Le voci senza host valgono per Docker Hub: 'grafana/*' -> docker.io/grafana/*, 'node' -> docker.io/library/node."""
    first, _, rest = pat.partition("/")
    if rest and ("." in first or ":" in first or first == "localhost" or first == "*"):
        host = first.lower()
        return ("docker.io" if host in DOCKERHUB_HOSTS else host) + "/" + rest
    if not rest:
        return "docker.io/library/" + pat
    return "docker.io/" + pat


def compile_pattern(pat):
    """Glob con '*' e '?' che non attraversano '/'; un '/*' finale vale per tutto cio' che sta sotto, a ogni livello."""
    tail = pat.endswith("/*")
    body = pat[:-2] if tail else pat
    rx = "".join("[^/]*" if c == "*" else "[^/]" if c == "?" else re.escape(c) for c in body)
    return re.compile(rx + ("/.+" if tail else "") + r"\Z")


def parse_allowlist(text):
    out = []
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if line:
            out.append((line, compile_pattern(normalize_pattern(line))))
    return out


def logical_lines(path):
    """(numero di riga iniziale, istruzione) con le continuazioni unite e i commenti esclusi."""
    with open(path, encoding="utf-8", errors="replace") as fh:
        raw = fh.read().splitlines()
    buf, start = "", None
    for n, line in enumerate(raw, 1):
        s = line.rstrip("\r")
        if not buf and re.match(r"\s*#", s):
            continue
        if buf and re.match(r"\s*#", s):  # commenti dentro una continuazione: ignorati da BuildKit
            continue
        if start is None:
            start = n
        if re.search(r"\\\s*$", s):
            buf += re.sub(r"\\\s*$", " ", s)
            continue
        buf += s
        if buf.strip():
            yield start, buf.strip()
        buf, start = "", None
    if buf.strip():
        yield start, buf.strip()


VAR_RE = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)(?:(:?[-+])([^}]*))?\}|\$([A-Za-z_][A-Za-z0-9_]*)")


def expand(value, env):
    """Sostituzione delle variabili come in BuildKit; quelle senza valore restano tali (non verificabili)."""
    def sub(m):
        name, op, word = m.group(1) or m.group(4), m.group(2), m.group(3)
        val = env.get(name)
        if op is None:
            return val if val is not None else m.group(0)
        if op == ":-":
            return val if val else word
        if op == "-":
            return val if val is not None else word
        if op == ":+":
            return word if val else ""
        return word if val is not None else ""

    return VAR_RE.sub(sub, value)


def image_refs(path, build_args):
    """(riga, istruzione, riferimento espanso, riferimento originale) delle immagini esterne del Dockerfile."""
    global_args = dict(build_args)
    stages = set()
    seen_from = False
    # Direttiva "# syntax=<immagine>" del frontend BuildKit: solo nelle righe iniziali, prima di ogni istruzione.
    with open(path, encoding="utf-8", errors="replace") as fh:
        for n, line in enumerate(fh, 1):
            m = re.match(r"\s*#\s*([A-Za-z]+)\s*=\s*(\S+)", line)
            if not m:
                break
            if m.group(1).lower() == "syntax":
                yield n, "# syntax", m.group(2), m.group(2)
    for n, line in logical_lines(path):
        parts = line.split()
        instr = parts[0].upper()
        if instr == "ARG" and not seen_from:
            for tok in parts[1:]:
                k, eq, v = tok.partition("=")
                if k not in build_args:
                    global_args[k] = v.strip("\"'") if eq else global_args.get(k)
        elif instr == "FROM":
            seen_from = True
            args = [p for p in parts[1:] if not p.startswith("--")]
            if not args:
                continue
            orig = args[0]
            ref = expand(orig, global_args)
            if len(args) >= 3 and args[1].upper() == "AS":
                alias = args[2].lower()
            else:
                alias = None
            if ref.lower() not in stages and ref.lower() != "scratch":
                yield n, "FROM", ref, orig
            if alias:
                stages.add(alias)
        elif instr in ("COPY", "ADD"):
            for p in parts[1:]:
                if p.startswith("--from="):
                    src = p[len("--from="):]
                    if src.lower() not in stages and not src.isdigit():
                        yield n, "COPY --from", expand(src, global_args), src
                elif not p.startswith("--"):
                    break
        elif instr == "RUN":
            for m in re.finditer(r"--mount=(\S+)", line):
                opts = dict(o.partition("=")[::2] for o in m.group(1).split(","))
                src = opts.get("from")
                if src and src.lower() not in stages and not src.isdigit():
                    yield n, "RUN --mount from", expand(src, global_args), src


def list_dockerfiles(root):
    try:
        out = subprocess.run(["git", "-C", root, "ls-files", "-z"], check=True, capture_output=True).stdout
        files = [f for f in out.decode().split("\0") if f]
    except (subprocess.CalledProcessError, FileNotFoundError):
        files = []
        for d, dirs, names in os.walk(root):
            dirs[:] = [x for x in dirs if x not in (".git", "node_modules", "vendor")]
            files += [os.path.relpath(os.path.join(d, x), root) for x in names]
    return sorted(f for f in files if DOCKERFILE_RE.search(f) and os.path.isfile(os.path.join(root, f)))


def annotate(level, path, line, msg):
    if GH:
        print(f"::{level} file={path},line={line}::{msg}")
    else:
        print(f"{level.upper()}: {path}:{line}: {msg}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--allowlist-file", default=".github/allowed-registries.txt")
    ap.add_argument("--allowlist", default="")
    ap.add_argument("--build-arg", action="append", default=[])
    ap.add_argument("--ignore", action="append", default=[],
                    help="nome senza tag di un build context (additional_contexts) o di un'immagine costruita in locale; glob")
    ap.add_argument("--mode", default="enforce", choices=["enforce", "report"])
    ap.add_argument("--root", default=".")
    ap.add_argument("files", nargs="*")
    a = ap.parse_args()

    text, sources = "", []
    if a.allowlist_file:
        p = a.allowlist_file if os.path.isabs(a.allowlist_file) else os.path.join(a.root, a.allowlist_file)
        if os.path.isfile(p):
            with open(p, encoding="utf-8") as fh:
                text += fh.read() + "\n"
            sources.append(a.allowlist_file)
    if a.allowlist.strip():
        text += a.allowlist + "\n"
        sources.append("input allowlist")
    allow = parse_allowlist(text) if sources else parse_allowlist("\n".join(DEFAULT_ALLOWLIST))
    print("Allowlist: " + (", ".join(sources) if sources else "default dell'action") + f" ({len(allow)} voci)")

    build_args = {}
    for kv in a.build_arg:
        k, eq, v = kv.partition("=")
        if not eq:
            print(f"--build-arg senza '=': {kv}", file=sys.stderr)
            return 2
        build_args[k.strip()] = v.strip()

    ignore = [compile_pattern(i.strip()) for i in a.ignore if i.strip()]
    files = a.files or list_dockerfiles(a.root)
    violations, unresolved, checked = [], 0, 0
    for f in files:
        full = f if os.path.isabs(f) else os.path.join(a.root, f)
        for line, instr, ref, orig in image_refs(full, build_args):
            if any(rx.match(name_only(ref)) for rx in ignore):
                continue
            if "$" in name_only(ref):  # una variabile nel solo tag non impedisce la verifica
                unresolved += 1
                annotate("warning", f, line, f"{instr} {orig}: variabile non risolta (passarla in build-args), non verificato")
                continue
            checked += 1
            repo = normalize(ref)
            if any(rx.match(repo) for _, rx in allow):
                continue
            why = "Docker Hub diretto" if repo.startswith("docker.io/") else "registry/organizzazione"
            violations.append((f, line, instr, orig, repo))
            annotate("error" if a.mode == "enforce" else "warning", f, line,
                     f"{instr} {orig}: {why} non in allowlist ({repo})")

    print(f"{len(files)} Dockerfile, {checked} riferimenti verificati, {len(violations)} fuori allowlist, {unresolved} non risolti")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary and violations:
        with open(summary, "a", encoding="utf-8") as fh:
            fh.write("### Immagini fuori allowlist dei registry\n\n| file | riga | istruzione | immagine | repository |\n|---|---|---|---|---|\n")
            for f, line, instr, orig, repo in violations:
                fh.write(f"| `{f}` | {line} | {instr} | `{orig}` | `{repo}` |\n")
            fh.write(f"\nModalita': `{a.mode}`\n")
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a", encoding="utf-8") as fh:
            fh.write(f"violations={len(violations)}\nunresolved={unresolved}\n")
    return 1 if violations and a.mode == "enforce" else 0


if __name__ == "__main__":
    sys.exit(main())

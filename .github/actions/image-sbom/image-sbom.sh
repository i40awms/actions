#!/usr/bin/env bash
# Vedi action.yml. Input: IMAGE (<repo>:<tag> o <repo>@<digest>).
set -euo pipefail
repo=${IMAGE%@*}; repo=${repo%:*}
[[ $IMAGE == *@* ]] || [[ ${IMAGE##*/} == *:* ]] || { echo "::warning::$IMAGE senza tag ne' digest: niente SBOM"; exit 0; }
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
cd "$work"
cache="${RUNNER_TEMP:-/tmp}/trivy"

# ORAS_OPTS: solo per i test su un registry locale (--plain-http); Trivy legge da se' TRIVY_INSECURE.
oras() { command oras "$@" ${ORAS_OPTS:-}; }
desc=$(oras manifest fetch --descriptor "$IMAGE")
digest=$(jq -r .digest <<<"$desc"); media=$(jq -r .mediaType <<<"$desc")
sbom_ref() { oras discover --format json --artifact-type application/vnd.cyclonedx+json "$repo@$1" | jq -r '[.referrers[]?, .manifests[]?][0].digest // empty'; }
has_sbom() { [ -n "$(sbom_ref "$1")" ]; }
fetch_sbom() {  # $1 digest, $2 file: la SBOM gia' allegata a una piattaforma, per l'unione dell'index
  local ref dir; ref=$(sbom_ref "$1"); dir=$(mktemp -d -p .)
  oras pull --output "$dir" "$repo@$ref" >/dev/null && find "$dir" -name '*.json' -exec mv {} "$2" \; -quit
}
if has_sbom "$digest"; then echo "$repo@$digest ha gia' una SBOM"; exit 0; fi

attach() {  # $1 digest, $2 file
  oras attach --artifact-type application/vnd.cyclonedx+json "$repo@$1" "$2:application/vnd.cyclonedx+json" >/dev/null
  echo "SBOM allegata a $repo@$1"
}
scan() {  # $1 digest, $2 file
  trivy image --cache-dir "$cache" --image-src remote --no-progress --quiet --format cyclonedx --output "$2" "$repo@$1"
}

case "$media" in
  application/vnd.oci.image.index.v1+json | application/vnd.docker.distribution.manifest.list.v2+json)
    # Solo i manifest di piattaforma veri (niente attestazioni buildx con os "unknown").
    oras manifest fetch "$repo@$digest" | jq -r '.manifests[] | select(.platform.os != "unknown") | .digest' > platforms.txt
    i=0
    while read -r d; do
      i=$((i + 1))
      if has_sbom "$d"; then fetch_sbom "$d" "sbom-$i.cdx.json" || true; else scan "$d" "sbom-$i.cdx.json"; attach "$d" "sbom-$i.cdx.json"; fi
    done < platforms.txt
    ls sbom-*.cdx.json >/dev/null 2>&1 || { echo "::warning::nessuna SBOM di piattaforma per $repo@$digest"; exit 0; }
    jq -s --arg name "$repo" --arg digest "$digest" --arg serial "urn:uuid:$(cat /proc/sys/kernel/random/uuid)" '
      . as $all
      | .[0]
      | .serialNumber = $serial
      | .metadata.component = {"bom-ref": "index", type: "container", name: $name, version: $digest}
      | .components = ([$all[].metadata.component] + [$all[].components[]?] | unique_by(."bom-ref"))
      | .dependencies = ([{ref: "index", dependsOn: [$all[].metadata.component["bom-ref"]]}]
          + ([$all[].dependencies[]?] | group_by(.ref) | map({ref: .[0].ref, dependsOn: ([.[].dependsOn[]?] | unique)})))
    ' sbom-*.cdx.json > sbom-index.cdx.json
    attach "$digest" sbom-index.cdx.json ;;
  *)
    scan "$digest" sbom.cdx.json
    attach "$digest" sbom.cdx.json ;;
esac
echo "SBOM di \`$IMAGE\` (\`$digest\`) allegata in ECR" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

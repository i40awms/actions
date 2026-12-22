# Segna con "excepted": <motivo> le occorrenze di api-scan coperte da $ex.api: la regola contiene .rule
# e il pacchetto soddisfa uno dei glob di .packages (* = qualsiasi sequenza; lista vuota = ogni pacchetto).
def glob: "^" + (gsub("(?<c>[.+?^${}()|\\[\\]\\\\/])"; "\\\(.c)") | gsub("\\*"; ".*")) + "$";
. as $f
| ([($ex.api // [])[]
    | select(. as $r | ($f.rule | contains($r.rule))
        and ((($r.packages // []) | length) == 0 or any(($r.packages // [])[]; . as $p | ($f.pkg // "") | test($p | glob))))
    | (.reason // "eccezione")] | first) as $r
| if $r then . + {excepted: $r} else . end

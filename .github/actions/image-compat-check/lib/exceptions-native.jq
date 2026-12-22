# Segna con "excepted": <motivo> i moduli nativi il cui percorso soddisfa la regex di uno degli $ex.native[].path.
. as $f
| ([($ex.native // [])[] | select(. as $r | $f.file | test($r.path)) | (.reason // "eccezione")] | first) as $r
| if $r then . + {excepted: $r} else . end

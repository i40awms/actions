# Candidati all'esclusione "solo Windows" (FF-1908): vulnerabilita' (non soppresse) dei report Trivy JSON il cui
# titolo o descrizione dice che riguardano solo Windows. Non esclude niente: l'esclusione la fa la lista VEX.
# Input: i report Trivy JSON (jq -n ... inputs); $vex: gli ID (e alias) gia' nella VEX, da non riproporre.
# Output: un array di {id, severity, title, url, packages, artifacts}, un elemento per vulnerabilita'.

def windows_only:
  ((.Title // "") + " \n " + (.Description // "")) as $t
  # "non-Windows hosts" e simili dicono il contrario: il lookbehind li tiene fuori.
  | ($t | test("\\b(on|under) (microsoft )?windows\\b|(?<!non-)(?<!non )\\bwindows[- ]only\\b|\\bonly (on|affects?|impacts?|applies to) (microsoft )?windows\\b|(?<!non-)(?<!non )\\bwindows (systems?|platforms?|hosts?|machines?|environments?|servers?|installations?|applications?|clients?|users?|devices?)\\b"; "i"))
  # "... on Windows are unaffected": il testo dice che Windows NON e' colpito.
  and ($t | test("windows[^.]{0,40}\\b((are|is) (not|un)affected|unaffected)|not (used|affected|vulnerable|exploitable)[^.]{0,30}\\b(on|under) windows\\b"; "i") | not)
  and (
    # Un altro sistema operativo nominato (es. "Windows and Linux") esclude il candidato, a meno che il testo non
    # dica che le altre piattaforme non sono colpite.
    ($t | test("\\bnon[- ]windows\\b|\\b(linux|unix|macos|mac os|os x|darwin|posix|freebsd|openbsd|android|ios)\\b|all (supported )?(platforms|operating systems)|cross-platform issue"; "i") | not)
    or ($t | test("(other|non-windows|linux|unix|posix|macos)[^.]{0,80}\\b(are|is) (not|un)affected|not (affect|impact) (other|non-windows|linux|unix|posix)|(other|non-windows) (platforms|systems|operating systems)[^.]{0,40}\\bnot\\b"; "i"))
  );

def advisory:
  ([.References[]? | select(test("github\\.com/(advisories|[^/]+/[^/]+/security/advisories)/GHSA-"))][0]) // .PrimaryURL // "";

[inputs | (.ArtifactName // "?") as $a | .Results[]? | .Vulnerabilities[]?
  | select(windows_only)
  | select(([.VulnerabilityID] + [.VendorIDs[]?]) | any(. as $i | $vex | any(.[]; . == $i)) | not)
  | {id: .VulnerabilityID, pkg: .PkgName, version: .InstalledVersion, severity: (.Severity // "UNKNOWN"),
     title: (.Title // .Description // "" | .[0:140]), url: advisory, artifact: $a}]
| group_by(.id)
| map(.[0] + {packages: (map("\(.pkg) \(.version)") | unique), artifacts: (map(.artifact) | unique)} | del(.artifact, .pkg, .version))
| sort_by({"CRITICAL": 0, "HIGH": 1, "MEDIUM": 2, "LOW": 3}[.severity] // 4, .id)

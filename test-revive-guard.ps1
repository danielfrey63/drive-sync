# Tests for the listing lookup the revive guard (resync-guard.ps1 -OnlyNew)
# relies on: a candidate the last baseline knows must be found, whatever
# rclone escaped in its line or whichever Unicode form Drive reported.
#
#   pwsh -File test-revive-guard.ps1

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "config.ps1")
. (Join-Path $PSScriptRoot "bisync-index.ps1")

$failed = 0
function Check([string]$name, [bool]$ok) {
    if ($ok) { Write-Host "ok    $name" } else { Write-Host "FAIL  $name"; $script:failed++ }
}

$bs = [string][char]92
$nbsp = [string][char]0xA0
$uml = [string][char]0xE4                          # a with umlaut, NFC
$umlNfd = "a" + [string][char]0x308                # the same in NFD
$listing = Join-Path ([IO.Path]::GetTempPath()) "test-revive-guard-$PID.lst"
$lines = @(
    "# bisync listing v1 from 2026-12-03T07:19:24.418848200+0000"
    '-   142643 - - 2026-12-02T18:38:18.984000000+0000 "Develop/sem/deck-v3.pptx"'
    ('-       10 - - 2026-12-02T18:38:18.984000000+0000 "Docs/a' + $bs + 'u00a0b.txt"')
    ('-       10 - - 2026-12-02T18:38:18.984000000+0000 "Docs/say ' + $bs + '"hi' + $bs + '".txt"')
    ('-       10 - - 2026-12-02T18:38:18.984000000+0000 "Docs/Auftr' + $uml + 'ge.md"')
)
[IO.File]::WriteAllLines($listing, [string[]]$lines)
try {
    Check "escape: plain path unchanged" ((ConvertFrom-ListingPath "a/b c.txt") -ceq "a/b c.txt")
    Check 'escape:   becomes a no-break space' ((ConvertFrom-ListingPath ("a" + $bs + "u00a0b")) -ceq ("a" + $nbsp + "b"))
    Check "escape: \`" and \\ become plain" ((ConvertFrom-ListingPath ('x' + $bs + '"y' + $bs + $bs)) -ceq ('x"y' + $bs))

    $ask = @(
        "Develop/sem/deck-v3.pptx"            # known
        "Develop/sem/deck-v4.pptx"            # not in the listing
        ("Docs/a" + $nbsp + "b.txt")          # known through an escape
        'Docs/say "hi".txt'                   # known through escaped quotes
        ("Docs/Auftr" + $umlNfd + "ge.md")    # known, asked in NFD
    )
    $found = Find-ListingPaths $listing $ask
    Check "known path found" ($found.Contains("Develop/sem/deck-v3.pptx"))
    Check "unknown path not found" (-not $found.Contains("Develop/sem/deck-v4.pptx"))
    Check "escaped no-break space found" ($found.Contains("Docs/a" + $nbsp + "b.txt"))
    Check "escaped quotes found" ($found.Contains('Docs/say "hi".txt'))
    Check "NFD candidate found in its own spelling" ($found.Contains("Docs/Auftr" + $umlNfd + "ge.md"))
    Check "exactly four found" ($found.Count -eq 4)
}
finally { [IO.File]::Delete($listing) }

if ($failed) { Write-Host "$failed check(s) failed"; exit 1 }
Write-Host "all checks passed"

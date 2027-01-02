# Build assets/icons/chatsearch.ico and assets/icons/app.res from the ChatSearch SVG logo family.
$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$iconDir = Join-Path $repoRoot "assets\icons"
$glyph = Join-Path $iconDir "chatsearch-glyph.svg"
$mark = Join-Path $iconDir "chatsearch-mark.svg"
$outIco = Join-Path $iconDir "chatsearch.ico"
$rcFile = Join-Path $iconDir "app.rc"
$outRes = Join-Path $iconDir "app.res"

$inkscape = "C:\Program Files\Inkscape\bin\inkscape.com"
$magick = (Get-Command magick -ErrorAction Stop).Source
$rc = Get-ChildItem "C:\Program Files (x86)\Windows Kits\10\bin" -Recurse -Filter "rc.exe" |
    Where-Object { $_.FullName -match "\\x64\\" } |
    Sort-Object FullName -Descending |
    Select-Object -First 1 -ExpandProperty FullName

$tmpDir = Join-Path $env:LOCALAPPDATA "AgentWorkspace\temp\scratch\chatsearch-ico-build"
if (Test-Path $tmpDir) { Remove-Item $tmpDir -Recurse -Force }
New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null

$pngs = @()
foreach ($sz in @(16, 24, 32, 48, 64, 128, 256)) {
    $src = if ($sz -le 24) { $glyph } else { $mark }
    $out = Join-Path $tmpDir "$sz.png"
    & $inkscape $src --export-type=png --export-filename=$out --export-width=$sz --export-height=$sz | Out-Null
    $pngs += $out
}
& $magick @pngs $outIco
& $rc /nologo /fo $outRes $rcFile
Remove-Item $tmpDir -Recurse -Force
Write-Host "Built $outIco and $outRes"

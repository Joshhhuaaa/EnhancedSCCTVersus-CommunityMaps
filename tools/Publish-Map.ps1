# Publishes a map revision and re-signs index.signed, the file Reloaded's map browser reads.
#
#   tools\Publish-Map.ps1 -NewKey [-HeaderPath <Reloaded.Core\MapIndexSigningKey.h>]   once: creates the key pair
#   tools\Publish-Map.ps1 -Code FortX -Files <folder laid out like Packages>            every new map or revision
#   tools\Publish-Map.ps1 -Code AquaE -Files <changed files> -Enhanced <clean Enhanced>  a map Enhanced ships
#   tools\Publish-Map.ps1 -Code FortX -Upload                                          after testing a -Local revision
#   tools\Publish-Map.ps1 -Reindex                                                     after editing a map.json or preview.jpg
#
# Write maps\<Code>\map.json (code, title, authors, description, recommendedPlayers) before the first publish.
# A map Enhanced ships (shipped-maps.tsv) doesn't need one: it is made here, and -Enhanced supplies the required files
# not in -Files. shipped-files.tsv gives the shipped hashes, so Reloaded replaces an untouched shipped copy without backing it up.
# -Local puts the zip under releases\ instead of a GitHub release, for testing with a local index. -Upload then
# publishes that same revision to GitHub, so testing it does not cost a revision.
# The private key can put a map on every player's machine, so keep it out of the repo and back it up offline.
[CmdletBinding(DefaultParameterSetName = 'Publish')]
param(
    [Parameter(ParameterSetName = 'Publish', Mandatory = $true)][Parameter(ParameterSetName = 'Upload', Mandatory = $true)][string]$Code,
    [Parameter(ParameterSetName = 'Publish', Mandatory = $true)][string]$Files,
    [Parameter(ParameterSetName = 'Publish')][string]$Enhanced,
    [Parameter(ParameterSetName = 'Publish')][switch]$Local,
    [Parameter(ParameterSetName = 'Upload', Mandatory = $true)][switch]$Upload,
    [Parameter(ParameterSetName = 'Publish')][Parameter(ParameterSetName = 'Upload')][string]$Repo,
    [Parameter(ParameterSetName = 'Reindex', Mandatory = $true)][switch]$Reindex,
    [Parameter(ParameterSetName = 'NewKey', Mandatory = $true)][switch]$NewKey,
    [Parameter(ParameterSetName = 'NewKey')][string]$HeaderPath,
    [string]$KeyPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

if (-not $KeyPath) {
    $KeyPath = $DefaultKeyPath
}
if (-not $Repo) {
    $Repo = $DefaultRepo
}
$privateBlob = [System.Security.Cryptography.CngKeyBlobFormat]::EccPrivateBlob
$publicBlob = [System.Security.Cryptography.CngKeyBlobFormat]::EccPublicBlob

function Publish-Index {
    if (-not (Test-Path $KeyPath)) {
        throw "No private key at $KeyPath."
    }
    foreach ($folder in Get-MapFolders) {
        $problems = @(Test-Preview $folder)
        if ($problems.Count -gt 0) {
            throw "maps/$($folder.Name): $($problems -join '; ')"
        }
    }
    $previous = Read-SignedIndex
    $serial = 1
    if ($previous) {
        $serial = [long]([Text.Encoding]::UTF8.GetString($previous.Payload) | ConvertFrom-Json).serial + 1
    }

    # @(): PowerShell unwraps a one-map list into the map itself, and Reloaded only reads a list.
    $index = [ordered]@{ schema = $IndexSchema; serial = $serial; maps = @(Get-IndexEntries) }
    $payload = $Utf8NoBom.GetBytes(($index | ConvertTo-Json -Depth 8))
    $signer = New-Object System.Security.Cryptography.ECDsaCng ([System.Security.Cryptography.CngKey]::Import([IO.File]::ReadAllBytes($KeyPath), $privateBlob))
    $signature = ConvertTo-Hex $signer.SignData((Get-SignedMessage $payload), [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    if (-not (Test-IndexSignature $signature $payload)) {
        throw "The key at $KeyPath is not the one in signing-key.pub, so Reloaded would reject the index."
    }

    $signatureLine = [Text.Encoding]::ASCII.GetBytes("$signature`n")
    $file = New-Object byte[] ($signatureLine.Length + $payload.Length)
    [Array]::Copy($signatureLine, $file, $signatureLine.Length)
    [Array]::Copy($payload, 0, $file, $signatureLine.Length, $payload.Length)
    [IO.File]::WriteAllBytes($IndexPath, $file)
    Write-Host "Signed index.signed, serial $serial, $($index.maps.Count) maps."
}

function Get-ReleaseUrl([string]$Tag) {
    "https://github.com/$Repo/releases/download/$Tag/$Tag.zip"
}

# $Map is the published map.json, for the release's title.
function New-Release([string]$Tag, [string]$ZipPath, $Map) {
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
        throw 'Install the GitHub CLI (gh), or pass -Local to test with a local index.'
    }
    & gh release create $Tag $ZipPath --repo $Repo --title "$($Map.title) r$($Map.revision)" --notes "$($Map.title), revision $($Map.revision)."
    if ($LASTEXITCODE -ne 0) {
        throw 'gh release create failed.'
    }
}

if ($NewKey) {
    $KeyPath = [IO.Path]::GetFullPath($KeyPath)
    if ($KeyPath.StartsWith([IO.Path]::GetFullPath($RepoRoot) + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Keep the private key outside the repo.'
    }
    if (Test-Path $KeyPath) {
        throw "$KeyPath already exists."
    }
    if (Test-Path $PublicKeyPath) {
        throw "$PublicKeyPath already exists. Every Reloaded build only accepts indexes signed with it, so delete it by hand only if you mean to replace it."
    }

    $parameters = New-Object System.Security.Cryptography.CngKeyCreationParameters
    $parameters.ExportPolicy = [System.Security.Cryptography.CngExportPolicies]::AllowPlaintextExport
    # PowerShell passes $null to a string parameter as "", which would persist a key named "" in the user's key store.
    $key = [System.Security.Cryptography.CngKey]::Create([System.Security.Cryptography.CngAlgorithm]::ECDsaP256, [NullString]::Value, $parameters)
    New-Item -ItemType Directory -Force -Path (Split-Path $KeyPath) | Out-Null
    [IO.File]::WriteAllBytes($KeyPath, $key.Export($privateBlob))

    $public = $key.Export($publicBlob)
    [IO.File]::WriteAllText($PublicKeyPath, (ConvertTo-Hex $public) + "`n")
    $rows = for ($i = 0; $i -lt $public.Length; $i += 12) {
        '    ' + (($public[$i..($i + 11)] | ForEach-Object { '0x{0:X2}' -f $_ }) -join ', ') + ','
    }
    $header = @(
        '#pragma once'
        ''
        '// Written by the community maps repo''s tools/Publish-Map.ps1 -NewKey: the public half of the key that signs'
        '// index.signed, as a BCRYPT_ECCPUBLIC_BLOB.'
        'inline constexpr unsigned char MapIndexSigningKey[] = {'
        $rows
        '};'
        ''
    ) -join "`r`n"
    if ($HeaderPath) {
        [IO.File]::WriteAllText($HeaderPath, $header)
        Write-Host "Wrote $HeaderPath."
    }
    else {
        Write-Host $header
    }
    Write-Host "Private key: $KeyPath"
    Write-Host 'Back it up offline, commit signing-key.pub, and put the header in Reloaded.Core as MapIndexSigningKey.h.'
    return
}

if ($Reindex) {
    Publish-Index
    return
}

$mapDir = Join-Path $MapsDir $Code
$mapJsonPath = Join-Path $mapDir 'map.json'
$shippedMaps = Get-ShippedMaps
$isShippedMap = $shippedMaps.ContainsKey($Code)
$isNew = -not (Test-Path $mapJsonPath)
if ($isNew -and -not $isShippedMap) {
    throw "Write $mapJsonPath first, with code, title, authors, description and recommendedPlayers."
}
if (-not (Test-Path $KeyPath)) {
    throw "No private key at $KeyPath."
}
$map = if ($isNew) { $shippedMaps[$Code] } else { Read-MapJson $mapJsonPath }
if ([string]$map.code -cne $Code) {
    throw "$mapJsonPath has code '$($map.code)', not '$Code'."
}

if ($Upload) {
    $tag = "$Code-r$([int]$map.revision)"
    $zipPath = Join-Path $RepoRoot "releases\$tag\$tag.zip"
    if ([string]$map.archive.url -cne "releases/$tag/$tag.zip") {
        throw "$mapJsonPath does not list a -Local revision."
    }
    if (-not (Test-Path -LiteralPath $zipPath) -or (Get-Item -LiteralPath $zipPath).Length -ne [long]$map.archive.size -or
        (Get-Sha256 $zipPath) -cne [string]$map.archive.sha256) {
        throw "$zipPath is missing or is not the zip $mapJsonPath lists."
    }
    New-Release $tag $zipPath $map
    $map.archive.url = Get-ReleaseUrl $tag
    Write-Json $map $mapJsonPath
    Write-Host "Published $tag ($($map.archive.url))."
    Publish-Index
    return
}

$prohibited = Get-Prohibited
$shipped = Get-ShippedFiles
if ($isShippedMap -and $shipped.Count -eq 0) {
    throw "shipped-files.tsv is missing. Run tools\Update-Prohibited.ps1 -Install <clean Enhanced> first."
}
if ($Enhanced -and -not $isShippedMap) {
    throw "$Code is not in shipped-maps.tsv, so -Enhanced has nothing to supply."
}
$takenNames = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($folder in Get-MapFolders) {
    if ($folder.Name -eq $Code) {
        continue
    }
    $other = Read-MapJson (Join-Path $folder.FullName 'map.json')
    foreach ($file in @($other.files)) {
        $otherFolder = Get-PackageFolder ([string]$file.path)
        if ($otherFolder -and $otherFolder.Searched) {
            $takenNames[(Get-PackageName ([string]$file.path))] = $folder.Name
        }
    }
}

# The files are laid out as in the game's Packages folder: Maps\<Code>.sdc, MapsEd\<Code>.sdc, Sounds\<Code>.uas, ...
$root = (Resolve-Path -LiteralPath $Files).Path.TrimEnd('\')
$sources = @(Get-ChildItem -LiteralPath $root -File -Recurse)
$packages = foreach ($source in $sources) {
    $relative = $source.FullName.Substring($root.Length + 1)
    $parts = $relative -split '\\'
    $extension = $source.Extension.ToLowerInvariant()
    $folder = $null
    if ($parts.Count -eq 2) {
        $folder = $PackageFolders | Where-Object { $_.Folder -ieq $parts[0] -and $_.Extension -ceq $extension } | Select-Object -First 1
    }
    if (-not $folder) {
        throw "$relative is not a file the game reads from Packages. Lay the folder out as Packages is: Maps\$Code.sdc, MapsEd\$Code.sdc, Sounds\$Code.uas, Textures\..."
    }
    $name = Get-PackageName $source.Name
    if ($name -notmatch $CodePattern) {
        throw "${relative}: package names may only use letters, digits, '_' and '-'."
    }
    # The map package, its editor copy and its sound bank.
    if ($folder.Folder -ceq 'Maps' -or -not $folder.Searched) {
        if ($name -ne $Code) {
            throw "$relative must be named $Code$extension."
        }
        $name = $Code
    }
    if ($prohibited.Contains($name) -and -not $isShippedMap) {
        throw "$relative has the name of a package Enhanced ships. Only a map in shipped-maps.tsv may replace one."
    }
    if ($folder.Searched -and $takenNames.ContainsKey($name)) {
        throw "$relative has the name of a package in $($takenNames[$name])."
    }
    [pscustomobject]@{ Source = $source.FullName; Path = "Packages/$($folder.Folder)/$name$extension"; Name = $name; Searched = $folder.Searched }
}
$packages = @($packages)
if ($isShippedMap) {
    # Players keep what the last revision gave them, so a file it changed can't fall back to Enhanced's.
    foreach ($file in @($map.files | Where-Object { $_ -and [string]$_.sha256 -cne [string]$_.shipped })) {
        if (@($packages | Where-Object { $_.Path -ceq [string]$file.path }).Count -eq 0) {
            throw "$Code r$($map.revision) changed $($file.path), so $Files must have it too."
        }
    }
    if ($Enhanced) {
        foreach ($required in Get-RequiredFiles $Code) {
            if (@($packages | Where-Object { $_.Path -ceq $required }).Count -gt 0 -or -not $shipped.ContainsKey($required)) {
                continue
            }
            $source = Join-Path $Enhanced $required
            if (-not (Test-Path -LiteralPath $source) -or (Get-Sha256 $source) -cne $shipped[$required].Sha256) {
                throw "$source is missing or not Enhanced's own. Use a fresh Enhanced download."
            }
            $packages += [pscustomobject]@{ Source = (Resolve-Path -LiteralPath $source).Path; Path = $required
                Name = Get-PackageName $required; Searched = (Get-PackageFolder $required).Searched }
            Write-Host "Unchanged: $required"
        }
    }
}
$packages = @($packages | Sort-Object Path)
foreach ($package in @($packages | Where-Object { $_.Searched -and $shipped.ContainsKey($_.Path) })) {
    $otherMaps = @($shipped[$package.Path].UsedBy | Where-Object { $_ -ne $Code })
    if ($otherMaps.Count -gt 0) {
        Write-Warning "$($package.Path) replaces a package the shipped maps $($otherMaps -join ', ') also use, so it changes them too."
    }
}
foreach ($required in Get-RequiredFiles $Code) {
    if (@($packages | Where-Object { $_.Path -ceq $required }).Count -eq 0) {
        throw "$Files has no $($required.Substring('Packages/'.Length).Replace('/', '\')). Every map needs its package, its editor copy (MapsEd), its sound bank, with at least the win, lose and objective sounds, and its map settings (Textures\$Code-i.utc)."
    }
}
$duplicate = $packages | Where-Object Searched | Group-Object Name | Where-Object Count -gt 1 | Select-Object -First 1
if ($duplicate) {
    throw "Two packages are named $($duplicate.Name); the engine finds packages by name alone."
}

$revision = 1
if ((Test-Property $map 'revision') -and [int]$map.revision -ge 1) {
    $revision = [int]$map.revision + 1
}
$tag = "$Code-r$revision"
$zipName = "$tag.zip"
$stage = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stage | Out-Null
try {
    # Fixed timestamps, so the same packages always zip to the same bytes.
    $zipPath = Join-Path $stage $zipName
    $zip = [IO.Compression.ZipFile]::Open($zipPath, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($package in $packages) {
            $entry = $zip.CreateEntry($package.Path, [IO.Compression.CompressionLevel]::Optimal)
            $entry.LastWriteTime = New-Object DateTimeOffset 1980, 1, 1, 0, 0, 0, ([TimeSpan]::Zero)
            $entryStream = $entry.Open()
            $packageStream = [IO.File]::OpenRead($package.Source)
            try {
                $packageStream.CopyTo($entryStream)
            }
            finally {
                $packageStream.Dispose()
                $entryStream.Dispose()
            }
        }
    }
    finally {
        $zip.Dispose()
    }

    $url = if ($Local) { "releases/$tag/$zipName" } else { Get-ReleaseUrl $tag }
    $published = [ordered]@{
        code        = $Code
        title       = [string]$map.title
        authors     = @($map.authors | ForEach-Object { [string]$_ })
        description = [string]$map.description
        recommendedPlayers = $map.recommendedPlayers
        revision    = $revision
        updated     = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
        archive     = [ordered]@{ url = $url; size = (Get-Item -LiteralPath $zipPath).Length; sha256 = Get-Sha256 $zipPath }
        files       = @($packages | ForEach-Object {
                $file = [ordered]@{ path = $_.Path; size = (Get-Item -LiteralPath $_.Source).Length; sha256 = Get-Sha256 $_.Source }
                if ($isShippedMap -and $shipped.ContainsKey($_.Path)) {
                    $file.shipped = $shipped[$_.Path].Sha256
                }
                $file
            })
    }
    if (Test-Property $map 'playlists') {
        $published.playlists = @($map.playlists | ForEach-Object { [string]$_ })
    }
    if (Test-Property $map 'variant') {
        $published.variant = [string]$map.variant
    }
    $problems = @(Test-MapEntry ([pscustomobject]$published | ConvertTo-Json -Depth 8 | ConvertFrom-Json) $Code $prohibited $isShippedMap)
    if ($problems.Count -gt 0) {
        throw "map.json: $($problems -join '; ')"
    }

    if ($Local) {
        $releaseDir = Join-Path $RepoRoot "releases\$tag"
        New-Item -ItemType Directory -Force -Path $releaseDir | Out-Null
        Copy-Item -LiteralPath $zipPath -Destination $releaseDir -Force
    }
    else {
        New-Release $tag $zipPath $published
    }
    New-Item -ItemType Directory -Force -Path $mapDir | Out-Null
    Write-Json $published $mapJsonPath
    Write-Host "Published $tag ($url)."
    Publish-Index
}
finally {
    Remove-Item -LiteralPath $stage -Recurse -Force
}

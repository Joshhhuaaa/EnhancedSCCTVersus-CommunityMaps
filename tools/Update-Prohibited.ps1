# Rewrites prohibited.txt from an Enhanced install: every package name it ships, which no community map may
# reuse. Run it on every Enhanced release, with -HeaderPath to refresh Reloaded.Core's copy too.
# It also writes shipped-files.tsv: each file under Packages with its size and SHA-256 (Reloaded replaces an untouched shipped
# copy without a backup), and for a package, the shipped maps that import it.
#
#   tools\Update-Prohibited.ps1 -Install <Enhanced install> [-HeaderPath <Reloaded.Core\ProhibitedPackages.g.h>]
param(
    [Parameter(Mandatory = $true)][string]$Install,
    [string]$HeaderPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')

$packagesDir = Join-Path $Install 'Packages'
$systemDir = Join-Path $Install 'System'
if (-not (Test-Path $packagesDir) -or -not (Test-Path $systemDir)) {
    throw "$Install has no Packages and System folders."
}

$files = @(Get-ChildItem -LiteralPath $packagesDir -File -Recurse) + @(Get-ChildItem -LiteralPath $systemDir -File -Recurse -Filter '*.u')
# A name once listed stays: Reloaded releases still reserve it.
$names = [string[]]@(@($files | ForEach-Object { (Get-PackageName $_.Name).ToLowerInvariant() }) + @((Get-Prohibited).GetEnumerator()) | Select-Object -Unique)
[Array]::Sort($names, [StringComparer]::Ordinal)

$text = @('# Package names Enhanced ships, written by tools\Update-Prohibited.ps1. No community map may use one.') + $names
[IO.File]::WriteAllText($ProhibitedPath, ($text -join "`n") + "`n", $Utf8NoBom)
Write-Host "Wrote $($names.Count) names to prohibited.txt."

# The outermost packages a map imports. A map is a package, or zlib chunks of one: [uncompressed size][compressed
# size][zlib stream]. SCCT XORs each name byte with the low byte of its file offset, and follows every name index in
# the import table with a second compact index.
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Text;

public static class ScctPackage {
    const uint Tag = 0x9E2A83C1;

    static byte[] Load(string path) {
        byte[] file = File.ReadAllBytes(path);
        if (file.Length >= 4 && BitConverter.ToUInt32(file, 0) == Tag) {
            return file;
        }
        var output = new MemoryStream();
        int offset = 0;
        while (offset + 8 <= file.Length) {
            int uncompressed = BitConverter.ToInt32(file, offset);
            int compressed = BitConverter.ToInt32(file, offset + 4);
            if (uncompressed <= 0 || compressed <= 2 || offset + 8 + compressed > file.Length) {
                break;
            }
            // Past the 2-byte zlib header: DeflateStream reads the raw stream.
            using (var inflate = new DeflateStream(new MemoryStream(file, offset + 10, compressed - 2), CompressionMode.Decompress)) {
                inflate.CopyTo(output);
            }
            offset += 8 + compressed;
        }
        byte[] data = output.ToArray();
        if (data.Length < 4 || BitConverter.ToUInt32(data, 0) != Tag) {
            throw new InvalidDataException(path + " is not a package.");
        }
        return data;
    }

    static int Compact(byte[] data, ref int position) {
        int b = data[position++];
        bool negative = (b & 0x80) != 0;
        int value = b & 0x3F;
        if ((b & 0x40) != 0) {
            int shift = 6;
            do {
                b = data[position++];
                value |= (b & 0x7F) << shift;
                shift += 7;
            } while ((b & 0x80) != 0 && shift < 32);
        }
        return negative ? -value : value;
    }

    public static string[] ImportedPackages(string path) {
        byte[] data = Load(path);
        int nameCount = BitConverter.ToInt32(data, 12);
        int nameOffset = BitConverter.ToInt32(data, 16);
        int importCount = BitConverter.ToInt32(data, 28);
        int importOffset = BitConverter.ToInt32(data, 32);

        var names = new string[nameCount];
        int position = nameOffset;
        for (int i = 0; i < nameCount; i++) {
            int length = Compact(data, ref position);
            if (length < 0) {
                names[i] = Encoding.Unicode.GetString(data, position, -length * 2).TrimEnd('\0');
                position += -length * 2;
            }
            else {
                var raw = new byte[length];
                for (int j = 0; j < length; j++) {
                    raw[j] = (byte)(data[position + j] ^ ((position + j) & 0xFF));
                }
                names[i] = Encoding.GetEncoding(28591).GetString(raw).TrimEnd('\0');
                position += length;
            }
            position += 4;
        }

        var packages = new List<string>();
        position = importOffset;
        for (int i = 0; i < importCount; i++) {
            // Class package and class name, each a name index and its second index.
            for (int skip = 0; skip < 4; skip++) {
                Compact(data, ref position);
            }
            int outer = BitConverter.ToInt32(data, position);
            position += 4;
            string name = names[Compact(data, ref position)];
            Compact(data, ref position);
            if (outer == 0 && !packages.Contains(name)) {
                packages.Add(name);
            }
        }
        return packages.ToArray();
    }
}
'@

$packageFiles = @(Get-ChildItem -LiteralPath $packagesDir -File -Recurse)
$usedBy = New-Object 'System.Collections.Generic.Dictionary[string,System.Collections.Generic.List[string]]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($map in @($packageFiles | Where-Object { $_.Directory.Name -eq 'Maps' -and $_.Extension -eq '.sdc' })) {
    $code = Get-PackageName $map.Name
    foreach ($package in [ScctPackage]::ImportedPackages($map.FullName)) {
        if (-not $usedBy.ContainsKey($package)) {
            $usedBy[$package] = New-Object System.Collections.Generic.List[string]
        }
        $usedBy[$package].Add($code)
    }
}

$packagesRoot = (Resolve-Path -LiteralPath $packagesDir).Path.TrimEnd('\')
$shipped = [string[]]@(foreach ($file in $packageFiles) {
        $path = 'Packages/' + $file.FullName.Substring($packagesRoot.Length + 1).Replace('\', '/')
        $name = Get-PackageName $file.Name
        $maps = if ($usedBy.ContainsKey($name)) { ($usedBy[$name] | Sort-Object -Unique) -join ',' } else { '' }
        "$path`t$($file.Length)`t$(Get-Sha256 $file.FullName)`t$maps"
    })
[Array]::Sort($shipped, [StringComparer]::OrdinalIgnoreCase)
$text = @('# Every file Enhanced ships under Packages, written by tools\Update-Prohibited.ps1: path, size, SHA-256, and for a package the shipped maps that import it.') + $shipped
[IO.File]::WriteAllText($ShippedFilesPath, ($text -join "`n") + "`n", $Utf8NoBom)
Write-Host "Wrote $($shipped.Count) files to shipped-files.tsv."

if ($HeaderPath) {
    $rows = for ($i = 0; $i -lt $names.Length; $i += 8) {
        '    ' + (($names[$i..([Math]::Min($i + 7, $names.Length - 1))] | ForEach-Object { '"' + $_ + '"' }) -join ', ') + ','
    }
    $header = @(
        '#pragma once'
        ''
        '// Written by the community maps repo''s tools/Update-Prohibited.ps1: every package name Enhanced ships, lowercase.'
        'inline constexpr const char* ProhibitedPackages[] = {'
        $rows
        '};'
        ''
    ) -join "`r`n"
    [IO.File]::WriteAllText($HeaderPath, $header)
    Write-Host "Wrote $HeaderPath."
}

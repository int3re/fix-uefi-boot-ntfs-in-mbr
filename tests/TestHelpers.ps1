# Helpers shared by the Pester tests. Dot-source from BeforeAll.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '', Justification = 'Test helpers return byte[] via the unary comma and arrays of fake objects; the analyzer infers Object[].')]
param()

function ConvertFrom-HexFixture {
    <#
    .SYNOPSIS
        Parses a fixture file: '#' starts a comment, an optional 'XXXX:' offset prefix
        is ignored, everything else is hex byte pairs.
    #>
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory)][string]$Path)

    $sb = New-Object -TypeName 'System.Text.StringBuilder'
    foreach ($line in [IO.File]::ReadAllLines($Path)) {
        $text = ($line -replace '#.*$', '').Trim()
        if (-not $text) { continue }
        if ($text -match '^[0-9A-Fa-f]{4}:\s*(.*)$') { $text = $Matches[1] }
        [void]$sb.Append(($text -replace '\s', ''))
    }
    $hex = $sb.ToString()
    if (($hex.Length % 2) -ne 0) { throw "Odd number of hex digits in '$Path'." }
    $bytes = New-Object -TypeName 'byte[]' -ArgumentList ($hex.Length / 2)
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        $bytes[$i] = [Convert]::ToByte($hex.Substring($i * 2, 2), 16)
    }
    return , $bytes
}

function Get-Fixture {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory)][string]$Name)

    $dir = Join-Path -Path $PSScriptRoot -ChildPath 'fixtures'
    return , (ConvertFrom-HexFixture -Path (Join-Path -Path $dir -ChildPath ($Name + '.hex')))
}

function Copy-ByteArray {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory)][byte[]]$Bytes)

    return , ([byte[]]$Bytes.Clone())
}

function ConvertTo-PaddedSector {
    <#
    .SYNOPSIS
        Copies a 512-byte sector into a larger zero-filled buffer (for 4Kn tests).
    #>
    [CmdletBinding()]
    [OutputType([byte[]])]
    param(
        [Parameter(Mandatory)][byte[]]$Sector,
        [Parameter(Mandatory)][int]$Size
    )

    $buffer = New-Object -TypeName 'byte[]' -ArgumentList $Size
    [Array]::Copy($Sector, $buffer, [Math]::Min($Sector.Length, $Size))
    return , $buffer
}

function Get-GptHeaderSector {
    <#
    .SYNOPSIS
        A sector that starts with 'EFI PART' (enough for the signature check).
    #>
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([int]$SectorSize = 512)

    $sector = New-Object -TypeName 'byte[]' -ArgumentList $SectorSize
    $signature = [Text.Encoding]::ASCII.GetBytes('EFI PART')
    [Array]::Copy($signature, $sector, $signature.Length)
    return , $sector
}

function Initialize-DiskImage {
    <#
    .SYNOPSIS
        Writes a small fake disk image: LBA 0, LBA 1 and two zero sectors.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][byte[]]$Lba0,
        [int]$SectorSize = 512,
        [byte[]]$Lba1
    )

    if ($null -eq $Lba1) { $Lba1 = Get-GptHeaderSector -SectorSize $SectorSize }
    $image = New-Object -TypeName 'byte[]' -ArgumentList ($SectorSize * 4)
    [Array]::Copy($Lba0, 0, $image, 0, [Math]::Min($Lba0.Length, $SectorSize))
    [Array]::Copy($Lba1, 0, $image, $SectorSize, [Math]::Min($Lba1.Length, $SectorSize))
    [IO.File]::WriteAllBytes($Path, $image)
}

function Get-ImageSector {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$SectorSize = 512,
        [int]$Lba = 0
    )

    $all = [IO.File]::ReadAllBytes($Path)
    $sector = New-Object -TypeName 'byte[]' -ArgumentList $SectorSize
    [Array]::Copy($all, $Lba * $SectorSize, $sector, 0, $SectorSize)
    return , $sector
}

function Get-FileHashString {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Get-DiskImagePath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][int]$Number)

    return (Join-Path -Path $TestDrive -ChildPath ('disk{0}.img' -f $Number))
}

function Get-FakeDisk {
    <#
    .SYNOPSIS
        Body of the Get-Disk mock: returns the fake disks saved by Initialize-FakeDiskSet.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([uint32[]]$Number)

    $all = @(Import-Clixml -Path (Join-Path -Path $TestDrive -ChildPath 'disks.xml'))
    if ($null -eq $Number) { return $all }
    $match = @($all | Where-Object { $Number -contains $_.Number })
    if ($match.Count -eq 0) {
        throw "No MSFT_Disk objects found with property 'Number' equal to '$Number'."
    }
    return $match
}

function Get-BackupFile {
    [CmdletBinding()]
    [OutputType([System.IO.FileInfo])]
    param(
        [Parameter(Mandatory)][string]$Directory,
        [string]$Filter = 'lba0_disk*.bin'
    )

    if (-not (Test-Path -LiteralPath $Directory)) { return @() }
    return @(Get-ChildItem -LiteralPath $Directory -Filter $Filter)
}

function Initialize-FakeDiskSet {
    <#
    .SYNOPSIS
        Creates disk images in $TestDrive, saves the fake Get-Disk objects to
        $TestDrive\disks.xml (read by Get-FakeDisk) and returns them.
    .DESCRIPTION
        Each entry: Number, FriendlyName, PartitionStyle, LogicalSectorSize, Size, Lba0, Lba1.
        An entry with NoImage = $true gets no image file (simulates a read error).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object[]]$Definition
    )

    $disks = foreach ($d in $Definition) {
        $sectorSize = if ($d.ContainsKey('LogicalSectorSize')) { $d.LogicalSectorSize } else { 512 }
        $imagePath = Get-DiskImagePath -Number $d.Number
        if (Test-Path -LiteralPath $imagePath) { Remove-Item -LiteralPath $imagePath -Force }
        $noImage = $d.ContainsKey('NoImage') -and $d.NoImage
        if (-not $noImage) {
            $lba1 = if ($d.ContainsKey('Lba1')) { $d.Lba1 } else { $null }
            Initialize-DiskImage -Path $imagePath -Lba0 $d.Lba0 -SectorSize $sectorSize -Lba1 $lba1
        }
        [pscustomobject]@{
            Number            = $d.Number
            FriendlyName      = $d.FriendlyName
            PartitionStyle    = $d.PartitionStyle
            LogicalSectorSize = $sectorSize
            Size              = [uint64]2000409264 * 512
        }
    }
    $disks = @($disks)
    $disks | Export-Clixml -Path (Join-Path -Path $TestDrive -ChildPath 'disks.xml')
    return $disks
}

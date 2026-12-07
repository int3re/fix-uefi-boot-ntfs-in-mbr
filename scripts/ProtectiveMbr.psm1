#Requires -Version 5.1
<#
.SYNOPSIS
    Shared helpers for Test-NtfsVbrInMbr.ps1, Repair-ProtectiveMbr.ps1 and Restore-Lba0.ps1.

.DESCRIPTION
    The analysis functions work on byte arrays only and never touch a disk.
    Read-RawSector and Write-RawSector are the only functions that perform I/O.

    Layout of the first 512 bytes of LBA 0 on a GPT disk (UEFI specification, "Protective MBR"):

      0x000-0x1B7  Boot code                  unused by UEFI systems
      0x1B8-0x1BB  Unique MBR disk signature  unused, set to zero
      0x1BC-0x1BD  Unknown                    unused, set to zero
      0x1BE-0x1FD  Four partition records     one record of type 0xEE starting at LBA 1,
                                              the other three set to zero
      0x1FE-0x1FF  Signature                  55 AA

    The problem this module detects: bytes 0x000-0x1BD contain a file-system boot record
    (NTFS, FAT or exFAT) while bytes 0x1BE-0x1FF still form a valid protective MBR.
#>

Set-StrictMode -Version Latest

$script:MbrSize = 512
$script:BootAreaSize = 446          # bytes 0..445: boot code + disk signature + 2 reserved bytes
$script:PartitionTableOffset = 446
$script:PartitionRecordSize = 16
$script:SignatureOffset = 510
$script:ProtectiveType = 0xEE

function Assert-MbrBuffer {
    param([byte[]]$Sector)
    if ($null -eq $Sector -or $Sector.Length -lt $script:MbrSize) {
        $length = if ($null -eq $Sector) { 0 } else { $Sector.Length }
        throw "Expected at least $($script:MbrSize) bytes of sector data, got $length."
    }
}

function ConvertTo-HexString {
    <#
    .SYNOPSIS
        Formats bytes as space-separated hex pairs, e.g. 'EB 52 90'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [byte[]]$Bytes,

        [ValidateRange(0, [int]::MaxValue)]
        [int]$Offset = 0,

        [int]$Count = -1
    )

    if ($Count -lt 0) { $Count = $Bytes.Length - $Offset }
    if (($Offset + $Count) -gt $Bytes.Length) {
        throw "Range $Offset+$Count is outside the $($Bytes.Length)-byte buffer."
    }
    $parts = New-Object -TypeName 'System.Collections.Generic.List[string]'
    for ($i = $Offset; $i -lt ($Offset + $Count); $i++) {
        $parts.Add($Bytes[$i].ToString('X2'))
    }
    return ($parts -join ' ')
}

function Get-PrintableAscii {
    param([byte[]]$Bytes, [int]$Offset, [int]$Count)
    $chars = for ($i = $Offset; $i -lt ($Offset + $Count); $i++) {
        $b = $Bytes[$i]
        if ($b -ge 0x20 -and $b -le 0x7E) { [char]$b } else { '.' }
    }
    return (-join $chars)
}

function Get-FsBootSignature {
    <#
    .SYNOPSIS
        Detects a file-system boot record (VBR) at the start of a sector.
    .DESCRIPTION
        Returns 'NTFS', 'exFAT', 'FAT32' or 'FAT' (FAT12/FAT16), or $null when the sector
        does not start with a file-system boot record. A boot record must start with an
        x86 jump (EB xx 90 or E9 xx xx) and carry the file-system identifier at its
        standard offset:
          NTFS  - OEM ID 'NTFS    ' at 0x03
          exFAT - OEM ID 'EXFAT   ' at 0x03
          FAT32 - 'FAT32   ' at 0x52
          FAT   - 'FAT12   ', 'FAT16   ' or 'FAT     ' at 0x36
    .OUTPUTS
        System.String
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [byte[]]$Sector
    )

    Assert-MbrBuffer -Sector $Sector

    $hasJump = (($Sector[0] -eq 0xEB) -and ($Sector[2] -eq 0x90)) -or ($Sector[0] -eq 0xE9)
    if (-not $hasJump) { return $null }

    $ascii = [Text.Encoding]::ASCII
    $oemId = $ascii.GetString($Sector, 3, 8)
    if ($oemId -ceq 'NTFS    ') { return 'NTFS' }
    if ($oemId -ceq 'EXFAT   ') { return 'exFAT' }
    if ($ascii.GetString($Sector, 0x52, 8) -ceq 'FAT32   ') { return 'FAT32' }
    $fat1x = $ascii.GetString($Sector, 0x36, 8)
    if ($fat1x -ceq 'FAT12   ' -or $fat1x -ceq 'FAT16   ' -or $fat1x -ceq 'FAT     ') { return 'FAT' }
    return $null
}

function Get-MbrPartitionEntry {
    <#
    .SYNOPSIS
        Decodes the four 16-byte partition records at 0x1BE of an MBR sector.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [byte[]]$Sector
    )

    Assert-MbrBuffer -Sector $Sector

    for ($i = 0; $i -lt 4; $i++) {
        $offset = $script:PartitionTableOffset + ($i * $script:PartitionRecordSize)
        $isEmpty = $true
        for ($j = 0; $j -lt $script:PartitionRecordSize; $j++) {
            if ($Sector[$offset + $j] -ne 0) { $isEmpty = $false; break }
        }
        [pscustomobject]@{
            Index         = $i
            Offset        = $offset
            BootIndicator = $Sector[$offset]
            Type          = $Sector[$offset + 4]
            StartLba      = [BitConverter]::ToUInt32($Sector, $offset + 8)
            SizeInLba     = [BitConverter]::ToUInt32($Sector, $offset + 12)
            IsEmpty       = $isEmpty
            Hex           = ConvertTo-HexString -Bytes $Sector -Offset $offset -Count $script:PartitionRecordSize
        }
    }
}

function Test-ProtectiveMbr {
    <#
    .SYNOPSIS
        Checks that a sector is a pure GPT protective MBR (UEFI specification layout).
    .DESCRIPTION
        Valid means: 55 AA at 0x1FE, exactly one partition record of type 0xEE, that record
        starts at LBA 1, and the other three records are all zero. The boot code area
        (bytes 0-445) is NOT checked here - that is what Get-Lba0Analysis looks at.
    .OUTPUTS
        PSCustomObject with IsValid, HasBootSignature, ProtectiveRecord and Problems.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [byte[]]$Sector
    )

    Assert-MbrBuffer -Sector $Sector

    $problems = New-Object -TypeName 'System.Collections.Generic.List[string]'
    $hasSignature = ($Sector[$script:SignatureOffset] -eq 0x55) -and ($Sector[$script:SignatureOffset + 1] -eq 0xAA)
    if (-not $hasSignature) {
        $problems.Add(('No 55 AA boot signature at 0x1FE (found {0}).' -f (ConvertTo-HexString -Bytes $Sector -Offset $script:SignatureOffset -Count 2)))
    }

    $entries = @(Get-MbrPartitionEntry -Sector $Sector)
    $protective = @($entries | Where-Object { $_.Type -eq $script:ProtectiveType })
    $record = $null

    if ($protective.Count -eq 0) {
        $problems.Add('No partition record of type 0xEE: this is not a GPT protective MBR.')
    }
    elseif ($protective.Count -gt 1) {
        $problems.Add(('{0} partition records of type 0xEE, expected exactly 1.' -f $protective.Count))
    }
    else {
        $record = $protective[0]
        if ($record.StartLba -ne 1) {
            $problems.Add(('The 0xEE record starts at LBA {0}, expected LBA 1.' -f $record.StartLba))
        }
    }

    foreach ($entry in $entries) {
        if ($entry.Type -eq $script:ProtectiveType -or $entry.IsEmpty) { continue }
        $problems.Add(('Partition record {0} is not empty (type 0x{1:X2}): not a pure protective MBR.' -f $entry.Index, $entry.Type))
    }

    [pscustomobject]@{
        IsValid          = ($problems.Count -eq 0)
        HasBootSignature = $hasSignature
        ProtectiveRecord = $record
        Problems         = [string[]]$problems.ToArray()
    }
}

function Test-GptHeaderSignature {
    <#
    .SYNOPSIS
        Returns $true when a sector starts with the GPT header signature 'EFI PART'.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [byte[]]$Sector
    )

    if ($Sector.Length -lt 8) { return $false }
    return ([Text.Encoding]::ASCII.GetString($Sector, 0, 8) -ceq 'EFI PART')
}

function Get-Lba0Analysis {
    <#
    .SYNOPSIS
        Analyses the first 512 bytes of LBA 0 and returns a verdict.
    .DESCRIPTION
        Verdict 'AFFECTED': the sector is a valid GPT protective MBR (see Test-ProtectiveMbr)
        AND bytes 0-445 start with a file-system boot record (see Get-FsBootSignature).
        Verdict 'OK': anything else. Superfloppy media (a FAT/NTFS volume without a
        partition table, common on USB sticks) is 'OK' because it has no 0xEE record.

        For a copied boot record the function also decodes which partition it describes:
        ClaimedPartitionStartLba ("hidden sectors" for NTFS/FAT, PartitionOffset for exFAT)
        and ClaimedPartitionSectors.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [byte[]]$Sector
    )

    Assert-MbrBuffer -Sector $Sector

    $pmbr = Test-ProtectiveMbr -Sector $Sector
    $fs = Get-FsBootSignature -Sector $Sector

    $claimedStart = $null
    $claimedSectors = $null
    switch ($fs) {
        'NTFS' {
            $claimedStart = [uint64][BitConverter]::ToUInt32($Sector, 0x1C)
            $claimedSectors = [BitConverter]::ToUInt64($Sector, 0x28)
        }
        'FAT32' {
            $claimedStart = [uint64][BitConverter]::ToUInt32($Sector, 0x1C)
            $claimedSectors = [uint64][BitConverter]::ToUInt32($Sector, 0x20)
        }
        'FAT' {
            $claimedStart = [uint64][BitConverter]::ToUInt32($Sector, 0x1C)
            $small = [BitConverter]::ToUInt16($Sector, 0x13)
            $claimedSectors = if ($small -ne 0) { [uint64]$small } else { [uint64][BitConverter]::ToUInt32($Sector, 0x20) }
        }
        'exFAT' {
            $claimedStart = [BitConverter]::ToUInt64($Sector, 0x40)
            $claimedSectors = [BitConverter]::ToUInt64($Sector, 0x48)
        }
    }

    $bootAreaIsZero = $true
    for ($i = 0; $i -lt $script:BootAreaSize; $i++) {
        if ($Sector[$i] -ne 0) { $bootAreaIsZero = $false; break }
    }

    $verdict = if ($pmbr.IsValid -and $fs) { 'AFFECTED' } else { 'OK' }

    [pscustomobject]@{
        Verdict                  = $verdict
        FsSignature              = $fs
        OemId                    = Get-PrintableAscii -Bytes $Sector -Offset 3 -Count 8
        IsProtectiveMbr          = $pmbr.IsValid
        HasBootSignature         = $pmbr.HasBootSignature
        ProtectiveMbrProblems    = $pmbr.Problems
        ProtectiveRecord         = $pmbr.ProtectiveRecord
        BootAreaIsZero           = $bootAreaIsZero
        ClaimedPartitionStartLba = $claimedStart
        ClaimedPartitionSectors  = $claimedSectors
        FirstBytesHex            = ConvertTo-HexString -Bytes $Sector -Offset 0 -Count 16
        SignatureHex             = ConvertTo-HexString -Bytes $Sector -Offset $script:SignatureOffset -Count 2
    }
}

function Test-RepairPrecondition {
    <#
    .SYNOPSIS
        Decides whether bytes 0-445 of LBA 0 may be zeroed on a disk.
    .DESCRIPTION
        All checks must pass for CanRepair to be $true:
          - Windows reports partition style GPT;
          - 55 AA at 0x1FE;
          - exactly one 0xEE partition record starting at LBA 1, other records empty;
          - LBA 1 starts with 'EFI PART'.
        NeedsRepair is $true when bytes 0-445 start with a file-system boot record.
        AlreadyClean is $true when bytes 0-445 are all zero.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [byte[]]$Lba0,

        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [byte[]]$Lba1,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$PartitionStyle
    )

    $analysis = Get-Lba0Analysis -Sector $Lba0
    $checks = New-Object -TypeName 'System.Collections.Generic.List[object]'

    $isGpt = ($PartitionStyle -eq 'GPT')
    $checks.Add([pscustomobject]@{
            Name    = 'PartitionStyle'
            Passed  = $isGpt
            Message = if ($isGpt) {
                'Windows reports partition style GPT.'
            }
            else {
                "Windows reports partition style '$PartitionStyle', not GPT. On MBR disks bytes 0-445 hold boot code and the disk signature; zeroing them would break booting."
            }
        })

    $checks.Add([pscustomobject]@{
            Name    = 'BootSignature'
            Passed  = $analysis.HasBootSignature
            Message = if ($analysis.HasBootSignature) { 'Boot signature 55 AA present at 0x1FE.' } else { "No 55 AA boot signature at 0x1FE (found $($analysis.SignatureHex))." }
        })

    $layoutProblems = @($analysis.ProtectiveMbrProblems | Where-Object { $_ -notlike 'No 55 AA*' })
    $layoutOk = ($layoutProblems.Count -eq 0)
    $checks.Add([pscustomobject]@{
            Name    = 'ProtectiveRecord'
            Passed  = $layoutOk
            Message = if ($layoutOk) { 'Exactly one partition record of type 0xEE, starting at LBA 1; the other three records are empty.' } else { $layoutProblems -join ' ' }
        })

    $hasHeader = Test-GptHeaderSignature -Sector $Lba1
    $checks.Add([pscustomobject]@{
            Name    = 'GptHeader'
            Passed  = $hasHeader
            Message = if ($hasHeader) { "GPT header signature 'EFI PART' present at LBA 1." } else { "LBA 1 does not start with 'EFI PART': there is no GPT header where it must be." }
        })

    $failed = @($checks | Where-Object { -not $_.Passed })

    [pscustomobject]@{
        CanRepair    = ($failed.Count -eq 0)
        NeedsRepair  = [bool]$analysis.FsSignature
        AlreadyClean = $analysis.BootAreaIsZero
        Checks       = $checks.ToArray()
        Problems     = [string[]]@($failed | ForEach-Object { $_.Message })
        Analysis     = $analysis
    }
}

function ConvertTo-RepairedSector {
    <#
    .SYNOPSIS
        Returns a copy of an LBA 0 buffer with bytes 0-445 set to zero.
    .DESCRIPTION
        Bytes 446-511 (partition records and 55 AA) and, on 4Kn disks, bytes 512 and above
        are copied unchanged. The input array is not modified.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '', Justification = 'Returns byte[] wrapped with the unary comma so it is not unrolled; the analyzer infers Object[].')]
    [CmdletBinding()]
    [OutputType([byte[]])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [byte[]]$Sector
    )

    Assert-MbrBuffer -Sector $Sector

    $copy = New-Object -TypeName 'byte[]' -ArgumentList $Sector.Length
    [Array]::Copy($Sector, $copy, $Sector.Length)
    [Array]::Clear($copy, 0, $script:BootAreaSize)
    return , $copy
}

function Test-ByteArrayEqual {
    <#
    .SYNOPSIS
        Compares two byte arrays (optionally a sub-range) for equality.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [byte[]]$ReferenceBytes,

        [Parameter(Mandatory)]
        [AllowNull()]
        [byte[]]$DifferenceBytes,

        [int]$Offset = 0,

        [int]$Count = -1
    )

    if ($null -eq $ReferenceBytes -or $null -eq $DifferenceBytes) { return $false }
    if ($Count -lt 0) {
        if ($ReferenceBytes.Length -ne $DifferenceBytes.Length) { return $false }
        $Count = $ReferenceBytes.Length - $Offset
    }
    if (($Offset + $Count) -gt $ReferenceBytes.Length -or ($Offset + $Count) -gt $DifferenceBytes.Length) { return $false }
    for ($i = $Offset; $i -lt ($Offset + $Count); $i++) {
        if ($ReferenceBytes[$i] -ne $DifferenceBytes[$i]) { return $false }
    }
    return $true
}

function Get-PhysicalDrivePath {
    <#
    .SYNOPSIS
        Returns the raw device path of a disk, e.g. \\.\PhysicalDrive1.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateRange(0, 4096)]
        [int]$DiskNumber
    )

    return ('\\.\PhysicalDrive{0}' -f $DiskNumber)
}

function Assert-SectorSize {
    param([int]$SectorSize)
    if ($SectorSize -lt 512 -or ($SectorSize % 512) -ne 0) {
        throw ('Unsupported sector size {0}: expected a multiple of 512.' -f $SectorSize)
    }
}

function Read-RawSector {
    <#
    .SYNOPSIS
        Reads whole sectors from a raw device path (or a disk image file).
    .DESCRIPTION
        Opens the path read-only with FileShare.ReadWrite, seeks to Lba * SectorSize and
        reads Count * SectorSize bytes. Reading \\.\PhysicalDriveN requires an elevated
        session. Length and offset are always multiples of the sector size, as raw disk
        I/O requires.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '', Justification = 'Returns byte[] wrapped with the unary comma so it is not unrolled; the analyzer infers Object[].')]
    [CmdletBinding()]
    [OutputType([byte[]])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [Parameter(Mandatory)]
        [int]$SectorSize,

        [ValidateRange(0, [long]::MaxValue)]
        [long]$Lba = 0,

        [ValidateRange(1, 64)]
        [int]$Count = 1
    )

    Assert-SectorSize -SectorSize $SectorSize
    $length = $SectorSize * $Count
    $buffer = New-Object -TypeName 'byte[]' -ArgumentList $length
    $stream = New-Object -TypeName 'System.IO.FileStream' -ArgumentList @(
        $Path,
        [IO.FileMode]::Open,
        [IO.FileAccess]::Read,
        [IO.FileShare]::ReadWrite,
        $SectorSize
    )
    try {
        [void]$stream.Seek($Lba * $SectorSize, [IO.SeekOrigin]::Begin)
        $total = 0
        while ($total -lt $length) {
            $read = $stream.Read($buffer, $total, $length - $total)
            if ($read -le 0) {
                throw "Unexpected end of data in '$Path' after $total of $length bytes."
            }
            $total += $read
        }
    }
    finally {
        $stream.Dispose()
    }
    return , $buffer
}

function Write-RawSector {
    <#
    .SYNOPSIS
        Writes whole sectors to a raw device path (or a disk image file).
    .DESCRIPTION
        Opens the path for read/write with FileShare.ReadWrite, seeks to Lba * SectorSize,
        writes the data and flushes. The data length must be a multiple of the sector size.
        Writing \\.\PhysicalDriveN requires an elevated session.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [byte[]]$Data,

        [Parameter(Mandatory)]
        [int]$SectorSize,

        [ValidateRange(0, [long]::MaxValue)]
        [long]$Lba = 0
    )

    Assert-SectorSize -SectorSize $SectorSize
    if ($Data.Length -eq 0 -or ($Data.Length % $SectorSize) -ne 0) {
        throw "Data length $($Data.Length) is not a whole number of $SectorSize-byte sectors."
    }
    $stream = New-Object -TypeName 'System.IO.FileStream' -ArgumentList @(
        $Path,
        [IO.FileMode]::Open,
        [IO.FileAccess]::ReadWrite,
        [IO.FileShare]::ReadWrite,
        $SectorSize
    )
    try {
        [void]$stream.Seek($Lba * $SectorSize, [IO.SeekOrigin]::Begin)
        $stream.Write($Data, 0, $Data.Length)
        $stream.Flush()
    }
    finally {
        $stream.Dispose()
    }
}

function Save-SectorBackup {
    <#
    .SYNOPSIS
        Saves sector bytes to lba0_disk<N>_<yyyyMMdd-HHmmss><Suffix>.bin and verifies the file.
    .DESCRIPTION
        Never overwrites an existing file: a counter is appended if the name is taken.
        Returns the full path of the backup file.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [byte[]]$Sector,

        [Parameter(Mandatory)]
        [int]$DiskNumber,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Directory,

        [string]$Suffix = ''
    )

    $dir = $PSCmdlet.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Directory)
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $dir -Force
    }
    $base = 'lba0_disk{0}_{1}{2}' -f $DiskNumber, (Get-Date -Format 'yyyyMMdd-HHmmss'), $Suffix
    $file = Join-Path -Path $dir -ChildPath ($base + '.bin')
    $n = 1
    while (Test-Path -LiteralPath $file) {
        $file = Join-Path -Path $dir -ChildPath ('{0}-{1}.bin' -f $base, $n)
        $n++
    }
    [IO.File]::WriteAllBytes($file, $Sector)
    $readBack = [IO.File]::ReadAllBytes($file)
    if (-not (Test-ByteArrayEqual -ReferenceBytes $Sector -DifferenceBytes $readBack)) {
        throw "Backup verification failed: '$file' does not match the sector that was read."
    }
    return $file
}

function Test-IsAdministrator {
    <#
    .SYNOPSIS
        Returns $true when the current session is elevated.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object -TypeName 'Security.Principal.WindowsPrincipal' -ArgumentList $identity
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-StatusLine {
    <#
    .SYNOPSIS
        Writes one colored status line for the operator.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Interactive console tool: status lines are meant for the operator, not for the pipeline.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)]
        [AllowEmptyString()]
        [string]$Message,

        [ValidateSet('Info', 'Step', 'Ok', 'Warn', 'Fail', 'Detail')]
        [string]$Level = 'Info'
    )

    switch ($Level) {
        'Step' { Write-Host ''; Write-Host $Message -ForegroundColor Cyan }
        'Ok' { Write-Host ('[ OK ] ' + $Message) -ForegroundColor Green }
        'Warn' { Write-Host ('[WARN] ' + $Message) -ForegroundColor Yellow }
        'Fail' { Write-Host ('[FAIL] ' + $Message) -ForegroundColor Red }
        'Detail' { Write-Host ('       ' + $Message) }
        default { Write-Host $Message }
    }
}

Export-ModuleMember -Function @(
    'ConvertTo-HexString'
    'Get-FsBootSignature'
    'Get-MbrPartitionEntry'
    'Test-ProtectiveMbr'
    'Test-GptHeaderSignature'
    'Get-Lba0Analysis'
    'Test-RepairPrecondition'
    'ConvertTo-RepairedSector'
    'Test-ByteArrayEqual'
    'Get-PhysicalDrivePath'
    'Read-RawSector'
    'Write-RawSector'
    'Save-SectorBackup'
    'Test-IsAdministrator'
    'Write-StatusLine'
)

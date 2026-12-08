#Requires -Version 5.1

<#
.SYNOPSIS
    Zeroes bytes 0-445 of sector 0 on a GPT disk whose protective MBR starts with a
    file-system boot record (NTFS/FAT/exFAT).

.DESCRIPTION
    Fixes the condition that Test-NtfsVbrInMbr.ps1 reports as AFFECTED: the protective
    MBR of a GPT disk starts with a copy of an NTFS (or FAT/exFAT) boot sector. AMI Aptio
    UEFI firmware (seen on a Gigabyte B450M DS3H, BIOS F68d) then treats the whole disk as
    one volume without partitions and offers no "Windows Boot Manager" boot option.

    Only bytes 0-445 of LBA 0 change: boot code, unique MBR disk signature and two
    reserved bytes. The UEFI specification defines this area of a protective MBR as unused
    by UEFI systems and requires the disk signature to be zero. The partition records
    (0x1BE-0x1FD), the 55 AA signature, the GPT headers, the partitions and the files are
    not touched.

    What the script does:
      1. Checks: elevated session; Windows reports GPT; 55 AA present; exactly one 0xEE
         record starting at LBA 1 and three empty records; 'EFI PART' at LBA 1.
         If any check fails, the script stops before writing anything.
      2. If bytes 0-445 do not start with a file-system boot record there is nothing to
         fix and the script exits (unless -Force).
      3. Asks for confirmation (supports -WhatIf and -Confirm).
      4. Saves the current sector to lba0_disk<N>_<yyyyMMdd-HHmmss>.bin next to the
         script (or in -BackupDirectory) and verifies the file.
      5. Writes the sector with bytes 0-445 zeroed, reads it back and compares.

.PARAMETER DiskNumber
    Number of the disk to repair, as shown by Test-NtfsVbrInMbr.ps1 or Get-Disk.

.PARAMETER Force
    Zero bytes 0-445 even if they do not start with a file-system boot record.
    All safety checks still apply. Do not use it on a disk that boots in legacy
    BIOS/CSM mode: such a disk needs its MBR boot code.

.PARAMETER BackupDirectory
    Folder for the backup file. Default: the folder that contains this script.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Repair-ProtectiveMbr.ps1 -DiskNumber 1

    Repairs disk 1 after asking for confirmation.

.EXAMPLE
    .\Repair-ProtectiveMbr.ps1 -DiskNumber 1 -WhatIf

    Runs every check and shows what would be written, without writing anything.

.NOTES
    Run from an elevated PowerShell. Afterwards set CSM Support -> Disabled in the BIOS.
    Undo with Restore-Lba0.ps1 -DiskNumber <N> -BackupFile <backup>. The backup holds the
    original (broken) sector, so restoring it brings the boot problem back.

.LINK
    https://github.com/int3re/fix-uefi-boot-ntfs-in-mbr
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [ValidateRange(0, 4096)]
    [int]$DiskNumber,

    [switch]$Force,

    [string]$BackupDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'ProtectiveMbr.psm1')

if (-not $BackupDirectory) { $BackupDirectory = $PSScriptRoot }

# ---------------------------------------------------------------- 1. Prerequisites
Write-StatusLine -Level Step -Message '[1/5] Prerequisites'
if (-not (Test-IsAdministrator)) {
    throw 'Administrator rights are required to write a disk sector. Open PowerShell with "Run as Administrator" and run the script again.'
}
Write-StatusLine -Level Ok -Message 'Running as Administrator.'

try {
    $disk = Get-Disk -Number $DiskNumber
}
catch {
    throw "Disk $DiskNumber was not found: $($_.Exception.Message)"
}
$sectorSize = [int]$disk.LogicalSectorSize
if ($sectorSize -lt 512) { $sectorSize = 512 }
$diskLabel = 'Disk {0} ({1})' -f $DiskNumber, $disk.FriendlyName
Write-StatusLine -Level Ok -Message ('{0}: {1} GB, partition style {2}, logical sector {3} bytes.' -f $diskLabel, [math]::Round([double]$disk.Size / 1GB, 1), $disk.PartitionStyle, $sectorSize)

# ---------------------------------------------------------------- 2. Read
Write-StatusLine -Level Step -Message '[2/5] Reading LBA 0 and LBA 1'
$path = Get-PhysicalDrivePath -DiskNumber $DiskNumber
$raw = Read-RawSector -Path $path -SectorSize $sectorSize -Count 2
$lba0 = New-Object -TypeName 'byte[]' -ArgumentList $sectorSize
$lba1 = New-Object -TypeName 'byte[]' -ArgumentList $sectorSize
[Array]::Copy($raw, 0, $lba0, 0, $sectorSize)
[Array]::Copy($raw, $sectorSize, $lba1, 0, $sectorSize)

$check = Test-RepairPrecondition -Lba0 $lba0 -Lba1 $lba1 -PartitionStyle ([string]$disk.PartitionStyle)
$analysis = $check.Analysis
Write-StatusLine -Level Detail -Message ('LBA 0, bytes 0x000-0x00F : {0}' -f $analysis.FirstBytesHex)
Write-StatusLine -Level Detail -Message ('LBA 0, record at 0x1BE   : {0}' -f (ConvertTo-HexString -Bytes $lba0 -Offset 446 -Count 16))
Write-StatusLine -Level Detail -Message ('LBA 0, signature 0x1FE   : {0}' -f $analysis.SignatureHex)
Write-StatusLine -Level Detail -Message ('LBA 1, bytes 0x000-0x007 : {0}' -f (ConvertTo-HexString -Bytes $lba1 -Offset 0 -Count 8))

# ---------------------------------------------------------------- 3. Checks
Write-StatusLine -Level Step -Message '[3/5] Safety checks'
foreach ($c in $check.Checks) {
    if ($c.Passed) {
        Write-StatusLine -Level Ok -Message $c.Message
    }
    else {
        Write-StatusLine -Level Fail -Message $c.Message
    }
}
if (-not $check.CanRepair) {
    throw ('Refusing to modify {0}: {1} Nothing was written.' -f $diskLabel, ($check.Problems -join ' '))
}

if ($check.NeedsRepair) {
    Write-StatusLine -Level Warn -Message ("Bytes 0-445 start with a file-system boot record: {0} (OEM ID '{1}'). This is what has to be removed." -f $analysis.FsSignature, $analysis.OemId)
    if ($null -ne $analysis.ClaimedPartitionStartLba) {
        Write-StatusLine -Level Detail -Message ('The copy describes a partition that starts at LBA {0} and is {1} sectors long.' -f $analysis.ClaimedPartitionStartLba, $analysis.ClaimedPartitionSectors)
        try {
            $partitions = @(Get-Partition -DiskNumber $DiskNumber -ErrorAction Stop)
            foreach ($p in $partitions) {
                if (([uint64]$p.Offset / [uint64]$sectorSize) -eq $analysis.ClaimedPartitionStartLba) {
                    $letter = if ($p.DriveLetter -and [char]$p.DriveLetter -ne [char]0) { " ($($p.DriveLetter):)" } else { '' }
                    Write-StatusLine -Level Detail -Message ('That matches partition {0}{1} of this disk.' -f $p.PartitionNumber, $letter)
                }
            }
        }
        catch {
            Write-Verbose -Message "Could not list partitions: $($_.Exception.Message)"
        }
    }
}
elseif ($check.AlreadyClean) {
    Write-StatusLine -Level Ok -Message 'Bytes 0-445 are already zero. Nothing to fix.'
    return
}
elseif (-not $Force) {
    Write-StatusLine -Level Ok -Message 'Bytes 0-445 do not start with a file-system boot record. Nothing to fix.'
    Write-StatusLine -Level Detail -Message 'This script only fixes that condition. Use -Force to zero bytes 0-445 anyway.'
    return
}
else {
    Write-StatusLine -Level Warn -Message '-Force: bytes 0-445 do not start with a file-system boot record; zeroing them anyway.'
}

$repaired = ConvertTo-RepairedSector -Sector $lba0

if (-not $PSCmdlet.ShouldProcess($diskLabel, 'Zero bytes 0-445 of sector 0 (LBA 0), keep the partition records and 55 AA')) {
    Write-StatusLine -Level Info -Message 'Nothing was written.'
    return
}

# ---------------------------------------------------------------- 4. Backup
Write-StatusLine -Level Step -Message '[4/5] Backup'
$backupFile = Save-SectorBackup -Sector $lba0 -DiskNumber $DiskNumber -Directory $BackupDirectory
Write-StatusLine -Level Ok -Message ('Saved the current sector 0 ({0} bytes) to {1} (verified).' -f $sectorSize, $backupFile)

# ---------------------------------------------------------------- 5. Write and verify
Write-StatusLine -Level Step -Message '[5/5] Writing and verifying'
Write-RawSector -Path $path -Data $repaired -SectorSize $sectorSize
Write-StatusLine -Level Ok -Message 'Wrote sector 0: bytes 0-445 set to zero, bytes 446-511 unchanged.'

$after = Read-RawSector -Path $path -SectorSize $sectorSize
if (-not (Test-ByteArrayEqual -ReferenceBytes $repaired -DifferenceBytes $after)) {
    Write-StatusLine -Level Fail -Message 'Read-back does not match what was written.'
    throw ("Verification failed on {0}. Restore the original sector with: .\Restore-Lba0.ps1 -DiskNumber {1} -BackupFile '{2}'" -f $diskLabel, $DiskNumber, $backupFile)
}
$verify = Get-Lba0Analysis -Sector $after
Write-StatusLine -Level Ok -Message ('Read back and verified. Detector verdict for this disk is now: {0}.' -f $verify.Verdict)
Write-StatusLine -Level Detail -Message ('LBA 0, bytes 0x000-0x00F : {0}' -f $verify.FirstBytesHex)
Write-StatusLine -Level Detail -Message ('LBA 0, record at 0x1BE   : {0}' -f (ConvertTo-HexString -Bytes $after -Offset 446 -Count 16))
Write-StatusLine -Level Detail -Message ('LBA 0, signature 0x1FE   : {0}' -f $verify.SignatureHex)

Write-StatusLine -Level Step -Message 'Next steps'
Write-StatusLine -Message '  1. Restart and open the BIOS setup.'
Write-StatusLine -Message '  2. Set CSM Support -> Disabled, then Save & Exit.'
Write-StatusLine -Message ('  3. "Windows Boot Manager" for {0} should now be listed in Boot Option Priorities.' -f $disk.FriendlyName)
Write-StatusLine -Message ''
Write-StatusLine -Message 'Undo (writes back the ORIGINAL sector, which brings the boot problem back):'
Write-StatusLine -Message ("  .\Restore-Lba0.ps1 -DiskNumber {0} -BackupFile '{1}'" -f $DiskNumber, $backupFile)

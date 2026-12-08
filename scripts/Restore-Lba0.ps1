#Requires -Version 5.1

<#
.SYNOPSIS
    Writes a sector 0 (LBA 0) backup made by Repair-ProtectiveMbr.ps1 back to the disk.

.DESCRIPTION
    Undo for Repair-ProtectiveMbr.ps1. The backup holds the sector as it was before the
    repair. On an affected disk that is the broken sector, so restoring it brings the
    boot problem back. Use it only to roll back.

    Checks before anything is written:
      - the session is elevated;
      - Windows reports the disk as GPT and LBA 1 starts with 'EFI PART';
      - the backup file is exactly one logical sector long (512 or 4096 bytes);
      - the backup is a GPT protective MBR (55 AA, one 0xEE record at LBA 1,
        other records empty);
      - bytes 446-511 of the backup (partition records and 55 AA) are identical to those
        on the disk; if not, the backup most likely belongs to another disk and the
        script stops (override with -Force).

    The current sector is saved to lba0_disk<N>_<yyyyMMdd-HHmmss>_before-restore.bin
    first, so the restore itself can be undone. After writing, the sector is read back
    and compared with the backup.

.PARAMETER DiskNumber
    Number of the disk to restore, as shown by Get-Disk.

.PARAMETER BackupFile
    Path to the backup file (lba0_disk<N>_<timestamp>.bin).

.PARAMETER Force
    Restore even if the partition records in the backup differ from the disk.

.PARAMETER BackupDirectory
    Folder for the safety copy of the current sector. Default: the folder of this script.

.EXAMPLE
    .\Restore-Lba0.ps1 -DiskNumber 1 -BackupFile .\lba0_disk1_20261208-153000.bin

.EXAMPLE
    .\Restore-Lba0.ps1 -DiskNumber 1 -BackupFile .\lba0_disk1_20261208-153000.bin -WhatIf

    Runs every check and shows what would be written, without writing anything.

.NOTES
    Run from an elevated PowerShell.

.LINK
    https://github.com/int3re/fix-uefi-boot-ntfs-in-mbr
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [ValidateRange(0, 4096)]
    [int]$DiskNumber,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$BackupFile,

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

$backupPath = $PSCmdlet.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BackupFile)
if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf)) {
    throw "Backup file not found: $backupPath"
}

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
Write-StatusLine -Level Step -Message '[2/5] Reading the backup and the disk'
$backup = [IO.File]::ReadAllBytes($backupPath)
Write-StatusLine -Level Detail -Message ('Backup {0}: {1} bytes' -f $backupPath, $backup.Length)

$raw = Read-RawSector -Path (Get-PhysicalDrivePath -DiskNumber $DiskNumber) -SectorSize $sectorSize -Count 2
$current = New-Object -TypeName 'byte[]' -ArgumentList $sectorSize
$lba1 = New-Object -TypeName 'byte[]' -ArgumentList $sectorSize
[Array]::Copy($raw, 0, $current, 0, $sectorSize)
[Array]::Copy($raw, $sectorSize, $lba1, 0, $sectorSize)

# ---------------------------------------------------------------- 3. Checks
Write-StatusLine -Level Step -Message '[3/5] Safety checks'
$problems = New-Object -TypeName 'System.Collections.Generic.List[string]'

if ([string]$disk.PartitionStyle -eq 'GPT') {
    Write-StatusLine -Level Ok -Message 'Windows reports partition style GPT.'
}
else {
    $problems.Add("Windows reports partition style '$($disk.PartitionStyle)', not GPT.")
}

if (Test-GptHeaderSignature -Sector $lba1) {
    Write-StatusLine -Level Ok -Message "GPT header signature 'EFI PART' present at LBA 1."
}
else {
    $problems.Add("LBA 1 of the disk does not start with 'EFI PART'.")
}

$backupLooksValid = $false
if ($backup.Length -ne $sectorSize) {
    $problems.Add(('The backup is {0} bytes, but the logical sector size of this disk is {1} bytes.' -f $backup.Length, $sectorSize))
}
else {
    Write-StatusLine -Level Ok -Message ('The backup is exactly one sector ({0} bytes).' -f $sectorSize)
    $pmbr = Test-ProtectiveMbr -Sector $backup
    if ($pmbr.IsValid) {
        $backupLooksValid = $true
        Write-StatusLine -Level Ok -Message 'The backup is a GPT protective MBR (55 AA, one 0xEE record at LBA 1, other records empty).'
    }
    else {
        $problems.Add(('The backup is not a GPT protective MBR: {0}' -f ($pmbr.Problems -join ' ')))
    }
}

foreach ($p in $problems) { Write-StatusLine -Level Fail -Message $p }
if ($problems.Count -gt 0) {
    throw ('Refusing to restore {0}: {1} Nothing was written.' -f $diskLabel, ($problems -join ' '))
}

if (Test-ByteArrayEqual -ReferenceBytes $backup -DifferenceBytes $current -Offset 446 -Count 66) {
    Write-StatusLine -Level Ok -Message 'Partition records and 55 AA in the backup match the disk.'
}
elseif ($Force) {
    Write-StatusLine -Level Warn -Message '-Force: partition records in the backup differ from the disk; restoring anyway.'
}
else {
    Write-StatusLine -Level Fail -Message 'Partition records in the backup differ from the disk.'
    Write-StatusLine -Level Detail -Message ('Backup : {0}' -f (ConvertTo-HexString -Bytes $backup -Offset 446 -Count 16))
    Write-StatusLine -Level Detail -Message ('Disk   : {0}' -f (ConvertTo-HexString -Bytes $current -Offset 446 -Count 16))
    throw ('Refusing to restore {0}: the backup most likely belongs to another disk. Use -Force only if you are sure. Nothing was written.' -f $diskLabel)
}

if (Test-ByteArrayEqual -ReferenceBytes $backup -DifferenceBytes $current) {
    Write-StatusLine -Level Ok -Message 'Sector 0 already matches the backup. Nothing to restore.'
    return
}

if ($backupLooksValid) {
    $backupAnalysis = Get-Lba0Analysis -Sector $backup
    if ($backupAnalysis.Verdict -eq 'AFFECTED') {
        Write-StatusLine -Level Warn -Message ('The backup starts with a file-system boot record ({0}). Restoring it brings back the state in which UEFI firmware may not find the EFI partition.' -f $backupAnalysis.FsSignature)
    }
}

if (-not $PSCmdlet.ShouldProcess($diskLabel, ("Overwrite sector 0 (LBA 0) with '{0}'" -f $backupPath))) {
    Write-StatusLine -Level Info -Message 'Nothing was written.'
    return
}

# ---------------------------------------------------------------- 4. Safety copy
Write-StatusLine -Level Step -Message '[4/5] Safety copy of the current sector 0'
$safetyFile = Save-SectorBackup -Sector $current -DiskNumber $DiskNumber -Directory $BackupDirectory -Suffix '_before-restore'
Write-StatusLine -Level Ok -Message ('Saved to {0} (verified).' -f $safetyFile)

# ---------------------------------------------------------------- 5. Write and verify
Write-StatusLine -Level Step -Message '[5/5] Writing and verifying'
$path = Get-PhysicalDrivePath -DiskNumber $DiskNumber
Write-RawSector -Path $path -Data $backup -SectorSize $sectorSize
$after = Read-RawSector -Path $path -SectorSize $sectorSize
if (-not (Test-ByteArrayEqual -ReferenceBytes $backup -DifferenceBytes $after)) {
    Write-StatusLine -Level Fail -Message 'Read-back does not match the backup.'
    throw ("Verification failed on {0}. The sector before this restore is saved in '{1}'." -f $diskLabel, $safetyFile)
}
Write-StatusLine -Level Ok -Message ('Sector 0 restored from the backup and verified. Detector verdict for this disk is now: {0}.' -f (Get-Lba0Analysis -Sector $after).Verdict)

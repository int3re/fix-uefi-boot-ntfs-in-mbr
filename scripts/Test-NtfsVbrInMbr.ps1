#Requires -Version 5.1

<#
.SYNOPSIS
    Finds GPT disks whose sector 0 starts with a file-system boot record (NTFS/FAT/exFAT).

.DESCRIPTION
    Read-only. Nothing is written to any disk.

    For every disk reported by Get-Disk the script reads LBA 0 (one logical sector:
    512 bytes, or 4096 bytes on 4Kn disks), analyses its first 512 bytes and prints
    one row per disk:

      Disk              disk number (use it with Repair-ProtectiveMbr.ps1)
      Model             FriendlyName reported by Windows
      SizeGB            size in GiB
      Style             partition style reported by Windows (GPT / MBR / RAW)
      ProtectiveMBR     yes = sector 0 is a valid GPT protective MBR
                        (55 AA, exactly one 0xEE record starting at LBA 1, other records empty)
      BootRecordAtLBA0  NTFS / FAT32 / FAT / exFAT if bytes 0-445 start with a file-system
                        boot record, otherwise "no"
      Verdict           AFFECTED = protective MBR + file-system boot record at the start;
                        OK = anything else; READ ERROR = sector 0 could not be read

    Why it matters: AMI Aptio UEFI firmware (seen on a Gigabyte B450M DS3H, BIOS F68d)
    treated such a disk as one partition-less volume, never parsed its GPT and offered
    no "Windows Boot Manager" boot option. Windows reads the partition table instead,
    so it sees nothing wrong.

.PARAMETER DiskNumber
    Check only these disk numbers. Default: all disks.

.PARAMETER PassThru
    Also write the result objects to the pipeline.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Test-NtfsVbrInMbr.ps1

    Checks every disk and prints the table.

.EXAMPLE
    .\Test-NtfsVbrInMbr.ps1 -DiskNumber 1 -PassThru | Format-List

    Checks disk 1 only and shows every field of the result.

.NOTES
    Run from an elevated PowerShell (Run as Administrator): raw sector reads need it.
    Compatible with Windows PowerShell 5.1 and PowerShell 7 on Windows.

.LINK
    https://github.com/int3re/fix-uefi-boot-ntfs-in-mbr
#>
[CmdletBinding()]
param(
    [ValidateRange(0, 4096)]
    [int[]]$DiskNumber,

    [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'ProtectiveMbr.psm1')

if (-not (Test-IsAdministrator)) {
    throw 'Administrator rights are required to read raw disk sectors. Open PowerShell with "Run as Administrator" and run the script again.'
}

if ($PSBoundParameters.ContainsKey('DiskNumber')) {
    $disks = @(foreach ($number in $DiskNumber) { Get-Disk -Number $number })
}
else {
    $disks = @(Get-Disk)
}
$disks = @($disks | Sort-Object -Property Number)

if ($disks.Count -eq 0) {
    Write-StatusLine -Level Warn -Message 'Get-Disk returned no disks.'
    return
}

$results = foreach ($disk in $disks) {
    $row = [ordered]@{
        Disk             = [int]$disk.Number
        Model            = [string]$disk.FriendlyName
        SizeGB           = [math]::Round([double]$disk.Size / 1GB, 1)
        Style            = [string]$disk.PartitionStyle
        ProtectiveMBR    = '-'
        BootRecordAtLBA0 = '-'
        Verdict          = 'READ ERROR'
        Note             = ''
        Analysis         = $null
    }
    try {
        $sectorSize = [int]$disk.LogicalSectorSize
        if ($sectorSize -lt 512) { $sectorSize = 512 }
        $sector = Read-RawSector -Path (Get-PhysicalDrivePath -DiskNumber $disk.Number) -SectorSize $sectorSize
        $analysis = Get-Lba0Analysis -Sector $sector
        $row.ProtectiveMBR = if ($analysis.IsProtectiveMbr) { 'yes' } else { 'no' }
        $row.BootRecordAtLBA0 = if ($analysis.FsSignature) { $analysis.FsSignature } else { 'no' }
        $row.Verdict = $analysis.Verdict
        $row.Analysis = $analysis
    }
    catch {
        $row.Note = $_.Exception.Message
    }
    [pscustomobject]$row
}
$results = @($results)

$results |
    Format-Table -AutoSize -Property Disk, Model, SizeGB, Style, ProtectiveMBR, BootRecordAtLBA0, Verdict |
    Out-Host

foreach ($r in @($results | Where-Object { $_.Verdict -eq 'READ ERROR' })) {
    Write-StatusLine -Level Warn -Message ('Disk {0} ({1}): could not read sector 0: {2}' -f $r.Disk, $r.Model, $r.Note)
}

$affected = @($results | Where-Object { $_.Verdict -eq 'AFFECTED' })
if ($affected.Count -eq 0) {
    Write-StatusLine -Level Ok -Message 'No affected disks found: no GPT disk has a file-system boot record in sector 0.'
}
else {
    foreach ($r in $affected) {
        $a = $r.Analysis
        Write-StatusLine -Level Warn -Message ('Disk {0} ({1}) is AFFECTED: sector 0 is a GPT protective MBR, but bytes 0-445 contain a file-system boot sector ({2}).' -f $r.Disk, $r.Model, $a.FsSignature)
        if ($null -ne $a.ClaimedPartitionStartLba) {
            Write-StatusLine -Level Detail -Message ('The copy describes a partition that starts at LBA {0} and is {1} sectors long.' -f $a.ClaimedPartitionStartLba, $a.ClaimedPartitionSectors)
        }
        Write-StatusLine -Level Detail -Message 'UEFI firmware may treat this disk as one volume without partitions and skip its EFI partition.'
        Write-StatusLine -Level Detail -Message ('Fix (backs up sector 0 first):  .\Repair-ProtectiveMbr.ps1 -DiskNumber {0}' -f $r.Disk)
    }
}

if ($PassThru) {
    $results
}

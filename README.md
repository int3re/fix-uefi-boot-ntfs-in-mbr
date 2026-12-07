**English** | [Русский](README.ru.md)

# UEFI won't boot Windows: NTFS boot sector in the protective MBR

After an HWID spoofer wrote a copy of the Windows partition's NTFS boot sector over the first 446 bytes of a GPT SSD, the AMI UEFI firmware stopped seeing the disk's EFI partition while Windows saw nothing wrong. Zeroing bytes 0–445 of sector 0 made it boot again.

[![Windows 10 | 11](https://img.shields.io/badge/Windows-10%20%7C%2011-0078D6)](#tested-on)
[![UEFI / GPT](https://img.shields.io/badge/firmware-UEFI%20%2F%20GPT-6f42c1)](#root-cause)
[![PowerShell 5.1+](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE)](#fix)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)
[![CI](https://img.shields.io/github/actions/workflow/status/int3re/fix-uefi-boot-ntfs-in-mbr/ci.yml?branch=main&label=CI)](https://github.com/int3re/fix-uefi-boot-ntfs-in-mbr/actions/workflows/ci.yml)

> [!NOTE]
> This is a real case, verified on a **Gigabyte B450M DS3H** (BIOS **F68d**, AMI Aptio, UEFI 2.70) with an **Asgard AS1TS3-S7** 1 TB SATA SSD. The scripts detect and fix the same sector-0 condition on any GPT disk. Whether other firmware reacts to it the same way has not been verified.

## Contents

- [Is this your problem?](#is-this-your-problem)
- [TL;DR: fix in 3 steps](#tldr-fix-in-3-steps)
- [Root cause](#root-cause)
- [Diagnosis](#diagnosis)
- [Fix](#fix)
- [What didn't work](#what-didnt-work)
- [Side effects that were not the cause](#side-effects-that-were-not-the-cause)
- [Tips](#tips)
- [FAQ](#faq)
- [Tested on](#tested-on)
- [Repository layout](#repository-layout)

## Is this your problem?

- [ ] Windows was installed in UEFI mode on a GPT disk and stopped booting right after a tool that writes to disks at a low level ran (here: an HWID spoofer).
- [ ] The boot menu (F12 on Gigabyte boards) lists the disk only as a legacy entry such as `P0: <disk model>`: no `UEFI:` prefix, no `Windows Boot Manager`.
- [ ] With **CSM Support → Disabled**, the **Boot Option Priorities** list is empty.
- [ ] Startup Repair from a Windows installation USB does not help.
- [ ] Starting this Windows through another disk's boot manager fails with:
  ```text
  The application or operating system couldn't be loaded because a required file is missing or contains errors.
  File: \Windows\system32\winload.efi
  Error code: 0xc000000e
  ```
- [ ] From another Windows the disk looks perfect: GPT, EFI partition, Windows partition, all files in place.

If this matches, the read-only [detector](#1-run-the-detector-read-only) gives a definite answer in a few seconds.

## TL;DR: fix in 3 steps

> [!WARNING]
> Only for **GPT** disks that the detector marks **AFFECTED**. Never apply this to an MBR disk. The script refuses MBR disks and saves a backup of sector 0 before it writes anything.

You need any working Windows 10/11 with the affected SSD attached as a **second** disk: internally, through a SATA–USB adapter, or (as in this case) by booting a second Windows from a USB disk on the same PC.

1. **Detect.** Download the zip from the [latest release](https://github.com/int3re/fix-uefi-boot-ntfs-in-mbr/releases/latest) and extract it. Open **PowerShell as Administrator**, `cd` into the extracted folder and run:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\Test-NtfsVbrInMbr.ps1
   ```
   Note the number of the disk with the verdict `AFFECTED`.
2. **Repair.** Replace `1` with that number and answer `Y`:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\Repair-ProtectiveMbr.ps1 -DiskNumber 1
   ```
   The script backs up sector 0 next to itself, zeroes bytes 0–445, keeps the partition record and `55 AA`, then reads the sector back and verifies it.
3. **BIOS.** Restart, open the BIOS setup, set **CSM Support → Disabled**, then Save & Exit. In this case **Windows Boot Manager (P0: Asgard AS1TS3-S7)** appeared in Boot Option Priorities right away and Windows started.

## Root cause

On a GPT disk, sector 0 (LBA 0) holds a *protective MBR*. The real partition table, the GPT, starts at LBA 1. The UEFI specification defines the protective MBR like this:

```text
Offset       Field                       UEFI specification
0x000-0x1B7  Boot code                   unused by UEFI systems
0x1B8-0x1BB  Unique MBR disk signature   unused, set to zero
0x1BC-0x1BD  Unknown                     unused, set to zero
0x1BE-0x1CD  Partition record 1          type EE, starting LBA 1, covers the disk
0x1CE-0x1FD  Partition records 2-4       zero
0x1FE-0x1FF  Signature                   55 AA
```

On the affected SSD, bytes `0x000–0x1BD` had been overwritten with a copy of the NTFS boot sector (VBR) of the Windows partition. Sector 0 before the fix:

| Offset | Should be (GPT disk) | Was on the affected SSD |
|---|---|---|
| `0x000–0x00A` | boot code or zeros | `EB 52 90` + `NTFS    `: the start of an NTFS boot sector |
| `0x01C` | — | `00 C8 06 00` = 444,416: "hidden sectors", the first LBA of the Windows partition |
| `0x028` | — | `FF 07 35 77` = 1,999,964,159: total sectors of the Windows partition |
| `0x048` | — | volume serial `XXXX-XXXX`, different from the serial of the partition itself |
| `0x054–0x1BD` | boot code or zeros | NTFS boot code with the strings `A disk read error occurred` and `BOOTMGR is compressed` |
| `0x1BE–0x1CD` | protective record | `00 00 02 00 EE FE FF FF 01 00 00 00 AF D2 3B 77`: intact |
| `0x1FE–0x1FF` | `55 AA` | `55 AA`: intact |

Everything else was intact: the primary GPT header (LBA 1), the backup header (last LBA), the partition entry array and their CRC32 values, and the EFI partition's type and attributes.

```mermaid
flowchart TB
    S["Sector 0 (LBA 0)<br/>bytes 0-445: copy of the NTFS boot sector, EB 52 90 'NTFS'<br/>bytes 446-511: protective record EE and 55 AA, intact"]
    S --> FW["UEFI firmware (AMI Aptio)"]
    S --> WIN["Windows"]
    FW --> F1["Sees an 'NTFS' boot record<br/>at the start of the disk"]
    F1 --> F2["Treats the whole disk as one volume<br/>without partitions ('superfloppy')"]
    F2 --> F3["Never parses the GPT:<br/>no EFI partition, nothing to boot"]
    WIN --> W1["Reads the partition table:<br/>record type EE means GPT"]
    W1 --> W2["Reads the GPT header at LBA 1"]
    W2 --> W3["Sees the EFI and Windows partitions:<br/>nothing looks broken"]
    classDef bad fill:#ffebe9,stroke:#cf222e,color:#1f2328
    classDef good fill:#dafbe1,stroke:#1a7f37,color:#1f2328
    class S,F3 bad
    class W3 good
```

**Observed firmware behaviour.** The AMI firmware on this board sees a file-system boot record signature (`NTFS`) in LBA 0, treats the whole disk as a single volume without partitions ("superfloppy") and never parses the GPT. The UEFI Shell showed exactly that: `map -r` listed the disk as `FS1` on the whole-disk path `PciRoot(0x0)/Pci(0x1,0x3)/Pci(0x0,0x1)/Sata(0x0,0xFFFF,0x0)`, with no `HD(...)` partitions at all.

**Why Windows saw nothing wrong.** Windows goes by the partition table (record `EE` means GPT), so every standard repair tool reports success and changes nothing that matters.

**Why zeroing fixes it.** With only zeros in front of the partition table, the firmware reads the table just like Windows does and finds the EFI partition. A GPT disk doesn't need bytes 0–445 for UEFI boot, and the specification requires the disk signature in that range to be zero anyway.

**How it got there (assumption, not verified).** When the spoofer changed the volume serial number, it probably wrote the modified partition boot sector to the start of the physical disk instead of the start of the partition. The copy fits that: its hidden-sectors value is the first LBA of the Windows partition, its size is the partition's size, and its volume serial differs from the partition's own.

## Diagnosis

### 1. Run the detector (read-only)

[`Test-NtfsVbrInMbr.ps1`](scripts/Test-NtfsVbrInMbr.ps1) reads sector 0 of every disk and writes nothing. It reads one logical sector (4096 bytes on 4Kn disks) and analyses its first 512 bytes. Run it from an elevated PowerShell:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Test-NtfsVbrInMbr.ps1
```

<details>
<summary>Example output (synthetic disk images: one healthy disk, one affected)</summary>

```text
Disk Model            SizeGB Style ProtectiveMBR BootRecordAtLBA0 Verdict
---- -----            ------ ----- ------------- ---------------- -------
   0 Helper SSD        476.9 GPT   yes           no               OK
   1 Asgard AS1TS3-S7  953.9 GPT   yes           NTFS             AFFECTED


[WARN] Disk 1 (Asgard AS1TS3-S7) is AFFECTED: sector 0 is a GPT protective MBR, but bytes 0-445 contain a file-system boot sector (NTFS).
       The copy describes a partition that starts at LBA 444416 and is 1999964159 sectors long.
       UEFI firmware may treat this disk as one volume without partitions and skip its EFI partition.
       Fix (backs up sector 0 first):  .\Repair-ProtectiveMbr.ps1 -DiskNumber 1
```

</details>

| Column | Meaning |
|---|---|
| `ProtectiveMBR` | `yes`: `55 AA`, exactly one `EE` record starting at LBA 1, other three records empty |
| `BootRecordAtLBA0` | `NTFS` / `FAT32` / `FAT` / `exFAT` when bytes 0–445 start with that file system's boot record (jump instruction plus file-system ID), otherwise `no` |
| `Verdict` | `AFFECTED` = both of the above; `OK` = anything else; `READ ERROR` = sector 0 could not be read |

A USB stick formatted without a partition table ("superfloppy") legitimately has a boot record in sector 0. It has no `EE` record, so it is reported as `OK`.

### 2. Optional: look through the firmware's eyes (UEFI Shell)

This step is not required for the fix, but it is what proved the cause. How to make the USB stick: [docs/uefi-shell.md](docs/uefi-shell.md).

| Command | Affected disk | Healthy GPT disk |
|---|---|---|
| `map -r` | The SSD appears as `FSn` on the whole-disk path, e.g. `…/Sata(0x0,0xFFFF,0x0)`, with no `HD(...)` entries | `FSn`/`BLKn` entries with `…/HD(1,GPT,…)` for the partitions |
| `dblk BLKn 0 1` (sector 0) | starts with `EB 52 90 4E 54 46 53 20 20 20 20` (`.R.NTFS    `) | zeros or MBR boot code; `EE` at `0x1C2`, `55 AA` at `0x1FE` |
| `dblk BLKn 1 1` (sector 1) | starts with `45 46 49 20 50 41 52 54` (`EFI PART`) | the same |

`BLKn` is the block device whose path matches the SSD without an `HD(...)` part. In this case it was `BLK2`.

The full sequence of ten checks that led to the cause is in [docs/diagnosis-journey.md](docs/diagnosis-journey.md).

## Fix

### Option A: script (recommended)

[`Repair-ProtectiveMbr.ps1`](scripts/Repair-ProtectiveMbr.ps1) supports `-WhatIf` and `-Confirm` (it asks for confirmation by default) and works through these steps:

1. Stops unless all checks pass: elevated session; Windows reports **GPT**; `55 AA` present; **exactly one** `EE` record starting at LBA 1 and three empty records; `EFI PART` at LBA 1.
2. Exits with "nothing to fix" if bytes 0–445 do not start with a file-system boot record (override: `-Force`).
3. Saves the current sector to `lba0_disk<N>_<yyyyMMdd-HHmmss>.bin` next to the script and verifies the file.
4. Zeroes bytes 0–445, writes the sector, reads it back and compares.

```powershell
# dry run: all checks, no writes
powershell -NoProfile -ExecutionPolicy Bypass -File .\Repair-ProtectiveMbr.ps1 -DiskNumber 1 -WhatIf
# the real thing
powershell -NoProfile -ExecutionPolicy Bypass -File .\Repair-ProtectiveMbr.ps1 -DiskNumber 1
```

<details>
<summary>Example output (synthetic disk image)</summary>

```text
[1/5] Prerequisites
[ OK ] Running as Administrator.
[ OK ] Disk 1 (Asgard AS1TS3-S7): 953.9 GB, partition style GPT, logical sector 512 bytes.

[2/5] Reading LBA 0 and LBA 1
       LBA 0, bytes 0x000-0x00F : EB 52 90 4E 54 46 53 20 20 20 20 00 00 00 00 00
       LBA 0, record at 0x1BE   : 00 00 02 00 EE FE FF FF 01 00 00 00 AF D2 3B 77
       LBA 0, signature 0x1FE   : 55 AA
       LBA 1, bytes 0x000-0x007 : 45 46 49 20 50 41 52 54

[3/5] Safety checks
[ OK ] Windows reports partition style GPT.
[ OK ] Boot signature 55 AA present at 0x1FE.
[ OK ] Exactly one partition record of type 0xEE, starting at LBA 1; the other three records are empty.
[ OK ] GPT header signature 'EFI PART' present at LBA 1.
[WARN] Bytes 0-445 start with a file-system boot record: NTFS (OEM ID 'NTFS    '). This is what has to be removed.
       The copy describes a partition that starts at LBA 444416 and is 1999964159 sectors long.

Confirm
Are you sure you want to perform this action?
Performing the operation "Zero bytes 0-445 of sector 0 (LBA 0), keep the partition records and 55 AA" on target "Disk 1 (Asgard AS1TS3-S7)".
[Y] Yes  [A] Yes to All  [N] No  [L] No to All  [S] Suspend  [?] Help (default is "Y"): y

[4/5] Backup
[ OK ] Saved the current sector 0 (512 bytes) to C:\fix-uefi-boot-ntfs-in-mbr\lba0_disk1_20261208-153000.bin (verified).

[5/5] Writing and verifying
[ OK ] Wrote sector 0: bytes 0-445 set to zero, bytes 446-511 unchanged.
[ OK ] Read back and verified. Detector verdict for this disk is now: OK.
       LBA 0, bytes 0x000-0x00F : 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
       LBA 0, record at 0x1BE   : 00 00 02 00 EE FE FF FF 01 00 00 00 AF D2 3B 77
       LBA 0, signature 0x1FE   : 55 AA

Next steps
  1. Restart and open the BIOS setup.
  2. Set CSM Support -> Disabled, then Save & Exit.
  3. "Windows Boot Manager" for Asgard AS1TS3-S7 should now be listed in Boot Option Priorities.
```

</details>

Then, in the BIOS: **CSM Support → Disabled**.

### Option B: by hand (PowerShell one-liners)

These are the commands that fixed the real disk. The only change is that the disk number (`$d`) and the expected name (`$name`) are now variables. Each command is **one line**. Run them in an elevated PowerShell.

> [!CAUTION]
> Check the disk number first: `Get-Disk | Format-Table Number, FriendlyName, PartitionStyle, LogicalSectorSize`. Set `$d` to it and `$name` to a part of its `FriendlyName`. These one-liners assume 512-byte logical sectors. For 4096 (4Kn), use the scripts.

**1. Back up sector 0 and check it.** Expected on an affected disk: `OEM: NTFS     | EE: EE | Sig: 55AA`.

```powershell
$d=1; $name='*Asgard*'; if((Get-Disk $d).FriendlyName -notlike $name){throw 'STOP: wrong disk'}; $f=New-Object IO.FileStream(('\\.\PhysicalDrive'+$d),'Open','Read','ReadWrite',512); $b=New-Object byte[] 512; [void]$f.Read($b,0,512); $f.Close(); [IO.File]::WriteAllBytes('C:\lba0_backup.bin',$b); 'OEM: '+[Text.Encoding]::ASCII.GetString($b,3,8)+' | EE: '+$b[450].ToString('X2')+' | Sig: '+$b[510].ToString('X2')+$b[511].ToString('X2')
```

**2. Zero bytes 0–445.** Expected: `WRITTEN OK`.

```powershell
$d=1; $name='*Asgard*'; if((Get-Disk $d).FriendlyName -notlike $name){throw 'STOP: wrong disk'}; $b=[IO.File]::ReadAllBytes('C:\lba0_backup.bin'); if($b.Length -ne 512 -or $b[450] -ne 0xEE -or $b[510] -ne 0x55 -or $b[511] -ne 0xAA){throw 'STOP: backup looks wrong'}; for($i=0;$i -lt 446;$i++){$b[$i]=0}; $f=New-Object IO.FileStream(('\\.\PhysicalDrive'+$d),'Open','ReadWrite','ReadWrite',512); [void]$f.Seek(0,0); $f.Write($b,0,512); $f.Flush(); $f.Close(); 'WRITTEN OK'
```

**3. Verify.** Expected: `First: 00 00 … 00 | Table: 00 00 02 00 EE FE FF FF 01 00 00 00 … | Sig: 55AA`. The last four table bytes depend on the disk size; on the 1 TB Asgard they were `AF D2 3B 77`.

```powershell
$d=1; $f=New-Object IO.FileStream(('\\.\PhysicalDrive'+$d),'Open','Read','ReadWrite',512); $b=New-Object byte[] 512; [void]$f.Read($b,0,512); $f.Close(); 'First: '+(($b[0..15]|ForEach-Object{$_.ToString('X2')}) -join ' ')+' | Table: '+(($b[446..461]|ForEach-Object{$_.ToString('X2')}) -join ' ')+' | Sig: '+$b[510].ToString('X2')+$b[511].ToString('X2')
```

**4. BIOS:** **CSM Support → Disabled**.

> [!IMPORTANT]
> `C:\lba0_backup.bin` holds the **original, broken** sector. It is only for rolling back. Restoring it brings the boot problem back.

## What didn't work

All of these either repaired something that was already fine or acted after the step where the firmware gave up.

| Tried | Why it didn't help |
|---|---|
| Startup Repair from the installation USB | Windows reads the partition table and doesn't see a problem |
| `bcdboot`, recreating and reformatting the EFI partition | The boot loader was fine; the firmware never got as far as the EFI partition |
| Writing boot entries to NVRAM with `bcdedit` (including `bootsequence`) | This Gigabyte firmware deletes boot entries it did not create |
| Only switching CSM | Needed to boot a GPT disk, but it doesn't touch sector 0 |
| "Bind BCD to the new SSD serial number" | BCD finds partitions by their GPT GUIDs, not by the disk serial number |
| Rolling back the BIOS | Not needed: the problem appeared right after the spoofer ran |
| Reinstalling Windows onto the same partition (not tried) | Would not help: sector 0 stays the same. Repartitioning the whole disk would fix it as a side effect but erase all data |

## Side effects that were not the cause

The spoofer changed more than sector 0. None of the following affected booting:

- The SSD serial number reported by the controller differs from the one on the label.
- The WWN is zeroed although the "WWN supported" flag is still set.
- Reserved word 246 of the ATA IDENTIFY data contains `0xEAA5`.
- Secure Boot keys were erased (System Mode: Setup). The AMI setup has **Secure Boot → Restore Factory Keys** to bring them back.

The IDENTIFY block itself is valid: the checksum in word 255 is correct.

## Tips

- **Copy commands straight from the browser.** Messengers such as VK replace `>`/`>>` with other characters and join lines.
- **Quote braces in PowerShell:** `bcdedit /enum "{fwbootmgr}"`. Without quotes PowerShell treats `{...}` as a script block.
- **`mountvol X: /S` may fail** when the running Windows was booted from a USB disk. Assign a letter to the EFI partition with `diskpart` instead (`select disk N`, `select partition N`, `assign letter=S`).
- **`bcdboot` with the wrong EFI-partition letter repairs the wrong disk.** Here it added an extra "Windows 11" entry to the helper disk's boot menu, and that entry failed with `0xc000000e` until it was deleted.
- **A wrong system clock breaks HTTPS**, so links stop opening. Here the BIOS clock was 6 days behind. Sync the time first.
- **UEFI Shell is easiest from a FAT32 USB stick** as `\EFI\BOOT\BOOTX64.EFI` (rename `shellx64.efi` from [pbatard/UEFI-Shell releases](https://github.com/pbatard/UEFI-Shell/releases)). If the stick has a `startup.nsh`, rename it so nothing runs automatically. See [docs/uefi-shell.md](docs/uefi-shell.md).
- **A BIOS update resets settings.** On this board F68d came up with CSM Enabled and Storage Boot Option Control: Legacy Only.

## FAQ

<details>
<summary><b>Is this safe for my data?</b></summary>

Only bytes 0–445 of sector 0 change. A GPT disk doesn't use them for UEFI boot: the UEFI specification defines them as boot code that UEFI systems ignore, followed by a disk signature that must be zero. The partition records, the `55 AA` signature, both GPT headers, the partitions and the files are not touched. The script saves the sector first, reads the backup file back and compares it, and reads the sector back after writing.
</details>

<details>
<summary><b>My disk is MBR, not GPT. Can I use this?</b></summary>

**No.** On an MBR disk, bytes 0–439 are the boot code that legacy BIOS/CSM boot runs, and bytes 440–443 are the disk signature Windows uses to find its partitions. Zeroing them breaks booting. The repair script refuses such disks: it checks Windows' partition style, the `EE` record and `EFI PART` at LBA 1. The manual commands check for the `EE` record.
</details>

<details>
<summary><b>How do I roll back?</b></summary>

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Restore-Lba0.ps1 -DiskNumber 1 -BackupFile .\lba0_disk1_20261208-153000.bin
```

[`Restore-Lba0.ps1`](scripts/Restore-Lba0.ps1) refuses a backup that is not exactly one sector long, that is not a protective MBR, or whose partition records differ from the disk (most likely a backup of another disk). It saves the current sector as `..._before-restore.bin` before writing. It also accepts `C:\lba0_backup.bin` from the manual method. Remember: the backup is the broken sector, so the boot problem comes back.
</details>

<details>
<summary><b>Why disable CSM?</b></summary>

With CSM enabled the board listed the disk only as a legacy entry (`P0: Asgard AS1TS3-S7`). A Windows installation on a GPT disk does not boot in legacy mode. After sector 0 was fixed and CSM disabled, `Windows Boot Manager (P0: Asgard AS1TS3-S7)` appeared in Boot Option Priorities.
</details>

<details>
<summary><b>I don't have a second Windows PC.</b></summary>

The tested path was a second disk with a clean Windows 11, connected through USB and booted on the same PC. Connecting the SSD to any other Windows 10/11 machine (internally or through a SATA–USB adapter) gives the same access. The scripts need Windows PowerShell 5.1 or newer and administrator rights.
</details>

<details>
<summary><b>Will it break again?</b></summary>

Probably, if the same tool runs again. That is an assumption: it will most likely write the boot sector to the start of the disk again. Don't run it again, remove it from autostart if it is there, and re-run the detector if in doubt.
</details>

<details>
<summary><b>Does it work on other boards, other firmware, NVMe or 4Kn disks?</b></summary>

The real-hardware result comes from one Gigabyte B450M DS3H (F68d, AMI Aptio) with a 512-byte-sector SATA SSD. The detector reports the sector condition regardless of firmware, and zeroing this area is what the UEFI specification prescribes for any GPT disk. Other firmware may parse the GPT despite the signature, or may fail the same way: not verified. 4Kn handling (4096-byte logical sectors) is covered by tests on disk images only.
</details>

## Tested on

| Component | Value |
|---|---|
| Motherboard | Gigabyte B450M DS3H |
| BIOS | F68d (AMI Aptio, UEFI 2.70) |
| System SSD | Asgard AS1TS3-S7, 1 TB, SATA (Realtek RL6643 controller, firmware VE1R900F) |
| Partitioning | GPT: EFI partition 200 MB (FAT32) + Windows partition (NTFS) |
| Repair environment | A second disk with a clean Windows 11, connected through USB |
| Scripts | Windows PowerShell 5.1; CI also runs the tests on PowerShell 7 |

## Repository layout

```text
scripts/
  Test-NtfsVbrInMbr.ps1     detector, read-only
  Repair-ProtectiveMbr.ps1  fix: backup, zero bytes 0-445, verify
  Restore-Lba0.ps1          rollback from a backup
  ProtectiveMbr.psm1        shared analysis and raw sector I/O
tests/
  *.Tests.ps1               Pester 5 tests
  fixtures/*.hex            sector images in hex (affected, clean, MBR, empty, superfloppy)
docs/
  diagnosis-journey.md      the ten checks that led to the cause
  uefi-shell.md             making a UEFI Shell USB stick and reading its output
```

All scripts run on Windows PowerShell 5.1 and PowerShell 7, need no external modules, use `Set-StrictMode` and have comment-based help (`Get-Help .\Repair-ProtectiveMbr.ps1 -Full`).

## Similar problem on other hardware?

Open an issue with the [similar problem](https://github.com/int3re/fix-uefi-boot-ntfs-in-mbr/issues/new?template=similar-problem.yml) template: board, BIOS version, disk model, detector output and `map -r` output. Please remove serial numbers before posting.

## License

[MIT](LICENSE)

<sub>Keywords: Windows Boot Manager missing from BIOS boot options, SSD not listed as UEFI boot device, Windows won't boot after HWID spoofer, 0xc000000e winload.efi, protective MBR, LBA 0, NTFS VBR in MBR, superfloppy, AMI Aptio, Gigabyte B450M DS3H F68d, Asgard AS1TS3-S7.</sub>

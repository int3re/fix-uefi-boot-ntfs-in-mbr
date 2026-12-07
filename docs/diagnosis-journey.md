**English** | [Русский](diagnosis-journey.ru.md)

# Diagnosis journey: ten checks to the cause

[← back to README](../README.md)

All checks were run from a helper disk with a clean Windows 11, connected through USB. Each check ruled out one possible cause. The decisive one was the UEFI Shell, because it showed the disk the way the firmware itself sees it.

In the commands below, `D:` is the Windows partition of the affected SSD and `S:` is its EFI partition, as seen from the helper Windows.

| # | Check | Result | Conclusion |
|---|---|---|---|
| 1 | `diskpart`: `list disk`, `list vol` | GPT, EFI partition 200 MB (FAT32), Windows partition 953 GB | The partitioning is in place |
| 2 | `bcdboot D:\Windows /s S: /f UEFI` | "Boot files successfully created", but the SSD still did not appear in the BIOS | Not a boot-loader problem |
| 3 | BIOS: CSM → Disabled, Storage Boot Option Control → UEFI Only | The boot list is empty | The firmware sees nothing bootable on the SSD |
| 4 | PowerShell: the `EE` record in sector 0, primary and backup GPT headers with their CRC32 | Everything correct | The partition table is intact (the start of sector 0 was not checked at this point) |
| 5 | EFI partition type and attributes, formatting, `bcdboot` again | `c12a7328-…`, `0x8000000000000000`, `bootx64.efi` present | The EFI partition is fine |
| 6 | Starting the SSD's Windows through the helper disk's boot manager | `0xc000000e` on `winload.efi` | UEFI cannot open the SSD's partitions |
| 7 | `smartctl -x` and `smartctl --identify` | IDENTIFY block valid, SSD healthy; serial differs from the label, WWN = 0 | Not the SSD itself |
| 8 | The SSD through a USB adapter; the same adapter with the helper disk for comparison | The board sees the device but no partitions; the helper disk boots | The problem is in the data on the disk, not in the port |
| 9 | UEFI Shell: `map -r` | The SSD is `FS1` on the whole-disk path `Sata(0x0,0xFFFF,0x0)`, no `HD(...)` partitions | The firmware takes the whole disk for one volume |
| 10 | UEFI Shell: `dblk BLK2 0 1` and `dblk BLK2 1 1` | Sector 0 carries the `NTFS` signature; sector 1 holds an intact `EFI PART` header | **Cause found** |

## Notes on the individual checks

**Check 4** looked at exactly the right sector, but only at its partition record and at the GPT behind it. The first 446 bytes, where the problem was, were not checked. Reading the OEM ID at offset 3 of LBA 0 would have shown `NTFS` right there. [`Test-NtfsVbrInMbr.ps1`](../scripts/Test-NtfsVbrInMbr.ps1) now does exactly that.

**Check 5.** `c12a7328-f81f-11d2-ba4b-00a0c93ec93b` is the standard EFI System Partition type GUID, and `0x8000000000000000` is the "no drive letter" attribute that Windows sets on it. Both were as expected.

**Check 6.** The helper disk's boot manager started and found the BCD entry, but `winload.efi` on the SSD could not be loaded. That fits a firmware that exposes the SSD as one partition-less volume: the partition the BCD entry points to simply does not exist for UEFI.

**Checks 9 and 10.** The UEFI Shell ran from a USB stick as `\EFI\BOOT\BOOTX64.EFI`, because this firmware deletes boot entries it did not create. See [uefi-shell.md](uefi-shell.md).

## Detours

- **"Bind BCD to the new SSD serial number"**, advice from another AI chat. BCD finds partitions by their GPT GUIDs, not by the disk serial, so this could not work. On top of that, the `bcdboot … /s S:` it suggested ran against the helper disk's EFI partition. It added an extra "Windows 11" entry pointing at the SSD to the helper's boot menu, and the helper disk then failed with `0xc000000e` until the entry was deleted.
- **BIOS update.** The BIOS was updated to F68d after the spoofer had run. The update reset the settings to defaults (CSM Enabled, Storage Boot Option Control: Legacy Only). The update was not the cause: the problem existed before it, and no rollback was needed.
- **Spoofed SSD identity.** The controller now reports a serial number that differs from the label and a zero WWN. Check 7 showed that the IDENTIFY block is still valid, and the firmware does not use these values to decide what to boot.

## After the cause was found

1. Bytes 0–445 of sector 0 were zeroed, keeping the partition record and `55 AA`. See [Fix](../README.md#fix).
2. BIOS: CSM Support → Disabled.
3. Boot Option Priorities immediately listed **Windows Boot Manager (P0: Asgard AS1TS3-S7)**, and Windows booted.

**English** | [Русский](uefi-shell.ru.md)

# UEFI Shell: see the disk the way the firmware does

[← back to README](../README.md)

Windows reads the partition table itself and can report a perfectly healthy disk while the firmware sees something else. The UEFI Shell runs inside the firmware and uses the firmware's own disk and file-system drivers, so `map` shows what the firmware actually recognised. In this case, that was the step that found the cause.

## What you need

- A USB stick formatted as **FAT32**.
- `shellx64.efi` from [pbatard/UEFI-Shell releases](https://github.com/pbatard/UEFI-Shell/releases).
- Secure Boot that is not enforcing. The shell is not signed for Secure Boot. In this case the spoofer had erased the Secure Boot keys (System Mode: Setup), so nothing had to be changed.

## Make the stick

The firmware starts `\EFI\BOOT\BOOTX64.EFI` from a FAT32 stick without any boot entry. That matters here, because this Gigabyte firmware deletes boot entries it did not create.

In `cmd` (here `E:` is the stick):

```bat
mkdir E:\EFI\BOOT
copy shellx64.efi E:\EFI\BOOT\BOOTX64.EFI
```

If the stick already has files there (for example, a Windows installation stick), rename them first so you can restore them later. Run `ren E:\EFI\BOOT\BOOTX64.EFI BOOTX64.efi.bak` before the `copy`. If there is an `E:\EFI\BOOT\startup.nsh`, also run `ren E:\EFI\BOOT\startup.nsh startup.nsh.bak` so the shell does not run anything automatically.

## Boot it

1. Plug in the stick and open the boot menu (F12 on Gigabyte boards).
2. Choose the **UEFI:** entry of the stick, not the legacy one.
3. At the `Shell>` prompt, run the commands below. Add `-b` to page long output (`map -r -b`).

## Commands

| Command | What it does |
|---|---|
| `map -r` | Re-creates the default mappings and lists every file system (`FSn`) and block device (`BLKn`) with its device path |
| `dblk BLKn 0 1` | Hex dump of 1 block of `BLKn` starting at LBA 0: the protective MBR |
| `dblk BLKn 1 1` | Hex dump of LBA 1: the primary GPT header |
| `exit` | Leaves the shell, back to the firmware |

### Finding the right `BLKn`

In the `map -r` output, find the SSD by its device path. A SATA disk has `Sata(...)` in it. The `BLKn` with exactly that path and no `HD(...)` at the end is the whole disk. On a healthy GPT disk there are additional entries with `…/HD(1,GPT,…)`, `…/HD(2,GPT,…)` and so on for the partitions. In this case, the whole-disk device was `BLK2`.

## Reading the result

| | Affected disk | Healthy GPT disk |
|---|---|---|
| `map -r` | The SSD appears as `FSn` on the whole-disk path, with no `HD(...)` entries | `FSn`/`BLKn` entries with `…/HD(n,GPT,…)` |
| `dblk BLKn 0 1` | Starts with `EB 52 90 4E 54 46 53 20 20 20 20` (`.R.NTFS    `) | Zeros or MBR boot code. Either way `EE` at `0x1C2` and `55 AA` at `0x1FE` |
| `dblk BLKn 1 1` | Starts with `45 46 49 20 50 41 52 54` (`EFI PART`) | The same |

### What the affected SSD showed

- `map -r`: the SSD was `FS1` (an alias starting with `F`) on `PciRoot(0x0)/Pci(0x1,0x3)/Pci(0x0,0x1)/Sata(0x0,0xFFFF,0x0)`, with no `HD(...)` entries at all. The firmware had mounted the whole disk as one volume.
- `dblk BLK2 0 1`: an NTFS boot sector (`EB 52 90`, `NTFS`) in sector 0.
- `dblk BLK2 1 1`: an intact GPT header, `EFI PART`.

Together these say that the partition table is fine, and that the firmware never reads it because it trusts the file-system signature in sector 0.

## Restore the stick afterwards

`cmd` as administrator, with `E:` as the stick. Run only the lines that apply to your stick:

```bat
del E:\EFI\BOOT\BOOTX64.EFI
ren E:\EFI\BOOT\BOOTX64.efi.bak BOOTX64.efi
ren E:\EFI\BOOT\startup.nsh.bak startup.nsh
```

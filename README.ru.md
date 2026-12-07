[English](README.md) | **Русский**

# Windows не загружается в UEFI: загрузочный сектор NTFS в защитной MBR

HWID-спуфер записал копию загрузочного сектора NTFS раздела Windows поверх первых 446 байт GPT-диска. После этого прошивка AMI перестала видеть на SSD EFI-раздел, а Windows никакой проблемы не замечала. Обнуление байт 0–445 сектора 0 вернуло загрузку.

[![Windows 10 | 11](https://img.shields.io/badge/Windows-10%20%7C%2011-0078D6)](#на-чём-проверено)
[![UEFI / GPT](https://img.shields.io/badge/firmware-UEFI%20%2F%20GPT-6f42c1)](#причина)
[![PowerShell 5.1+](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE)](#исправление)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)
[![CI](https://img.shields.io/github/actions/workflow/status/int3re/fix-uefi-boot-ntfs-in-mbr/ci.yml?branch=main&label=CI)](https://github.com/int3re/fix-uefi-boot-ntfs-in-mbr/actions/workflows/ci.yml)

> [!NOTE]
> Это реальный случай, проверено на плате **Gigabyte B450M DS3H** (BIOS **F68d**, AMI Aptio, UEFI 2.70) с SSD **Asgard AS1TS3-S7** на 1 ТБ (SATA). Скрипты находят и исправляют такое же состояние сектора 0 на любом GPT-диске. Реагируют ли на него так же другие прошивки, не проверялось.

## Содержание

- [Это ваша проблема?](#это-ваша-проблема)
- [Коротко: исправление за 3 шага](#коротко-исправление-за-3-шага)
- [Причина](#причина)
- [Диагностика](#диагностика)
- [Исправление](#исправление)
- [Что не помогло](#что-не-помогло)
- [Побочные изменения, которые не были причиной](#побочные-изменения-которые-не-были-причиной)
- [Советы](#советы)
- [Вопросы и ответы](#вопросы-и-ответы)
- [На чём проверено](#на-чём-проверено)
- [Структура репозитория](#структура-репозитория)

## Это ваша проблема?

- [ ] Windows стояла на GPT-диске и загружалась в режиме UEFI, но перестала грузиться сразу после запуска программы, которая работает с дисками на низком уровне (здесь это был HWID-спуфер).
- [ ] В меню загрузки (F12 на платах Gigabyte) диск есть только как Legacy-пункт вида `P0: <модель диска>`: без `UEFI:` и без `Windows Boot Manager`.
- [ ] При **CSM Support → Disabled** список **Boot Option Priorities** пустой.
- [ ] Восстановление запуска с установочной флешки Windows не помогает.
- [ ] Если запустить эту Windows через загрузчик другого диска, появляется ошибка:
  ```text
  The application or operating system couldn't be loaded because a required file is missing or contains errors.
  File: \Windows\system32\winload.efi
  Error code: 0xc000000e
  ```
- [ ] Из другой Windows диск выглядит идеально: GPT, EFI-раздел, раздел Windows, все файлы на месте.

Если похоже, [детектор](#1-запустите-детектор-только-чтение) (только чтение) за несколько секунд скажет точно.

## Коротко: исправление за 3 шага

> [!WARNING]
> Только для **GPT**-дисков, которые детектор пометил как **AFFECTED**. К MBR-диску не применять. Скрипт откажется работать с MBR-диском и до любой записи сохранит копию сектора 0.

Нужна любая рабочая Windows 10/11, к которой поражённый SSD подключён **вторым** диском: внутри корпуса, через переходник SATA–USB или, как в этом случае, через вторую Windows, загруженную с USB-диска на том же ПК.

1. **Проверка.** Скачайте zip из [последнего релиза](https://github.com/int3re/fix-uefi-boot-ntfs-in-mbr/releases/latest) и распакуйте. Откройте **PowerShell от имени администратора**, перейдите (`cd`) в распакованную папку и выполните:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\Test-NtfsVbrInMbr.ps1
   ```
   Запомните номер диска с вердиктом `AFFECTED`.
2. **Исправление.** Подставьте этот номер вместо `1` и ответьте `Y`:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\Repair-ProtectiveMbr.ps1 -DiskNumber 1
   ```
   Скрипт сохранит копию сектора 0 рядом с собой, обнулит байты 0–445, оставит таблицу разделов и `55 AA` как есть, затем прочитает сектор обратно и сверит.
3. **BIOS.** Перезагрузитесь, зайдите в BIOS, поставьте **CSM Support → Disabled**, затем Save & Exit. В этом случае в Boot Option Priorities сразу появился **Windows Boot Manager (P0: Asgard AS1TS3-S7)**, и Windows загрузилась.

## Причина

На GPT-диске в секторе 0 (LBA 0) лежит *защитная MBR*. Настоящая таблица разделов, GPT, начинается с LBA 1. По спецификации UEFI защитная MBR устроена так:

```text
Смещение     Поле                        Спецификация UEFI
0x000-0x1B7  Boot code                   не используется UEFI-системами
0x1B8-0x1BB  Unique MBR disk signature   не используется, должна быть нулевой
0x1BC-0x1BD  Unknown                     не используется, должны быть нули
0x1BE-0x1CD  Запись раздела 1            тип EE, начало LBA 1, на весь диск
0x1CE-0x1FD  Записи разделов 2-4         нули
0x1FE-0x1FF  Подпись                     55 AA
```

На поражённом SSD байты `0x000–0x1BD` были перезаписаны копией загрузочного сектора NTFS (VBR) раздела Windows. Сектор 0 до исправления:

| Смещение | Должно быть (GPT-диск) | Было на поражённом SSD |
|---|---|---|
| `0x000–0x00A` | загрузочный код MBR или нули | `EB 52 90` + `NTFS    `: начало загрузочного сектора NTFS |
| `0x01C` | — | `00 C8 06 00` = 444 416: «скрытые секторы», номер сектора, с которого начинается раздел Windows |
| `0x028` | — | `FF 07 35 77` = 1 999 964 159: число секторов раздела Windows |
| `0x048` | — | серийный номер тома `XXXX-XXXX`, не совпадает с серийником самого раздела |
| `0x054–0x1BD` | загрузочный код MBR или нули | код загрузки NTFS со строками `A disk read error occurred` и `BOOTMGR is compressed` |
| `0x1BE–0x1CD` | защитная запись GPT | `00 00 02 00 EE FE FF FF 01 00 00 00 AF D2 3B 77`: в порядке |
| `0x1FE–0x1FF` | `55 AA` | `55 AA`: в порядке |

Всё остальное было цело: основной заголовок GPT (LBA 1), резервный (последний LBA), таблица разделов и их контрольные суммы CRC32, тип и атрибуты EFI-раздела.

```mermaid
flowchart TB
    S["Сектор 0 (LBA 0)<br/>байты 0-445: копия загрузочного сектора NTFS, EB 52 90 'NTFS'<br/>байты 446-511: защитная запись EE и 55 AA, целы"]
    S --> FW["Прошивка UEFI (AMI Aptio)"]
    S --> WIN["Windows"]
    FW --> F1["Видит загрузочную запись 'NTFS'<br/>в начале диска"]
    F1 --> F2["Считает весь диск одним томом<br/>без разделов ('superfloppy')"]
    F2 --> F3["GPT не читает:<br/>EFI-раздела нет, загружать нечего"]
    WIN --> W1["Читает таблицу разделов:<br/>запись EE означает GPT"]
    W1 --> W2["Читает заголовок GPT в LBA 1"]
    W2 --> W3["Видит EFI-раздел и раздел Windows:<br/>поломки не замечает"]
    classDef bad fill:#ffebe9,stroke:#cf222e,color:#1f2328
    classDef good fill:#dafbe1,stroke:#1a7f37,color:#1f2328
    class S,F3 bad
    class W3 good
```

**Что наблюдалось в прошивке.** Прошивка AMI на этой плате видит в LBA 0 сигнатуру загрузочной записи файловой системы (`NTFS`), считает весь диск одним томом без разделов («superfloppy») и GPT не разбирает. UEFI Shell показал именно это: `map -r` выводил диск как `FS1` на пути всего диска `PciRoot(0x0)/Pci(0x1,0x3)/Pci(0x0,0x1)/Sata(0x0,0xFFFF,0x0)`, и ни одного раздела `HD(...)`.

**Почему Windows ничего не замечала.** Windows ориентируется на таблицу разделов (запись `EE` означает GPT). Поэтому все стандартные средства ремонта сообщают об успехе, но не меняют ничего важного.

**Почему помогает обнуление.** Когда перед таблицей разделов остаются только нули, прошивка читает таблицу так же, как Windows, и находит EFI-раздел. Для UEFI-загрузки с GPT-диска байты 0–445 не нужны, а подпись диска в этом диапазоне по спецификации и так должна быть нулевой.

**Как сектор туда попал (предположение, не проверено).** Вероятно, при смене серийного номера тома спуфер записал изменённый загрузочный сектор раздела не в начало раздела, а в начало физического диска. Копия с этим согласуется: «скрытые секторы» в ней указывают на начало раздела Windows, размер совпадает с размером раздела, а серийник тома отличается от серийника самого раздела.

## Диагностика

### 1. Запустите детектор (только чтение)

[`Test-NtfsVbrInMbr.ps1`](scripts/Test-NtfsVbrInMbr.ps1) читает сектор 0 каждого диска и ничего не записывает. Он читает один логический сектор (на 4Kn-дисках это 4096 байт) и анализирует его первые 512 байт. Запускайте из PowerShell от имени администратора:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Test-NtfsVbrInMbr.ps1
```

<details>
<summary>Пример вывода (синтетические образы: один исправный диск, один поражённый)</summary>

```text
Disk Model            SizeGB Style ProtectiveMBR BootRecordAtLBA0 Verdict
---- -----            ------ ----- ------------- ---------------- -------
   0 Helper SSD        476,9 GPT   yes           no               OK
   1 Asgard AS1TS3-S7  953,9 GPT   yes           NTFS             AFFECTED


[WARN] Disk 1 (Asgard AS1TS3-S7) is AFFECTED: sector 0 is a GPT protective MBR, but bytes 0-445 contain a file-system boot sector (NTFS).
       The copy describes a partition that starts at LBA 444416 and is 1999964159 sectors long.
       UEFI firmware may treat this disk as one volume without partitions and skip its EFI partition.
       Fix (backs up sector 0 first):  .\Repair-ProtectiveMbr.ps1 -DiskNumber 1
```

</details>

| Столбец | Значение |
|---|---|
| `ProtectiveMBR` | `yes`: есть `55 AA`, ровно одна запись `EE` с началом в LBA 1, остальные три записи пустые |
| `BootRecordAtLBA0` | `NTFS` / `FAT32` / `FAT` / `exFAT`, если байты 0–445 начинаются с загрузочной записи этой ФС (инструкция перехода и идентификатор ФС), иначе `no` |
| `Verdict` | `AFFECTED` = оба условия выше; `OK` = всё остальное; `READ ERROR` = сектор 0 не прочитался |

У флешки, отформатированной без таблицы разделов («superfloppy»), загрузочная запись в секторе 0 — это норма. Записи `EE` у неё нет, поэтому вердикт будет `OK`.

### 2. Необязательно: посмотреть глазами прошивки (UEFI Shell)

Для исправления этот шаг не нужен, но именно он доказал причину. Как сделать флешку: [docs/uefi-shell.ru.md](docs/uefi-shell.ru.md).

| Команда | Поражённый диск | Исправный GPT-диск |
|---|---|---|
| `map -r` | SSD виден как `FSn` на пути всего диска, например `…/Sata(0x0,0xFFFF,0x0)`, разделов `HD(...)` нет | записи `FSn`/`BLKn` с `…/HD(1,GPT,…)` для разделов |
| `dblk BLKn 0 1` (сектор 0) | начинается с `EB 52 90 4E 54 46 53 20 20 20 20` (`.R.NTFS    `) | нули или загрузочный код MBR; `EE` по смещению `0x1C2`, `55 AA` по `0x1FE` |
| `dblk BLKn 1 1` (сектор 1) | начинается с `45 46 49 20 50 41 52 54` (`EFI PART`) | так же |

`BLKn` — блочное устройство, путь которого совпадает с путём SSD и не содержит `HD(...)`. В этом случае это был `BLK2`.

Все десять проверок, которые привели к причине: [docs/diagnosis-journey.ru.md](docs/diagnosis-journey.ru.md).

## Исправление

### Вариант A: скрипт (рекомендуется)

[`Repair-ProtectiveMbr.ps1`](scripts/Repair-ProtectiveMbr.ps1) поддерживает `-WhatIf` и `-Confirm` (по умолчанию спрашивает подтверждение) и работает так:

1. Останавливается, если не пройдена хотя бы одна проверка: запуск от администратора; Windows видит диск как **GPT**; есть `55 AA`; **ровно одна** запись `EE` с началом в LBA 1 и три пустые; в LBA 1 есть `EFI PART`.
2. Если байты 0–445 не начинаются с загрузочной записи ФС, сообщает «исправлять нечего» и выходит (обойти можно ключом `-Force`).
3. Сохраняет текущий сектор в `lba0_disk<N>_<yyyyMMdd-HHmmss>.bin` рядом со скриптом и проверяет файл.
4. Обнуляет байты 0–445, записывает сектор, читает его обратно и сверяет.

```powershell
# пробный прогон: все проверки, без записи
powershell -NoProfile -ExecutionPolicy Bypass -File .\Repair-ProtectiveMbr.ps1 -DiskNumber 1 -WhatIf
# по-настоящему
powershell -NoProfile -ExecutionPolicy Bypass -File .\Repair-ProtectiveMbr.ps1 -DiskNumber 1
```

<details>
<summary>Пример вывода (синтетический образ диска)</summary>

```text
[1/5] Prerequisites
[ OK ] Running as Administrator.
[ OK ] Disk 1 (Asgard AS1TS3-S7): 953,9 GB, partition style GPT, logical sector 512 bytes.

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

Затем в BIOS: **CSM Support → Disabled**.

### Вариант B: вручную (однострочники PowerShell)

Это те самые команды, которые починили реальный диск. Изменение одно: номер диска (`$d`) и ожидаемое имя (`$name`) теперь заданы переменными. Каждая команда — **одна строка**. Запускайте в PowerShell от имени администратора.

> [!CAUTION]
> Сначала уточните номер диска: `Get-Disk | Format-Table Number, FriendlyName, PartitionStyle, LogicalSectorSize`. Запишите его в `$d`, а часть `FriendlyName` — в `$name`. Однострочники рассчитаны на логический сектор 512 байт. Для 4096 (4Kn) используйте скрипты.

**1. Резервная копия сектора 0 и проверка.** На поражённом диске ожидается: `OEM: NTFS     | EE: EE | Sig: 55AA`.

```powershell
$d=1; $name='*Asgard*'; if((Get-Disk $d).FriendlyName -notlike $name){throw 'STOP: wrong disk'}; $f=New-Object IO.FileStream(('\\.\PhysicalDrive'+$d),'Open','Read','ReadWrite',512); $b=New-Object byte[] 512; [void]$f.Read($b,0,512); $f.Close(); [IO.File]::WriteAllBytes('C:\lba0_backup.bin',$b); 'OEM: '+[Text.Encoding]::ASCII.GetString($b,3,8)+' | EE: '+$b[450].ToString('X2')+' | Sig: '+$b[510].ToString('X2')+$b[511].ToString('X2')
```

**2. Обнуление байт 0–445.** Ожидается: `WRITTEN OK`.

```powershell
$d=1; $name='*Asgard*'; if((Get-Disk $d).FriendlyName -notlike $name){throw 'STOP: wrong disk'}; $b=[IO.File]::ReadAllBytes('C:\lba0_backup.bin'); if($b.Length -ne 512 -or $b[450] -ne 0xEE -or $b[510] -ne 0x55 -or $b[511] -ne 0xAA){throw 'STOP: backup looks wrong'}; for($i=0;$i -lt 446;$i++){$b[$i]=0}; $f=New-Object IO.FileStream(('\\.\PhysicalDrive'+$d),'Open','ReadWrite','ReadWrite',512); [void]$f.Seek(0,0); $f.Write($b,0,512); $f.Flush(); $f.Close(); 'WRITTEN OK'
```

**3. Проверка записи.** Ожидается: `First: 00 00 … 00 | Table: 00 00 02 00 EE FE FF FF 01 00 00 00 … | Sig: 55AA`. Последние четыре байта записи зависят от размера диска; на Asgard 1 ТБ это были `AF D2 3B 77`.

```powershell
$d=1; $f=New-Object IO.FileStream(('\\.\PhysicalDrive'+$d),'Open','Read','ReadWrite',512); $b=New-Object byte[] 512; [void]$f.Read($b,0,512); $f.Close(); 'First: '+(($b[0..15]|ForEach-Object{$_.ToString('X2')}) -join ' ')+' | Table: '+(($b[446..461]|ForEach-Object{$_.ToString('X2')}) -join ' ')+' | Sig: '+$b[510].ToString('X2')+$b[511].ToString('X2')
```

**4. BIOS:** **CSM Support → Disabled**.

> [!IMPORTANT]
> В `C:\lba0_backup.bin` лежит **исходный, испорченный** сектор. Он нужен только для отката. Если восстановить его, проблема с загрузкой вернётся.

## Что не помогло

Всё это чинило то, что и так было исправно, или срабатывало уже после того шага, на котором спотыкалась прошивка.

| Что пробовали | Почему не сработало |
|---|---|
| Восстановление запуска с установочной флешки | Windows читает таблицу разделов и проблемы не видит |
| `bcdboot`, пересоздание и форматирование EFI-раздела | Загрузчик был в порядке, прошивка просто не доходила до EFI-раздела |
| Записи загрузки в NVRAM через `bcdedit` (в том числе `bootsequence`) | Эта прошивка Gigabyte удаляет записи загрузки, которые создала не она |
| Только переключение CSM | Для загрузки GPT-диска нужно, но сектор 0 не чинит |
| «Привязать BCD к новому серийнику SSD» | BCD ищет разделы по GUID из GPT, а не по серийному номеру диска |
| Откат BIOS | Не понадобился: поломка появилась сразу после спуфера |
| Переустановка Windows на тот же раздел (не пробовали) | Не помогла бы: сектор 0 остался бы прежним. Полная переразметка диска исправила бы его попутно, но стёрла бы все данные |

## Побочные изменения, которые не были причиной

Спуфер изменил не только сектор 0. На загрузку не влияло ничего из этого:

- Серийный номер SSD в контроллере не совпадает с номером на наклейке.
- WWN обнулён, хотя флаг «WWN поддерживается» остался.
- В зарезервированное слово 246 блока IDENTIFY записано `0xEAA5`.
- Ключи Secure Boot стёрты (System Mode: Setup). Вернуть их можно в BIOS: **Secure Boot → Restore Factory Keys**.

Сам блок IDENTIFY корректен: контрольная сумма в слове 255 верная.

## Советы

- **Копируйте команды прямо из браузера.** Мессенджеры (например, ВКонтакте) заменяют `>`/`>>` на другие символы и склеивают строки.
- **Фигурные скобки bcdedit в PowerShell берите в кавычки:** `bcdedit /enum "{fwbootmgr}"`. Без кавычек PowerShell считает `{...}` блоком скрипта.
- **`mountvol X: /S` может не сработать**, если текущая Windows загружена с USB-диска. Тогда букву EFI-разделу назначают через `diskpart` (`select disk N`, `select partition N`, `assign letter=S`).
- **`bcdboot` с неправильной буквой EFI-раздела «чинит» не тот диск.** Здесь он добавил в меню загрузки вспомогательного диска лишний пункт «Windows 11», и с ним вспомогательный диск падал с `0xc000000e`, пока пункт не удалили.
- **Неверные системные часы ломают HTTPS**, и ссылки перестают открываться. Здесь часы в BIOS отставали на 6 дней. Сначала синхронизируйте время.
- **UEFI Shell проще всего запускать с флешки FAT32** как `\EFI\BOOT\BOOTX64.EFI` (это переименованный `shellx64.efi` из [релизов pbatard/UEFI-Shell](https://github.com/pbatard/UEFI-Shell/releases)). Если на флешке есть `startup.nsh`, переименуйте его, чтобы ничего не запустилось автоматически. Подробнее: [docs/uefi-shell.ru.md](docs/uefi-shell.ru.md).
- **Обновление BIOS сбрасывает настройки.** На этой плате после F68d стояли CSM Enabled и Storage Boot Option Control: Legacy Only.

## Вопросы и ответы

<details>
<summary><b>Это безопасно для данных?</b></summary>

Меняются только байты 0–445 сектора 0. Для UEFI-загрузки с GPT-диска они не используются: спецификация UEFI описывает их как загрузочный код, который UEFI-системы игнорируют, и подпись диска, которая должна быть нулевой. Записи разделов, подпись `55 AA`, оба заголовка GPT, разделы и файлы не затрагиваются. Скрипт сначала сохраняет сектор, читает файл копии обратно и сверяет, а после записи читает обратно и сам сектор.
</details>

<details>
<summary><b>У меня диск MBR, а не GPT. Мне подходит?</b></summary>

**Нет.** На MBR-диске байты 0–439 — это загрузочный код, который выполняет Legacy-загрузка (BIOS/CSM), а байты 440–443 — подпись диска, по которой Windows находит свои разделы. Если их обнулить, загрузка сломается. Скрипт ремонта откажется работать с таким диском: он проверяет стиль разметки по данным Windows, запись `EE` и `EFI PART` в LBA 1. Ручные команды проверяют запись `EE`.
</details>

<details>
<summary><b>Как откатить изменения?</b></summary>

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Restore-Lba0.ps1 -DiskNumber 1 -BackupFile .\lba0_disk1_20261208-153000.bin
```

[`Restore-Lba0.ps1`](scripts/Restore-Lba0.ps1) откажется восстанавливать копию, если её размер не равен одному сектору, если это не защитная MBR или если записи разделов в ней не совпадают с диском (скорее всего, это копия с другого диска). Перед записью он сохранит текущий сектор как `..._before-restore.bin`. Копия `C:\lba0_backup.bin` от ручного способа тоже подходит. Помните: в копии испорченный сектор, и проблема с загрузкой вернётся.
</details>

<details>
<summary><b>Зачем выключать CSM?</b></summary>

С включённым CSM плата показывала диск только как Legacy-пункт (`P0: Asgard AS1TS3-S7`). Windows на GPT-диске в Legacy-режиме не грузится. После исправления сектора 0 и выключения CSM в Boot Option Priorities появился `Windows Boot Manager (P0: Asgard AS1TS3-S7)`.
</details>

<details>
<summary><b>У меня нет второго ПК с Windows.</b></summary>

Проверенный путь — второй диск с чистой Windows 11, подключённый через USB и загруженный на том же ПК. Подключить SSD к любому другому компьютеру с Windows 10/11 (внутрь или через переходник SATA–USB) — то же самое. Скриптам нужны Windows PowerShell 5.1 или новее и права администратора.
</details>

<details>
<summary><b>Сломается ли снова?</b></summary>

Скорее всего, да, если снова запустить тот же спуфер. Это предположение: вероятно, он опять запишет загрузочный сектор NTFS в начало диска. Не запускайте его, уберите из автозагрузки, если он там есть, а при сомнениях прогоните детектор ещё раз.
</details>

<details>
<summary><b>Сработает ли на других платах и прошивках, на NVMe или 4Kn-дисках?</b></summary>

На реальном железе проверена одна плата Gigabyte B450M DS3H (F68d, AMI Aptio) с SATA SSD с сектором 512 байт. Детектор сообщает о состоянии сектора независимо от прошивки, а обнуление этой области — то, что спецификация UEFI предписывает для любого GPT-диска. Другие прошивки могут разбирать GPT, несмотря на сигнатуру, а могут ломаться так же — это не проверялось. Работа с 4Kn (логический сектор 4096 байт) проверена только тестами на образах дисков.
</details>

## На чём проверено

| Компонент | Значение |
|---|---|
| Материнская плата | Gigabyte B450M DS3H |
| BIOS | F68d (AMI Aptio, UEFI 2.70) |
| Системный SSD | Asgard AS1TS3-S7, 1 ТБ, SATA (контроллер Realtek RL6643, прошивка VE1R900F) |
| Разметка | GPT: EFI-раздел 200 МБ (FAT32) + раздел Windows (NTFS) |
| Среда для ремонта | Второй диск с чистой Windows 11, подключённый через USB |
| Скрипты | Windows PowerShell 5.1; в CI тесты также проходят на PowerShell 7 |

## Структура репозитория

```text
scripts/
  Test-NtfsVbrInMbr.ps1     детектор, только чтение
  Repair-ProtectiveMbr.ps1  исправление: копия, обнуление байт 0-445, проверка
  Restore-Lba0.ps1          откат из копии
  ProtectiveMbr.psm1        общий анализ сектора и чтение/запись секторов
tests/
  *.Tests.ps1               тесты Pester 5
  fixtures/*.hex            образы секторов в hex (поражённый, чистый, MBR, пустой, superfloppy)
docs/
  diagnosis-journey.ru.md   десять проверок, которые привели к причине
  uefi-shell.ru.md          флешка с UEFI Shell и как читать её вывод
```

Все скрипты работают в Windows PowerShell 5.1 и PowerShell 7, не требуют внешних модулей, используют `Set-StrictMode` и содержат справку (`Get-Help .\Repair-ProtectiveMbr.ps1 -Full`).

## Похожая проблема на другом железе?

Откройте issue по шаблону [похожая проблема](https://github.com/int3re/fix-uefi-boot-ntfs-in-mbr/issues/new?template=similar-problem.yml): плата, версия BIOS, модель диска, вывод детектора и вывод `map -r`. Перед публикацией удалите серийные номера.

## Лицензия

[MIT](LICENSE)

<sub>Ключевые слова: Windows не загружается после спуфера, пропал Windows Boot Manager в BIOS, SSD не виден как UEFI-устройство, ошибка 0xc000000e winload.efi, защитная MBR, LBA 0, загрузочный сектор NTFS в MBR, superfloppy, AMI Aptio, Gigabyte B450M DS3H F68d, Asgard AS1TS3-S7.</sub>

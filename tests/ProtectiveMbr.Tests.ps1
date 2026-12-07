#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
# Unit tests for the sector-analysis logic in scripts/ProtectiveMbr.psm1.
# Every test works on byte arrays from tests/fixtures/*.hex - no disk is touched.

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    $modulePath = Join-Path -Path $PSScriptRoot -ChildPath '..\scripts\ProtectiveMbr.psm1'
    Import-Module -Name $modulePath -Force

    $script:Affected = Get-Fixture -Name 'affected-ntfs-vbr'
    $script:Clean = Get-Fixture -Name 'clean-protective-mbr'
    $script:Classic = Get-Fixture -Name 'classic-mbr'
    $script:Empty = Get-Fixture -Name 'empty'
    $script:Fat32 = Get-Fixture -Name 'fat32-superfloppy'
    $script:GptHeader = Get-GptHeaderSector
}

Describe 'Fixtures' {
    It '<Name> is exactly 512 bytes' -ForEach @(
        @{ Name = 'affected-ntfs-vbr' }
        @{ Name = 'clean-protective-mbr' }
        @{ Name = 'classic-mbr' }
        @{ Name = 'empty' }
        @{ Name = 'fat32-superfloppy' }
    ) {
        (Get-Fixture -Name $Name).Length | Should -Be 512
    }

    It 'affected fixture carries the values of the real case' {
        ConvertTo-HexString -Bytes $script:Affected -Offset 0 -Count 11 | Should -Be 'EB 52 90 4E 54 46 53 20 20 20 20'
        [BitConverter]::ToUInt32($script:Affected, 0x1C) | Should -Be 444416
        [BitConverter]::ToUInt64($script:Affected, 0x28) | Should -Be 1999964159
        ConvertTo-HexString -Bytes $script:Affected -Offset 0x1BE -Count 16 | Should -Be '00 00 02 00 EE FE FF FF 01 00 00 00 AF D2 3B 77'
        ConvertTo-HexString -Bytes $script:Affected -Offset 0x1FE -Count 2 | Should -Be '55 AA'
    }
}

Describe 'Get-FsBootSignature' {
    It 'detects NTFS in the affected sector' {
        Get-FsBootSignature -Sector $script:Affected | Should -Be 'NTFS'
    }

    It 'detects FAT32 on a superfloppy' {
        Get-FsBootSignature -Sector $script:Fat32 | Should -Be 'FAT32'
    }

    It 'detects exFAT' {
        $s = Copy-ByteArray -Bytes $script:Clean
        [Array]::Copy([byte[]](0xEB, 0x76, 0x90), $s, 3)
        [Array]::Copy([Text.Encoding]::ASCII.GetBytes('EXFAT   '), 0, $s, 3, 8)
        Get-FsBootSignature -Sector $s | Should -Be 'exFAT'
    }

    It 'detects FAT12/FAT16' {
        $s = Copy-ByteArray -Bytes $script:Clean
        [Array]::Copy([byte[]](0xEB, 0x3C, 0x90), $s, 3)
        [Array]::Copy([Text.Encoding]::ASCII.GetBytes('FAT16   '), 0, $s, 0x36, 8)
        Get-FsBootSignature -Sector $s | Should -Be 'FAT'
    }

    It 'returns nothing for <Name>' -ForEach @(
        @{ Name = 'clean-protective-mbr' }
        @{ Name = 'classic-mbr' }
        @{ Name = 'empty' }
    ) {
        Get-FsBootSignature -Sector (Get-Fixture -Name $Name) | Should -BeNullOrEmpty
    }

    It 'ignores an NTFS OEM ID that is not preceded by a jump instruction' {
        $s = Copy-ByteArray -Bytes $script:Affected
        $s[0] = 0x00
        Get-FsBootSignature -Sector $s | Should -BeNullOrEmpty
    }

    It 'rejects a buffer shorter than 512 bytes' {
        { Get-FsBootSignature -Sector (New-Object -TypeName 'byte[]' -ArgumentList 100) } | Should -Throw -ExpectedMessage '*512*'
    }
}

Describe 'Get-MbrPartitionEntry' {
    It 'decodes the protective record of the affected sector' {
        $entries = @(Get-MbrPartitionEntry -Sector $script:Affected)
        $entries.Count | Should -Be 4
        $entries[0].Type | Should -Be 0xEE
        $entries[0].StartLba | Should -Be 1
        $entries[0].SizeInLba | Should -Be 0x773BD2AF
        $entries[0].IsEmpty | Should -BeFalse
        @($entries | Where-Object { $_.IsEmpty }).Count | Should -Be 3
    }

    It 'decodes two NTFS partitions of a classic MBR' {
        $entries = @(Get-MbrPartitionEntry -Sector $script:Classic)
        $entries[0].Type | Should -Be 0x07
        $entries[0].BootIndicator | Should -Be 0x80
        $entries[0].StartLba | Should -Be 2048
        $entries[1].Type | Should -Be 0x07
        $entries[2].IsEmpty | Should -BeTrue
        $entries[3].IsEmpty | Should -BeTrue
    }
}

Describe 'Test-ProtectiveMbr' {
    It 'accepts a clean protective MBR' {
        $r = Test-ProtectiveMbr -Sector $script:Clean
        $r.IsValid | Should -BeTrue
        $r.Problems | Should -BeNullOrEmpty
    }

    It 'accepts the partition table of the affected sector (it was left intact)' {
        (Test-ProtectiveMbr -Sector $script:Affected).IsValid | Should -BeTrue
    }

    It 'rejects a classic MBR: no 0xEE record and non-empty records' {
        $r = Test-ProtectiveMbr -Sector $script:Classic
        $r.IsValid | Should -BeFalse
        ($r.Problems -join ' ') | Should -BeLike '*No partition record of type 0xEE*'
        ($r.Problems -join ' ') | Should -BeLike '*record 0 is not empty*'
    }

    It 'rejects an empty sector: no 55 AA, no 0xEE record' {
        $r = Test-ProtectiveMbr -Sector $script:Empty
        $r.IsValid | Should -BeFalse
        $r.HasBootSignature | Should -BeFalse
        ($r.Problems -join ' ') | Should -BeLike '*55 AA*'
    }

    It 'rejects two 0xEE records' {
        $s = Copy-ByteArray -Bytes $script:Clean
        [Array]::Copy($s, 0x1BE, $s, 0x1CE, 16)
        $r = Test-ProtectiveMbr -Sector $s
        $r.IsValid | Should -BeFalse
        ($r.Problems -join ' ') | Should -BeLike '*2 partition records of type 0xEE*'
    }

    It 'rejects a 0xEE record that does not start at LBA 1' {
        $s = Copy-ByteArray -Bytes $script:Clean
        $s[0x1BE + 8] = 0x02
        $r = Test-ProtectiveMbr -Sector $s
        $r.IsValid | Should -BeFalse
        ($r.Problems -join ' ') | Should -BeLike '*starts at LBA 2*'
    }

    It 'rejects a hybrid MBR (0xEE plus a regular partition)' {
        $s = Copy-ByteArray -Bytes $script:Clean
        [Array]::Copy($script:Classic, 0x1BE, $s, 0x1CE, 16)
        $r = Test-ProtectiveMbr -Sector $s
        $r.IsValid | Should -BeFalse
        ($r.Problems -join ' ') | Should -BeLike '*record 1 is not empty (type 0x07)*'
    }
}

Describe 'Test-GptHeaderSignature' {
    It "finds 'EFI PART'" {
        Test-GptHeaderSignature -Sector $script:GptHeader | Should -BeTrue
    }

    It 'returns false for a zero sector' {
        Test-GptHeaderSignature -Sector $script:Empty | Should -BeFalse
    }
}

Describe 'Get-Lba0Analysis' {
    It 'reports AFFECTED for the sector from the real case' {
        $a = Get-Lba0Analysis -Sector $script:Affected
        $a.Verdict | Should -Be 'AFFECTED'
        $a.FsSignature | Should -Be 'NTFS'
        $a.OemId | Should -Be 'NTFS    '
        $a.IsProtectiveMbr | Should -BeTrue
        $a.BootAreaIsZero | Should -BeFalse
        $a.ClaimedPartitionStartLba | Should -Be 444416
        $a.ClaimedPartitionSectors | Should -Be 1999964159
        $a.FirstBytesHex | Should -BeLike 'EB 52 90 4E 54 46 53 *'
    }

    It 'reports <Verdict> for <Name>' -ForEach @(
        @{ Name = 'clean-protective-mbr'; Verdict = 'OK'; Protective = $true }
        @{ Name = 'classic-mbr'; Verdict = 'OK'; Protective = $false }
        @{ Name = 'empty'; Verdict = 'OK'; Protective = $false }
        @{ Name = 'fat32-superfloppy'; Verdict = 'OK'; Protective = $false }
    ) {
        $a = Get-Lba0Analysis -Sector (Get-Fixture -Name $Name)
        $a.Verdict | Should -Be $Verdict
        $a.IsProtectiveMbr | Should -Be $Protective
    }

    It 'reports a clean protective MBR as all-zero boot area' {
        (Get-Lba0Analysis -Sector $script:Clean).BootAreaIsZero | Should -BeTrue
    }

    It 'analyses only the first 512 bytes of a 4096-byte (4Kn) sector' {
        $big = ConvertTo-PaddedSector -Sector $script:Affected -Size 4096
        $big[1000] = 0xFF
        (Get-Lba0Analysis -Sector $big).Verdict | Should -Be 'AFFECTED'
    }

    It 'decodes the partition an exFAT copy points to' {
        $s = Copy-ByteArray -Bytes $script:Clean
        [Array]::Copy([byte[]](0xEB, 0x76, 0x90), $s, 3)
        [Array]::Copy([Text.Encoding]::ASCII.GetBytes('EXFAT   '), 0, $s, 3, 8)
        [Array]::Copy([BitConverter]::GetBytes([uint64]2048), 0, $s, 0x40, 8)
        [Array]::Copy([BitConverter]::GetBytes([uint64]1000000), 0, $s, 0x48, 8)
        $a = Get-Lba0Analysis -Sector $s
        $a.Verdict | Should -Be 'AFFECTED'
        $a.ClaimedPartitionStartLba | Should -Be 2048
        $a.ClaimedPartitionSectors | Should -Be 1000000
    }
}

Describe 'Test-RepairPrecondition' {
    It 'allows and requires the repair for the affected GPT disk' {
        $r = Test-RepairPrecondition -Lba0 $script:Affected -Lba1 $script:GptHeader -PartitionStyle 'GPT'
        $r.CanRepair | Should -BeTrue
        $r.NeedsRepair | Should -BeTrue
        $r.Problems | Should -BeNullOrEmpty
        @($r.Checks | Where-Object { $_.Passed }).Count | Should -Be 4
    }

    It 'allows but does not require the repair for a clean GPT disk' {
        $r = Test-RepairPrecondition -Lba0 $script:Clean -Lba1 $script:GptHeader -PartitionStyle 'GPT'
        $r.CanRepair | Should -BeTrue
        $r.NeedsRepair | Should -BeFalse
        $r.AlreadyClean | Should -BeTrue
    }

    It 'refuses an MBR disk with regular partitions' {
        $r = Test-RepairPrecondition -Lba0 $script:Classic -Lba1 $script:Empty -PartitionStyle 'MBR'
        $r.CanRepair | Should -BeFalse
        ($r.Problems -join ' ') | Should -BeLike "*partition style 'MBR', not GPT*"
        ($r.Problems -join ' ') | Should -BeLike '*No partition record of type 0xEE*'
    }

    It 'refuses a classic MBR sector even if Windows claims GPT' {
        $r = Test-RepairPrecondition -Lba0 $script:Classic -Lba1 $script:GptHeader -PartitionStyle 'GPT'
        $r.CanRepair | Should -BeFalse
        ($r.Problems -join ' ') | Should -BeLike '*0xEE*'
    }

    It 'refuses the affected sector on a disk Windows reports as MBR' {
        $r = Test-RepairPrecondition -Lba0 $script:Affected -Lba1 $script:GptHeader -PartitionStyle 'MBR'
        $r.CanRepair | Should -BeFalse
    }

    It 'refuses when LBA 1 has no GPT header' {
        $r = Test-RepairPrecondition -Lba0 $script:Affected -Lba1 $script:Empty -PartitionStyle 'GPT'
        $r.CanRepair | Should -BeFalse
        ($r.Problems -join ' ') | Should -BeLike '*EFI PART*'
    }

    It 'refuses an empty sector 0' {
        $r = Test-RepairPrecondition -Lba0 $script:Empty -Lba1 $script:GptHeader -PartitionStyle 'GPT'
        $r.CanRepair | Should -BeFalse
        ($r.Problems -join ' ') | Should -BeLike '*55 AA*'
    }
}

Describe 'ConvertTo-RepairedSector' {
    It 'turns the affected sector into exactly the clean protective MBR' {
        $repaired = ConvertTo-RepairedSector -Sector $script:Affected
        ConvertTo-HexString -Bytes $repaired | Should -Be (ConvertTo-HexString -Bytes $script:Clean)
        (Get-Lba0Analysis -Sector $repaired).Verdict | Should -Be 'OK'
    }

    It 'zeroes bytes 0-445 and keeps bytes 446-511' {
        $repaired = ConvertTo-RepairedSector -Sector $script:Affected
        @($repaired[0..445] | Where-Object { $_ -ne 0 }).Count | Should -Be 0
        Test-ByteArrayEqual -ReferenceBytes $script:Affected -DifferenceBytes $repaired -Offset 446 -Count 66 | Should -BeTrue
    }

    It 'does not modify its input' {
        $before = ConvertTo-HexString -Bytes $script:Affected
        $null = ConvertTo-RepairedSector -Sector $script:Affected
        ConvertTo-HexString -Bytes $script:Affected | Should -Be $before
    }

    It 'keeps bytes 512-4095 of a 4Kn sector' {
        $big = ConvertTo-PaddedSector -Sector $script:Affected -Size 4096
        for ($i = 512; $i -lt 4096; $i += 97) { $big[$i] = 0xA5 }
        $repaired = ConvertTo-RepairedSector -Sector $big
        $repaired.Length | Should -Be 4096
        Test-ByteArrayEqual -ReferenceBytes $big -DifferenceBytes $repaired -Offset 446 -Count (4096 - 446) | Should -BeTrue
        @($repaired[0..445] | Where-Object { $_ -ne 0 }).Count | Should -Be 0
    }
}

Describe 'Test-ByteArrayEqual' {
    It 'compares whole arrays' {
        Test-ByteArrayEqual -ReferenceBytes $script:Clean -DifferenceBytes (Copy-ByteArray -Bytes $script:Clean) | Should -BeTrue
        Test-ByteArrayEqual -ReferenceBytes $script:Clean -DifferenceBytes $script:Affected | Should -BeFalse
    }

    It 'returns false for different lengths' {
        Test-ByteArrayEqual -ReferenceBytes $script:Clean -DifferenceBytes (ConvertTo-PaddedSector -Sector $script:Clean -Size 4096) | Should -BeFalse
    }

    It 'compares a range' {
        Test-ByteArrayEqual -ReferenceBytes $script:Clean -DifferenceBytes $script:Affected -Offset 446 -Count 66 | Should -BeTrue
    }
}

Describe 'Read-RawSector / Write-RawSector (on an image file)' {
    BeforeEach {
        $script:Image = Join-Path -Path $TestDrive -ChildPath 'io.img'
        Initialize-DiskImage -Path $script:Image -Lba0 $script:Affected
    }

    It 'reads LBA 0' {
        $s = Read-RawSector -Path $script:Image -SectorSize 512
        $s.GetType().Name | Should -Be 'Byte[]'
        ConvertTo-HexString -Bytes $s | Should -Be (ConvertTo-HexString -Bytes $script:Affected)
    }

    It 'reads two sectors at once' {
        $s = Read-RawSector -Path $script:Image -SectorSize 512 -Count 2
        $s.Length | Should -Be 1024
        [Text.Encoding]::ASCII.GetString($s, 512, 8) | Should -Be 'EFI PART'
    }

    It 'writes LBA 0 without touching LBA 1' {
        Write-RawSector -Path $script:Image -Data $script:Clean -SectorSize 512
        ConvertTo-HexString -Bytes (Get-ImageSector -Path $script:Image) | Should -Be (ConvertTo-HexString -Bytes $script:Clean)
        Test-GptHeaderSignature -Sector (Get-ImageSector -Path $script:Image -Lba 1) | Should -BeTrue
    }

    It 'rejects data that is not a whole number of sectors' {
        { Write-RawSector -Path $script:Image -Data (New-Object -TypeName 'byte[]' -ArgumentList 100) -SectorSize 512 } | Should -Throw -ExpectedMessage '*whole number*'
    }

    It 'rejects a sector size that is not a multiple of 512' {
        { Read-RawSector -Path $script:Image -SectorSize 520 } | Should -Throw -ExpectedMessage '*multiple of 512*'
    }
}

Describe 'Save-SectorBackup' {
    It 'writes a verified backup and never overwrites an existing one' {
        $dir = Join-Path -Path $TestDrive -ChildPath 'backups'
        $first = Save-SectorBackup -Sector $script:Affected -DiskNumber 3 -Directory $dir
        $second = Save-SectorBackup -Sector $script:Clean -DiskNumber 3 -Directory $dir
        $first | Should -Not -Be $second
        Split-Path -Path $first -Leaf | Should -Match '^lba0_disk3_\d{8}-\d{6}(-\d+)?\.bin$'
        ConvertTo-HexString -Bytes ([IO.File]::ReadAllBytes($first)) | Should -Be (ConvertTo-HexString -Bytes $script:Affected)
        ConvertTo-HexString -Bytes ([IO.File]::ReadAllBytes($second)) | Should -Be (ConvertTo-HexString -Bytes $script:Clean)
    }
}

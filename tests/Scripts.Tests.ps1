#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
# End-to-end tests of the three scripts against small disk image files.
# Get-Disk, Get-Partition, Test-IsAdministrator and Get-PhysicalDrivePath are mocked,
# so no real disk is read or written and no elevation is needed.

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    $script:ScriptsDir = (Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..\scripts')).Path
    Import-Module -Name (Join-Path -Path $script:ScriptsDir -ChildPath 'ProtectiveMbr.psm1') -Force

    $script:DetectScript = Join-Path -Path $script:ScriptsDir -ChildPath 'Test-NtfsVbrInMbr.ps1'
    $script:RepairScript = Join-Path -Path $script:ScriptsDir -ChildPath 'Repair-ProtectiveMbr.ps1'
    $script:RestoreScript = Join-Path -Path $script:ScriptsDir -ChildPath 'Restore-Lba0.ps1'

    $script:Affected = Get-Fixture -Name 'affected-ntfs-vbr'
    $script:Clean = Get-Fixture -Name 'clean-protective-mbr'
    $script:Classic = Get-Fixture -Name 'classic-mbr'
    $script:Empty = Get-Fixture -Name 'empty'
    $script:Fat32 = Get-Fixture -Name 'fat32-superfloppy'

    # Protective MBR whose boot area holds ordinary x86 code, not a file-system boot record.
    $script:CodeInBootArea = Copy-ByteArray -Bytes $script:Clean
    [Array]::Copy([byte[]](0x33, 0xC0, 0x8E, 0xD0, 0xBC, 0x00, 0x7C), $script:CodeInBootArea, 7)

    # 4Kn LBA 0: affected first 512 bytes, marker bytes after them.
    $script:Affected4Kn = ConvertTo-PaddedSector -Sector $script:Affected -Size 4096
    for ($i = 512; $i -lt 4096; $i += 97) { $script:Affected4Kn[$i] = 0xA5 }

    $script:DiskDefinition = @(
        @{ Number = 0; FriendlyName = 'Helper SSD'; PartitionStyle = 'GPT'; Lba0 = $script:Clean }
        @{ Number = 1; FriendlyName = 'Asgard AS1TS3-S7'; PartitionStyle = 'GPT'; Lba0 = $script:Affected }
        @{ Number = 2; FriendlyName = 'Old MBR HDD'; PartitionStyle = 'MBR'; Lba0 = $script:Classic; Lba1 = $script:Empty }
        @{ Number = 3; FriendlyName = 'USB stick'; PartitionStyle = 'RAW'; Lba0 = $script:Fat32; Lba1 = $script:Empty }
        @{ Number = 4; FriendlyName = '4Kn disk'; PartitionStyle = 'GPT'; Lba0 = $script:Affected4Kn; LogicalSectorSize = 4096 }
        @{ Number = 5; FriendlyName = 'Lies about GPT'; PartitionStyle = 'GPT'; Lba0 = $script:Classic }
        @{ Number = 6; FriendlyName = 'Zeroed disk'; PartitionStyle = 'GPT'; Lba0 = $script:Empty }
        @{ Number = 7; FriendlyName = 'No GPT header'; PartitionStyle = 'GPT'; Lba0 = $script:Affected; Lba1 = $script:Empty }
        @{ Number = 8; FriendlyName = 'Code in boot area'; PartitionStyle = 'GPT'; Lba0 = $script:CodeInBootArea }
        @{ Number = 9; FriendlyName = 'Card reader'; PartitionStyle = 'RAW'; Lba0 = $script:Empty; NoImage = $true }
    )

}

Describe 'Test-NtfsVbrInMbr.ps1' {
    BeforeAll {
        $script:FakeDisks = @(Initialize-FakeDiskSet -Definition $script:DiskDefinition)
        Mock Test-IsAdministrator { $true }
        Mock Get-PhysicalDrivePath { Get-DiskImagePath -Number $DiskNumber }
        Mock Get-Disk { Get-FakeDisk -Number $Number }
        Mock Out-Host { }
        $script:Hashes = @{}
        foreach ($d in $script:FakeDisks) {
            $p = Get-DiskImagePath -Number $d.Number
            if (Test-Path -LiteralPath $p) { $script:Hashes[$p] = Get-FileHashString -Path $p }
        }
        $script:Result = @(& $script:DetectScript -PassThru 6>$null)
    }

    It 'returns one row per disk' {
        $script:Result.Count | Should -Be $script:FakeDisks.Count
    }

    It 'flags exactly the affected GPT disks (512-byte and 4Kn)' {
        @($script:Result | Where-Object { $_.Verdict -eq 'AFFECTED' } | ForEach-Object { $_.Disk }) | Should -Be @(1, 4, 7)
    }

    It 'describes the affected disk from the real case' {
        $row = $script:Result | Where-Object { $_.Disk -eq 1 }
        $row.Model | Should -Be 'Asgard AS1TS3-S7'
        $row.Style | Should -Be 'GPT'
        $row.ProtectiveMBR | Should -Be 'yes'
        $row.BootRecordAtLBA0 | Should -Be 'NTFS'
        $row.Analysis.ClaimedPartitionStartLba | Should -Be 444416
    }

    It 'reports <Model> as <Verdict>' -ForEach @(
        @{ Disk = 0; Model = 'a healthy GPT disk'; Verdict = 'OK'; Protective = 'yes'; BootRecord = 'no' }
        @{ Disk = 2; Model = 'an MBR disk'; Verdict = 'OK'; Protective = 'no'; BootRecord = 'no' }
        @{ Disk = 3; Model = 'a FAT32 superfloppy'; Verdict = 'OK'; Protective = 'no'; BootRecord = 'FAT32' }
        @{ Disk = 8; Model = 'boot code in a protective MBR'; Verdict = 'OK'; Protective = 'yes'; BootRecord = 'no' }
    ) {
        $row = $script:Result | Where-Object { $_.Disk -eq $Disk }
        $row.Verdict | Should -Be $Verdict
        $row.ProtectiveMBR | Should -Be $Protective
        $row.BootRecordAtLBA0 | Should -Be $BootRecord
    }

    It 'reports READ ERROR for a disk whose sector 0 cannot be read' {
        $row = $script:Result | Where-Object { $_.Disk -eq 9 }
        $row.Verdict | Should -Be 'READ ERROR'
        $row.Note | Should -Not -BeNullOrEmpty
    }

    It 'never writes to a disk' {
        foreach ($p in $script:Hashes.Keys) {
            Get-FileHashString -Path $p | Should -Be $script:Hashes[$p]
        }
    }

    It 'checks only the requested disks' {
        $r = @(& $script:DetectScript -DiskNumber 1, 2 -PassThru 6>$null)
        $r.Count | Should -Be 2
        $r[0].Verdict | Should -Be 'AFFECTED'
        $r[1].Verdict | Should -Be 'OK'
    }

    It 'refuses to run without elevation' {
        Mock Test-IsAdministrator { $false }
        { & $script:DetectScript 6>$null } | Should -Throw -ExpectedMessage '*Administrator*'
    }
}

Describe 'Repair-ProtectiveMbr.ps1' {
    BeforeEach {
        $script:FakeDisks = @(Initialize-FakeDiskSet -Definition $script:DiskDefinition)
        $script:BackupDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        Mock Test-IsAdministrator { $true }
        Mock Get-PhysicalDrivePath { Get-DiskImagePath -Number $DiskNumber }
        Mock Get-Disk { Get-FakeDisk -Number $Number }
        Mock Get-Partition {
            if ($DiskNumber -contains 1) {
                [pscustomobject]@{ PartitionNumber = 3; DriveLetter = [char]'D'; Offset = [uint64]444416 * 512 }
            }
        }
    }

    It 'repairs the affected disk: bytes 0-445 zeroed, everything else unchanged' {
        $image = Get-DiskImagePath -Number 1
        & $script:RepairScript -DiskNumber 1 -BackupDirectory $script:BackupDir -Confirm:$false 6>$null

        ConvertTo-HexString -Bytes (Get-ImageSector -Path $image) | Should -Be (ConvertTo-HexString -Bytes $script:Clean)
        Test-GptHeaderSignature -Sector (Get-ImageSector -Path $image -Lba 1) | Should -BeTrue
    }

    It 'backs up the original sector before writing' {
        & $script:RepairScript -DiskNumber 1 -BackupDirectory $script:BackupDir -Confirm:$false 6>$null

        $backups = @(Get-BackupFile -Directory $script:BackupDir)
        $backups.Count | Should -Be 1
        $backups[0].Name | Should -Match '^lba0_disk1_\d{8}-\d{6}\.bin$'
        ConvertTo-HexString -Bytes ([IO.File]::ReadAllBytes($backups[0].FullName)) | Should -Be (ConvertTo-HexString -Bytes $script:Affected)
    }

    It 'prints the partition the copied boot sector belongs to' {
        $output = & $script:RepairScript -DiskNumber 1 -BackupDirectory $script:BackupDir -Confirm:$false 6>&1
        ($output | Out-String) | Should -BeLike '*matches partition 3 (D:)*'
    }

    It 'writes nothing with -WhatIf' {
        $image = Get-DiskImagePath -Number 1
        $before = Get-FileHashString -Path $image
        & $script:RepairScript -DiskNumber 1 -BackupDirectory $script:BackupDir -WhatIf 6>$null

        Get-FileHashString -Path $image | Should -Be $before
        @(Get-BackupFile -Directory $script:BackupDir).Count | Should -Be 0
    }

    It 'repairs a 4Kn disk and keeps bytes 512-4095 of LBA 0' {
        $image = Get-DiskImagePath -Number 4
        & $script:RepairScript -DiskNumber 4 -BackupDirectory $script:BackupDir -Confirm:$false 6>$null

        $after = Get-ImageSector -Path $image -SectorSize 4096
        Test-ByteArrayEqual -ReferenceBytes $script:Clean -DifferenceBytes $after -Offset 0 -Count 512 | Should -BeTrue
        Test-ByteArrayEqual -ReferenceBytes $script:Affected4Kn -DifferenceBytes $after -Offset 446 -Count (4096 - 446) | Should -BeTrue
        $backups = @(Get-BackupFile -Directory $script:BackupDir)
        $backups[0].Length | Should -Be 4096
    }

    It 'refuses <Case> and writes nothing' -ForEach @(
        @{ Case = 'an MBR disk with regular partitions'; Disk = 2; Message = '*not GPT*' }
        @{ Case = 'a disk Windows calls GPT whose sector 0 is a classic MBR'; Disk = 5; Message = '*No partition record of type 0xEE*' }
        @{ Case = 'an all-zero sector 0'; Disk = 6; Message = '*55 AA*' }
        @{ Case = 'a disk without a GPT header at LBA 1'; Disk = 7; Message = '*EFI PART*' }
    ) {
        $image = Get-DiskImagePath -Number $Disk
        $before = Get-FileHashString -Path $image

        { & $script:RepairScript -DiskNumber $Disk -BackupDirectory $script:BackupDir -Confirm:$false 6>$null } |
            Should -Throw -ExpectedMessage $Message

        Get-FileHashString -Path $image | Should -Be $before
        @(Get-BackupFile -Directory $script:BackupDir).Count | Should -Be 0
    }

    It 'does nothing on a healthy GPT disk' {
        $image = Get-DiskImagePath -Number 0
        $before = Get-FileHashString -Path $image
        & $script:RepairScript -DiskNumber 0 -BackupDirectory $script:BackupDir -Confirm:$false 6>$null

        Get-FileHashString -Path $image | Should -Be $before
        @(Get-BackupFile -Directory $script:BackupDir).Count | Should -Be 0
    }

    It 'leaves ordinary boot code alone without -Force' {
        $image = Get-DiskImagePath -Number 8
        $before = Get-FileHashString -Path $image
        & $script:RepairScript -DiskNumber 8 -BackupDirectory $script:BackupDir -Confirm:$false 6>$null

        Get-FileHashString -Path $image | Should -Be $before
    }

    It 'zeroes ordinary boot code with -Force (after a backup)' {
        $image = Get-DiskImagePath -Number 8
        & $script:RepairScript -DiskNumber 8 -BackupDirectory $script:BackupDir -Force -Confirm:$false 6>$null

        ConvertTo-HexString -Bytes (Get-ImageSector -Path $image) | Should -Be (ConvertTo-HexString -Bytes $script:Clean)
        @(Get-BackupFile -Directory $script:BackupDir).Count | Should -Be 1
    }

    It 'still refuses an MBR disk with -Force' {
        { & $script:RepairScript -DiskNumber 2 -BackupDirectory $script:BackupDir -Force -Confirm:$false 6>$null } |
            Should -Throw -ExpectedMessage '*not GPT*'
    }

    It 'refuses to run without elevation' {
        Mock Test-IsAdministrator { $false }
        { & $script:RepairScript -DiskNumber 1 -Confirm:$false 6>$null } | Should -Throw -ExpectedMessage '*Administrator*'
    }

    It 'fails clearly for a disk number that does not exist' {
        { & $script:RepairScript -DiskNumber 42 -Confirm:$false 6>$null } | Should -Throw -ExpectedMessage '*Disk 42 was not found*'
    }
}

Describe 'Restore-Lba0.ps1' {
    BeforeEach {
        $script:FakeDisks = @(Initialize-FakeDiskSet -Definition $script:DiskDefinition)
        $script:BackupDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        Mock Test-IsAdministrator { $true }
        Mock Get-PhysicalDrivePath { Get-DiskImagePath -Number $DiskNumber }
        Mock Get-Disk { Get-FakeDisk -Number $Number }
        Mock Get-Partition { }
        $null = New-Item -ItemType Directory -Path $script:BackupDir
    }

    It 'undoes a repair exactly and keeps a copy of the sector it overwrote' {
        $image = Get-DiskImagePath -Number 1
        & $script:RepairScript -DiskNumber 1 -BackupDirectory $script:BackupDir -Confirm:$false 6>$null
        $backup = @(Get-BackupFile -Directory $script:BackupDir)[0].FullName

        & $script:RestoreScript -DiskNumber 1 -BackupFile $backup -BackupDirectory $script:BackupDir -Confirm:$false 6>$null

        ConvertTo-HexString -Bytes (Get-ImageSector -Path $image) | Should -Be (ConvertTo-HexString -Bytes $script:Affected)
        $safety = @(Get-ChildItem -LiteralPath $script:BackupDir -Filter '*_before-restore*.bin')
        $safety.Count | Should -Be 1
        ConvertTo-HexString -Bytes ([IO.File]::ReadAllBytes($safety[0].FullName)) | Should -Be (ConvertTo-HexString -Bytes $script:Clean)
    }

    It 'writes nothing with -WhatIf' {
        $image = Get-DiskImagePath -Number 0
        $backup = Join-Path -Path $script:BackupDir -ChildPath 'affected.bin'
        [IO.File]::WriteAllBytes($backup, $script:Affected)
        $before = Get-FileHashString -Path $image

        & $script:RestoreScript -DiskNumber 0 -BackupFile $backup -BackupDirectory $script:BackupDir -WhatIf 6>$null

        Get-FileHashString -Path $image | Should -Be $before
    }

    It 'refuses <Case> and writes nothing' -ForEach @(
        @{ Case = 'a backup of the wrong size'; Disk = 0; Content = 'Padded4096'; Message = '*4096 bytes*512 bytes*' }
        @{ Case = 'a backup that is not a protective MBR'; Disk = 0; Content = 'Classic'; Message = '*not a GPT protective MBR*' }
        @{ Case = 'a backup taken from another disk'; Disk = 0; Content = 'OtherDisk'; Message = '*belongs to another disk*' }
        @{ Case = 'restoring onto an MBR disk'; Disk = 2; Content = 'Affected'; Message = '*not GPT*' }
    ) {
        $bytes = switch ($Content) {
            'Padded4096' { ConvertTo-PaddedSector -Sector $script:Clean -Size 4096 }
            'Classic' { $script:Classic }
            'Affected' { $script:Affected }
            'OtherDisk' {
                $b = Copy-ByteArray -Bytes $script:Affected
                $b[0x1BE + 15] = 0x00
                $b
            }
        }
        $backup = Join-Path -Path $script:BackupDir -ChildPath 'backup.bin'
        [IO.File]::WriteAllBytes($backup, [byte[]]$bytes)
        $image = Get-DiskImagePath -Number $Disk
        $before = Get-FileHashString -Path $image

        { & $script:RestoreScript -DiskNumber $Disk -BackupFile $backup -BackupDirectory $script:BackupDir -Confirm:$false 6>$null } |
            Should -Throw -ExpectedMessage $Message

        Get-FileHashString -Path $image | Should -Be $before
    }

    It 'restores a backup from another disk with -Force' {
        $b = Copy-ByteArray -Bytes $script:Affected
        $b[0x1BE + 15] = 0x00
        $backup = Join-Path -Path $script:BackupDir -ChildPath 'other.bin'
        [IO.File]::WriteAllBytes($backup, $b)

        & $script:RestoreScript -DiskNumber 0 -BackupFile $backup -BackupDirectory $script:BackupDir -Force -Confirm:$false 6>$null

        ConvertTo-HexString -Bytes (Get-ImageSector -Path (Get-DiskImagePath -Number 0)) | Should -Be (ConvertTo-HexString -Bytes $b)
    }

    It 'does nothing when sector 0 already matches the backup' {
        $backup = Join-Path -Path $script:BackupDir -ChildPath 'same.bin'
        [IO.File]::WriteAllBytes($backup, $script:Clean)
        $image = Get-DiskImagePath -Number 0
        $before = Get-FileHashString -Path $image

        & $script:RestoreScript -DiskNumber 0 -BackupFile $backup -BackupDirectory $script:BackupDir -Confirm:$false 6>$null

        Get-FileHashString -Path $image | Should -Be $before
        @(Get-ChildItem -LiteralPath $script:BackupDir -Filter '*_before-restore*.bin').Count | Should -Be 0
    }

    It 'fails clearly for a missing backup file' {
        { & $script:RestoreScript -DiskNumber 0 -BackupFile (Join-Path -Path $TestDrive -ChildPath 'nope.bin') -Confirm:$false 6>$null } |
            Should -Throw -ExpectedMessage '*Backup file not found*'
    }
}

Describe 'Comment-based help of <Name>' -ForEach @(
    @{ Name = 'Test-NtfsVbrInMbr.ps1' }
    @{ Name = 'Repair-ProtectiveMbr.ps1' }
    @{ Name = 'Restore-Lba0.ps1' }
) {
    BeforeAll {
        $script:Help = Get-Help -Name (Join-Path -Path $script:ScriptsDir -ChildPath $Name) -Full
    }

    It 'is parsed by Get-Help (a synopsis, not the generated syntax line)' {
        $script:Help.Synopsis | Should -Not -BeLike "$Name*"
        $script:Help.Synopsis | Should -Not -BeNullOrEmpty
    }

    It 'has a description, at least one example and the repository link' {
        @($script:Help.description).Count | Should -BeGreaterThan 0
        @($script:Help.examples.example).Count | Should -BeGreaterThan 0
        ($script:Help.relatedLinks | Out-String) | Should -Match 'github\.com/int3re/fix-uefi-boot-ntfs-in-mbr'
    }
}
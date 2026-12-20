#Requires -Version 7.4
# Newsletter side of the settings: translated category labels (lib/Mosaic.I18n.ps1) and newsletters
# archived without e-mail settings (lib/Mosaic.Mail.ps1).

BeforeDiscovery {
    $hasMsmtp = [bool](Get-Command msmtp -ErrorAction SilentlyContinue)
}

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
}

Describe 'Get-CategoryMeta: category labels' {
    BeforeAll {
        . "$script:repo/lib/Mosaic.I18n.ps1"
        $feeds = Join-Path $TestDrive 'feeds.json'
        @{ categories = @(
            @{ name = 'Science'; labels = @{ fr = 'Sciences'; de = ' ' }; emoji = '🔬'; feeds = @() },
            @{ name = 'Tech'; feeds = @() }
        ) } | ConvertTo-Json -Depth 5 | Set-Content $feeds -Encoding UTF8
        Import-CategoryMeta -FeedsFile $feeds
    }
    AfterAll {
        Import-MosaicString -BaseDir $script:repo -Lang 'en'
    }

    It 'French newsletter: the translated name' {
        Import-MosaicString -BaseDir $script:repo -Lang 'fr'
        (Get-CategoryMeta 'Science').Label | Should-BeString 'Sciences'
    }

    It 'no translation: the name itself' {
        Import-MosaicString -BaseDir $script:repo -Lang 'fr'
        (Get-CategoryMeta 'Tech').Label | Should-BeString 'Tech'
    }

    It 'ignores a blank translation' {
        Import-MosaicString -BaseDir $script:repo -Lang 'de'
        (Get-CategoryMeta 'Science').Label | Should-BeString 'Science'
    }

    It 'English newsletter: the name' {
        Import-MosaicString -BaseDir $script:repo -Lang 'en'
        (Get-CategoryMeta 'Science').Label | Should-BeString 'Science'
    }

    It 'gives every example category a French name' {
        $example = Get-Content "$script:repo/feeds.example.json" -Raw | ConvertFrom-Json
        @($example.categories | Where-Object { -not $_.labels.fr }).Count | Should-Be 0
    }
}

Describe 'Mosaic.Mail: no e-mail settings, archived only' {
    BeforeAll {
        . "$script:repo/lib/Mosaic.Mail.ps1"
    }

    It 'SMTP_HOST set: e-mail configured' {
        Test-MailConfigured -Config @{ SMTP_HOST = 'smtp.example.com' } | Should-BeTruthy
    }

    It 'nothing set and no msmtp: not configured' -Skip:$hasMsmtp -Because 'msmtp is installed here, so its default account counts as configured' {
        Test-MailConfigured -Config @{} | Should-BeFalsy
    }

    It 'keeps one delivery status per day in delivery.json, updated' {
        $dir = Join-Path $TestDrive 'archive'
        Save-DeliveryStatus -ArchiveDir $dir -Key '2026-12-01' -Status 'sent'
        Save-DeliveryStatus -ArchiveDir $dir -Key '2026-12-02' -Status 'archived'
        Save-DeliveryStatus -ArchiveDir $dir -Key '2026-12-01' -Status 'failed'
        $dj = Get-Content "$dir/delivery.json" -Raw | ConvertFrom-Json
        $dj.'2026-12-01' | Should-BeString 'failed'
        $dj.'2026-12-02' | Should-BeString 'archived'
    }
}

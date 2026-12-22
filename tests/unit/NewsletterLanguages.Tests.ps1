#Requires -Version 7.4
# Newsletter strings shipped for more languages (issue #2): each file translates every text the reader
# sees, keeps the placeholders of the English file, and leaves the LLM instructions in English (these
# languages use the English prompts, which ask for the summaries "in <English language name>").

BeforeDiscovery {
    $languages = @(
        @{ Code = 'de'; Culture = 'de-DE'; Name = 'German' }
        @{ Code = 'es'; Culture = 'es-ES'; Name = 'Spanish' }
        @{ Code = 'it'; Culture = 'it-IT'; Name = 'Italian' }
        @{ Code = 'pt'; Culture = 'pt-PT'; Name = 'Portuguese' }
        @{ Code = 'ru'; Culture = 'ru-RU'; Name = 'Russian' }
        @{ Code = 'zh'; Culture = 'zh-CN'; Name = 'Chinese' }
    )
}

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/lib/Mosaic.I18n.ps1"
    function Read-Json([string]$Code) { Get-Content "$script:repo/i18n/newsletter.$Code.json" -Raw | ConvertFrom-Json -AsHashtable }
    function Get-Placeholder([string]$Text) { @([regex]::Matches($Text, '\{\d+\}').Value | Sort-Object -Unique) }
    $script:en = Read-Json 'en'
    # Keys the reader sees: everything but the LLM instructions, the file comment and the administrator e-mails
    # (alert.* and report.*, issues #28 and #29: in the language of the interface, English or French, never sent to a reader)
    $script:visibleKeys = @($script:en.Keys | Where-Object { -not $_.StartsWith('_') -and -not $_.StartsWith('llm.') -and
                                                            -not $_.StartsWith('alert.') -and -not $_.StartsWith('report.') })
}

Describe 'Newsletter strings in <Name> (<Code>), issue #2' -ForEach $languages {
    BeforeAll {
        $script:file = "$script:repo/i18n/newsletter.$Code.json"
        $script:tr = if (Test-Path $script:file) { Read-Json $Code } else { @{} }
    }

    It 'exists' {
        Test-Path $script:file | Should-BeTrue
    }

    It 'sets its culture and HTML language' {
        $script:tr['culture'] | Should-BeString $Culture -CaseSensitive
        $script:tr['html_lang'] | Should-BeString $Code -CaseSensitive
    }

    It 'translates every text the reader sees' {
        @($script:visibleKeys | Where-Object { -not $script:tr.ContainsKey($_) }) | Should-BeCollection @()
    }

    It 'has no key the English file does not know (typo)' {
        @($script:tr.Keys | Where-Object { -not $_.StartsWith('_') -and -not $script:en.ContainsKey($_) }) | Should-BeCollection @()
    }

    It 'keeps the placeholders of each English text' {
        $bad = foreach ($k in $script:tr.Keys | Where-Object { -not $_.StartsWith('_') }) {
            if ($script:en.ContainsKey($k) -and ((Get-Placeholder $script:en[$k]) -join ',') -ne ((Get-Placeholder $script:tr[$k]) -join ',')) { $k }
        }
        @($bad) | Should-BeCollection @()
    }

    It 'leaves the LLM instructions to the English file, except the language name in English' {
        @($script:tr.Keys | Where-Object { $_.StartsWith('llm.') }) | Should-BeCollection @('llm.language_name')
        $script:tr['llm.language_name'] | Should-BeString $Name -CaseSensitive
    }

    It 'has date formats that work in its culture' {
        $culture = [System.Globalization.CultureInfo]::new($Culture)
        $day = [datetime]::new(2026, 12, 19)
        foreach ($k in 'date.long', 'date.short', 'date.day_month') {
            $day.ToString($script:tr[$k], $culture) | Should-MatchString '19'
        }
        $day.ToString($script:tr['date.long'], $culture) | Should-MatchString ([regex]::Escape($culture.DateTimeFormat.GetDayName([DayOfWeek]::Saturday)))
    }

    Context 'loaded by the generator' {
        BeforeAll { Import-MosaicString -BaseDir $script:repo -Lang $Code }

        It 'uses the translated headings' {
            Tr 'highlights.title' | Should-BeString $script:tr['highlights.title'] -CaseSensitive
            Tr 'highlights.title' | Should-NotBe $script:en['highlights.title']
        }

        It 'asks the LLM to write in the language, named in English' {
            Get-LanguageName $Code | Should-BeString $Name -CaseSensitive
        }

        It 'formats the dates in the culture of the file' {
            $script:Culture.Name | Should-BeString $Culture -CaseSensitive
        }
    }
}

Describe 'Languages offered by the interface (issue #2)' {
    It 'offers every language that has a strings file, Chinese included' {
        $config = Get-Content "$script:repo/ui/config.py" -Raw
        foreach ($f in Get-ChildItem "$script:repo/i18n" -Filter 'newsletter.*.json') {
            $code = $f.Name -replace '^newsletter\.(.+)\.json$', '$1'
            $config | Should-MatchString "`"$code`":"
        }
    }
}

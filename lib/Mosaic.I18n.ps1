# Mosaic — localisation helpers shared by Invoke-NewsletterGeneration.ps1 and Invoke-DigestGeneration.ps1.
# Dot-source this file: the functions set variables in the caller's script scope.
#
#   Import-MosaicString -BaseDir <root> -Lang <code>   loads i18n/newsletter.<code>.json over newsletter.en.json
#   Tr '<key>' [args...]                                 returns the localized string, formatted with -f
#   Get-LanguageName <code>                              language name to inject in prompts ({{LANGUAGE}})
#   Get-PromptPath -BaseDir <root> -Lang <code> -Name    prompts/<code>/<name>, falling back to prompts/en/<name>
#   Import-CategoryMeta -FeedsFile <path>                emoji and colour of each category, read from feeds.json
#   Get-CategoryMeta '<category>'                        @{ Emoji; Color; Label } with stable defaults
#                                                        (Label = name in the newsletter language, from "labels")

$script:Strings     = @{}
$script:StringsLang = 'en'
$script:NewsletterLang = 'en'   # language asked for (may have no strings file): used for the category labels
$script:Culture     = [System.Globalization.CultureInfo]::new('en-US')

function Read-StringFile([string]$Path) {
    $table = @{}
    if (-not (Test-Path $Path)) { return $table }
    $json = Get-Content $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($p in $json.PSObject.Properties) {
        if ($p.Name.StartsWith('_')) { continue }
        $table[$p.Name] = [string]$p.Value
    }
    return $table
}

function Import-MosaicString {
    param([string]$BaseDir, [string]$Lang = 'en')
    $dir     = Join-Path $BaseDir 'i18n'
    $strings = Read-StringFile (Join-Path $dir 'newsletter.en.json')
    $loaded  = 'en'
    $code    = if ($Lang) { $Lang.ToLowerInvariant() } else { 'en' }
    $script:NewsletterLang = $code
    if ($code -ne 'en') {
        $overlay = Read-StringFile (Join-Path $dir "newsletter.$code.json")
        if ($overlay.Count -gt 0) {
            foreach ($k in $overlay.Keys) { $strings[$k] = $overlay[$k] }
            $loaded = $code
        }
        elseif ($code -match '^[a-z]{2,3}$') {
            # No strings file: English texts, but the summaries are written in $code
            $strings['html_lang'] = $code
        }
    }
    $script:Strings     = $strings
    $script:StringsLang = $loaded
    $cultureName = if ($strings['culture']) { $strings['culture'] } else { 'en-US' }
    try   { $script:Culture = [System.Globalization.CultureInfo]::new($cultureName) }
    catch { $script:Culture = [System.Globalization.CultureInfo]::InvariantCulture }
}

# Text of a key in the loaded strings, with its .NET {0} placeholders filled. Called through its short alias
# Tr everywhere a visible text is built: Tr 'footer.mock', Tr 'subject.weekly' $week $from $to.
function Get-LocalizedString {
    param(
        [Parameter(Mandatory, Position = 0)][string]$Key,
        [Parameter(ValueFromRemainingArguments)][object[]]$Values
    )
    $s = $script:Strings[$Key]
    if ($null -eq $s) { return $Key }
    if ($Values -and $Values.Count -gt 0) { return ($s -f [object[]]$Values) }
    return $s
}
Set-Alias -Name Tr -Value Get-LocalizedString

# Name of the language as written in the prompts. Languages with a strings file use their own
# llm.language_name (e.g. "français"); the others use their English name (e.g. "Russian").
function Get-LanguageName([string]$Code) {
    $c = if ($Code) { $Code.ToLowerInvariant() } else { 'en' }
    if ($c -eq $script:StringsLang -and $script:Strings['llm.language_name']) { return $script:Strings['llm.language_name'] }
    try { return [System.Globalization.CultureInfo]::GetCultureInfo($c).EnglishName } catch { return $c }
}

function Get-PromptPath {
    param([string]$BaseDir, [string]$Lang, [string]$Name)
    $c = if ($Lang) { $Lang.ToLowerInvariant() } else { 'en' }
    $p = Join-Path $BaseDir "prompts/$c/$Name"
    if (Test-Path $p) { return $p }
    return (Join-Path $BaseDir "prompts/en/$Name")
}

$script:CategoryMeta = @{}
$script:CategoryPalette = @('#00897b', '#cc6600', '#6a1b9a', '#1565c0', '#c62828', '#2e7d32', '#ad1457', '#37474f', '#e65100', '#00838f', '#5d4037', '#558b2f')

function Import-CategoryMeta([string]$FeedsFile) {
    $script:CategoryMeta = @{}
    if (-not $FeedsFile -or -not (Test-Path $FeedsFile)) { return }
    try {
        $json = Get-Content $FeedsFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($c in @($json.categories)) {
            $script:CategoryMeta[[string]$c.name] = @{
                Emoji = if ($c.PSObject.Properties['emoji'] -and $c.emoji) { [string]$c.emoji } else { '' }
                Color = if ($c.PSObject.Properties['color'] -and $c.color) { [string]$c.color } else { '' }
                # Optional translations of the name: "labels": { "fr": "Sciences", "de": "Wissenschaft" }
                Labels = $(
                    $l = @{}
                    if ($c.PSObject.Properties['labels'] -and $c.labels) {
                        foreach ($p in $c.labels.PSObject.Properties) { if ("$($p.Value)".Trim()) { $l[$p.Name.ToLowerInvariant()] = "$($p.Value)".Trim() } }
                    }
                    $l
                )
            }
        }
    } catch { }
}

# Emoji, colour and displayed name of a category: the values set in feeds.json, otherwise 📌 and a
# colour picked from the palette by a stable hash of the name (same category, same colour, on every run).
# Label: the translation of the newsletter language ("labels" in feeds.json), otherwise the name itself.
function Get-CategoryMeta([string]$Name) {
    $m = $script:CategoryMeta[$Name]
    $emoji = if ($m -and $m.Emoji) { $m.Emoji } else { '📌' }
    $color = if ($m -and $m.Color) { $m.Color } else {
        $sum = 0; foreach ($ch in [char[]]"$Name") { $sum += [int]$ch }
        $script:CategoryPalette[$sum % $script:CategoryPalette.Count]
    }
    $label = if ($m -and $m.Labels -and $m.Labels[$script:NewsletterLang]) { $m.Labels[$script:NewsletterLang] } else { $Name }
    return @{ Emoji = $emoji; Color = $color; Label = $label }
}

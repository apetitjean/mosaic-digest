#Requires -Version 7.4
# Markdown archive of the newsletter (Save-MarkdownArchive, invariant 3), without network (issue #24).

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/lib/Mosaic.I18n.ps1"
    . "$script:repo/lib/Mosaic.Render.ps1"
    Import-MosaicString -BaseDir $script:repo -Lang 'en'
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = '') }
    $script:ScriptVersion = 'test'

    function Save-TestArchive([string]$Html) {
        $script:ArchiveBase = Join-Path $TestDrive "archives-$(Get-Random)"
        $script:CurrentUserFolder = 'alice'
        Save-MarkdownArchive -HtmlContent $Html -TimingStr 'timing' -Profile ([pscustomobject]@{ name = 'Alice' })
        Get-Content (Get-ChildItem "$script:ArchiveBase/alice/*.md").FullName -Raw
    }
}

Describe 'Save-MarkdownArchive (issue #24)' {
    BeforeAll {
        $script:html = @'
<html><head><title>x</title></head><body>
<h2>AI</h2>
<div class="nl-article">
  <a class="nl-link" href="https://news.example/a" style="color:#1a73e8;">Open model beats benchmark</a>
  <span class="nl-meta">AI Daily · 15 Dec</span>
  <p class="nl-text" style="margin:6px 0 0;">Summary of the article,
over two lines.</p>
</div>
<p><a href="https://news.example/b">Plain link</a></p>
</body></html>
'@
        $script:md = Save-TestArchive $script:html
    }

    It 'leaves out the mark of the videos (issue #61)' {
        $md = Save-TestArchive '<html><body><img class="nl-yt-mark" src="data:image/png;base64,iVBORw0KGgo=" alt="YouTube"><a href="https://www.youtube.com/watch?v=x">Video</a></body></html>'
        $md | Should-MatchString '(?m)^\[Video\]\(https://www\.youtube\.com/watch\?v=x\)'
        $md | Should-NotMatchString 'iVBOR|base64|<img'
    }

    It 'keeps the summary of each article' {
        $script:md | Should-MatchString 'Summary of the article,\s+over two lines\.'
    }

    It 'keeps a link whose href is not the first attribute' {
        $script:md | Should-MatchString '\[Open model beats benchmark\]\(https://news\.example/a\)'
    }

    It 'still keeps a link whose href comes first' {
        $script:md | Should-MatchString '\[Plain link\]\(https://news\.example/b\)'
    }

    It 'keeps the headings' {
        $script:md | Should-MatchString '(?m)^## AI$'
    }

    It 'starts every line at the left margin (4 spaces would make a code block)' {
        $md = Save-TestArchive "<body>`n    <div>`n      <h2>AI</h2>`n      <ul>`n        <li>One</li>`n      </ul>`n      <p>Text</p>`n    </div>`n</body>"
        $md | Should-MatchString '(?m)^## AI$'
        $md | Should-MatchString '(?m)^- One$'
        $md | Should-MatchString '(?m)^Text$'
    }

    It 'leaves no HTML tag' {
        $script:md | Should-NotMatchString '<[a-z/][^>]*>'
    }
}

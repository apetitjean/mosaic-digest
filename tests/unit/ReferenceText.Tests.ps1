#Requires -Version 7.4
# The reference fixtures are generated relative to the current day. Their volatile date fields must be normalized.

BeforeAll {
    . "$PSScriptRoot/../helpers/ReferenceNewsletter.ps1"
}

Describe 'ConvertTo-ReferenceText' {
    It 'normalizes numeric source dates without changing the rest of the prompt' {
        $input = "  SOURCE: AI Daily | DATE: 12/22`n  CONTEXT: Keep 12/22 in this sentence."
        $actual = ConvertTo-ReferenceText $input
        $actual | Should-BeString "  SOURCE: AI Daily | DATE: <SHORTDATE>`n  CONTEXT: Keep 12/22 in this sentence."
    }

    It 'normalizes English numeric source dates and optional years' {
        $actual = ConvertTo-ReferenceText 'SOURCE: Model Lab | DATE: 12/22/2026'
        $actual | Should-BeString 'SOURCE: Model Lab | DATE: <SHORTDATE>'
    }
}
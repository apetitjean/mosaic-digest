#Requires -Version 7.4
# Issue #20: the description of a YouTube video is read (media:group/media:description) and cleaned before it is
# given to the model: links, promotion, keywords and time codes are left out, the first meaningful text is kept.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $repo = Get-RepoRoot
    . "$repo/lib/Mosaic.Mail.ps1"
    . "$repo/lib/Mosaic.Render.ps1"
    . "$repo/lib/Mosaic.YouTube.ps1"
    . "$repo/lib/Mosaic.Feeds.ps1"
    function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$UserName = '') }
}

Describe 'ConvertTo-VideoExcerpt (issue #20)' {
    It 'gives "" for <Name>' -ForEach @(
        @{ Name = 'no description'; Text = '' }
        @{ Name = 'keywords only'; Text = '#ai #agent #innovation #tech' }
        @{ Name = 'a copy of the title, with keywords'; Text = "Is the new sensor worth it?`n#sensor #test" }
        @{ Name = 'links and promotion only'; Text = "🔗 Links:`nShop: https://shop.example/x`nSubscribe to the channel!`n=========`nInstagram: https://social.example/me" }
    ) {
        ConvertTo-VideoExcerpt -Description $Text -Title 'Is the new sensor worth it?' | Should-BeString ''
    }

    It 'keeps the text and leaves out links, keywords, separators and emojis' {
        $text = "🚀 The probe reached Mercury after eight years.`n`n---------`n#space #mercury`nMore info: https://example.org/probe`nIts first pictures arrive in January."
        ConvertTo-VideoExcerpt -Description $text -Title 'We are there' |
            Should-BeString 'The probe reached Mercury after eight years. Its first pictures arrive in January.'
    }

    It 'skips a sponsor at the start, up to the sentence that speaks of the title' {
        $text = "🎁 Recevez une prime de 500 € avec Banquo : https://banquo.example/x`n`nBanquo est une plateforme réglementée de prêts européens.`n`nVlad III régna trois fois sur la Valachie."
        ConvertTo-VideoExcerpt -Description $text -Title 'VLAD, prince de Valachie' | Should-BeString 'Vlad III régna trois fois sur la Valachie.'
    }

    It 'skips an advertisement worded like a subject, when its line holds a link' {
        $text = "Which bank should a company choose to grow its cash? https://bank.example/a`nThe complete programme to master the stock market! https://course.example/b`n`n00:00 Starting a company while employed`n03:10 The right legal status"
        ConvertTo-VideoExcerpt -Description $text -Title 'Starting a company: rich or poor?' |
            Should-BeString 'Starting a company while employed The right legal status'
    }

    It 'judges a long paragraph sentence by sentence, even with a link at its end' {
        $text = 'The probe reached Mercury after eight years and nine flybys of three planets. Its two orbiters separate in January to map the surface and the magnetic field. Subscribe: https://example.org/s'
        ConvertTo-VideoExcerpt -Description $text -Title 'We are there' |
            Should-BeString 'The probe reached Mercury after eight years and nine flybys of three planets. Its two orbiters separate in January to map the surface and the magnetic field.'
    }

    It 'without promotion at the start, keeps the first sentence even when it shares no word with the title' {
        ConvertTo-VideoExcerpt -Description "Une école a remplacé ses enseignants.`nLes profs ont disparu." -Title 'Plus de profs !' |
            Should-BeString 'Une école a remplacé ses enseignants. Les profs ont disparu.'
    }

    It 'does not take for promotion: <Text>' -ForEach @(
        @{ Text = "Comment choisir un contacteur et déclarer sa réduction d'impôt avant la fin de l'année." }
        @{ Text = 'Amazon et Facebook annoncent un partenariat dans le calcul quantique.' }
        @{ Text = 'La formation des étoiles expliquée avec les images du télescope.' }
        @{ Text = 'Learn how to download and follow a satellite with free software.' }
        @{ Text = 'On vérifie que le code Python fait vraiment ce que tu crois.' }
    ) {
        ConvertTo-VideoExcerpt -Description $Text -Title 'Une vidéo' | Should-BeString $Text
    }

    It 'leaves out promotion written without a link: <Text>' -ForEach @(
        @{ Text = '-20 % de réduction avec le code LAMPE20 sur tout le site' }
        @{ Text = "Abonnez-vous et activez la cloche pour ne rien manquer" }
        @{ Text = 'This video is sponsored by a virtual private network' }
        @{ Text = 'Join our community on the server and follow us everywhere' }
    ) {
        ConvertTo-VideoExcerpt -Description $Text -Title 'Une vidéo' | Should-BeString ''
    }

    It 'reads the chapters without their time codes' {
        ConvertTo-VideoExcerpt -Description "00:00 Choisir le statut juridique`n12:45 Du chiffre d'affaires au salaire" -Title 'Entreprendre' |
            Should-BeString "Choisir le statut juridique Du chiffre d'affaires au salaire"
    }
}

Describe 'Get-FeedItem: description of a video (issue #20)' {
    BeforeAll {
        $script:DescMaxLen = 60
        $script:feedXml = ''
        function Get-YoutubeFeedContent { [pscustomobject]@{ Content = $script:feedXml; Source = 'cache'; AgeHours = 1; Error = $null } }
        function Get-TestVideo([string]$Description) {
            $date = [datetime]::UtcNow.AddHours(-2).ToString('yyyy-MM-ddTHH:mm:ssZ')
            $script:feedXml = '<?xml version="1.0"?><feed xmlns:media="http://search.yahoo.com/mrss/" xmlns="http://www.w3.org/2005/Atom"><title>Channel</title>' +
                "<entry><title>A robot in the garden</title><link rel=`"alternate`" href=`"https://www.youtube.com/watch?v=abcdefghijk`"/><published>$date</published>" +
                "<media:group><media:title>A robot in the garden</media:title><media:description>$([System.Security.SecurityElement]::Escape($Description))</media:description></media:group></entry></feed>"
            @(Get-FeedItem -Url 'https://www.youtube.com/feeds/videos.xml?channel_id=UCx' -FeedName 'Channel' -HoursBack 24 -MaxItems 5 -FeedType YouTube)[0]
        }
    }

    It 'gives the cleaned description as context' {
        $video = Get-TestVideo "Buy it: https://shop.example/robot`nIt mows the lawn <b>alone</b> & at night."
        $video.IsVideo | Should-BeTrue
        $video.Summary | Should-BeString 'It mows the lawn alone & at night.'
    }

    It 'cuts it at DESC_MAX_LEN characters' {
        (Get-TestVideo ('It mows the lawn every night. ' * 10)).Summary.Length | Should-Be 61   # with the "…"
    }

    It 'stays empty without a useful description' {
        (Get-TestVideo '#robot #garden').Summary | Should-BeString ''
    }
}

#Requires -Version 7.4
# Small SMTP server for the tests (dot-sourced): the real sending code of lib/Mosaic.Mail.ps1 talks to it, on
# 127.0.0.1, without TLS or sign-in. One behaviour per connection, the last one repeated:
#   ok       accepts the message
#   busy     421 at the greeting (temporary failure)
#   drop     closes the connection without a word
#   reject   550 at RCPT TO (permanent failure)
#   badquit  accepts the message, then answers an error to QUIT

function Start-MockSmtpServer([string[]]$Behavior = @('ok')) {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $state = [hashtable]::Synchronized(@{ Connections = 0; Messages = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new()) })
    $ps = [powershell]::Create()
    $null = $ps.AddScript({
        param($Listener, $State, $Behavior)
        while ($true) {
            try { $client = $Listener.AcceptTcpClient() } catch { return }   # stopped
            $mode = $Behavior[[math]::Min($State.Connections, $Behavior.Count - 1)]
            $State.Connections++
            try {
                if ($mode -eq 'drop') { continue }
                $stream = $client.GetStream()
                $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::UTF8)
                $writer = [System.IO.StreamWriter]::new($stream, [System.Text.UTF8Encoding]::new($false))
                $writer.NewLine = "`r`n"; $writer.AutoFlush = $true
                if ($mode -eq 'busy') { $writer.WriteLine('421 try again later'); continue }
                $writer.WriteLine('220 test')
                while ($null -ne ($line = $reader.ReadLine())) {
                    if ($line -match '^RCPT' -and $mode -eq 'reject') { $writer.WriteLine('550 unknown user') }
                    elseif ($line -match '^DATA') {
                        $writer.WriteLine('354 go')
                        $text = [System.Text.StringBuilder]::new()
                        while ($null -ne ($l = $reader.ReadLine()) -and $l -ne '.') { $null = $text.AppendLine($l) }
                        $null = $State.Messages.Add($text.ToString())
                        $writer.WriteLine('250 queued')
                    }
                    elseif ($line -match '^QUIT') { $writer.WriteLine($(if ($mode -eq 'badquit') { '500 no' } else { '221 bye' })); break }
                    else { $writer.WriteLine('250 ok') }
                }
            } catch { } finally { $client.Dispose() }
        }
    }).AddArgument($listener).AddArgument($state).AddArgument($Behavior)
    $null = $ps.BeginInvoke()
    [pscustomobject]@{ Port = $listener.LocalEndpoint.Port; State = $state; Listener = $listener; Shell = $ps }
}

function Stop-MockSmtpServer($Server) {
    if (-not $Server) { return }
    $Server.Listener.Stop()
    $Server.Shell.Dispose()
}

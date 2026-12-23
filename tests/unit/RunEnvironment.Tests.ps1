#Requires -Version 7.4
# What a run record says of its environment: the model as installed and as loaded, its threads, its times and
# tokens call by call, the heat of the processor and the machine of the worker.

BeforeAll {
    . "$PSScriptRoot/../helpers/TestHelpers.ps1"
    $script:repo = Get-RepoRoot
    . "$script:repo/lib/Mosaic.Llm.ps1"
    . "$script:repo/lib/Mosaic.RunHistory.ps1"
    function Write-Log { param($Message, $Level = 'INFO', $UserName = '') }
}

Describe 'Calls and model of a pass' {
    BeforeAll {
        # A fake Ollama: the answer depends on the address
        function Invoke-RestMethod {
            param($Uri, $Method, $Body, $ContentType, $TimeoutSec)
            $script:asked.Add([string]$Uri)
            switch -Regex ($Uri) {
                '/api/ps$'   { return [pscustomobject]@{ models = @([pscustomobject]@{ name = 'm:latest'; model = 'm:latest'; size = 5.2e9; size_vram = 1.3e9; context_length = 48000 }) } }
                '/api/tags$' { return [pscustomobject]@{ models = @([pscustomobject]@{ name = 'm:latest'; size = 9.6e9; digest = '99c220358273aabbcc'; modified_at = '2026-07-01T10:00:00Z' }) } }
                '/api/show$' { return [pscustomobject]@{ parameters = "num_ctx    48000`nnum_thread    8"; details = [pscustomobject]@{ parent_model = 'base:4b'; family = 'f'; parameter_size = '8.0B'; quantization_level = 'Q4_K_M' } } }
                default      { return [pscustomobject]@{ response = '{}'; thinking = 'hmm'; prompt_eval_count = 1000; prompt_eval_duration = 5e9; eval_count = 300; eval_duration = 100e9; load_duration = 2e9 } }
            }
        }
    }
    BeforeEach {
        $script:asked = [System.Collections.Generic.List[string]]::new()
        $script:LlmCallLog.Clear(); $script:ModelDetailCache = @{}
        $script:OllamaUrlBase = 'http://ollama.invalid'; $script:OllamaUrl = 'http://ollama.invalid/api/generate'; $script:OllamaNumThread = 0
        $script:LlmPass = 'scoring'
    }

    It 'keeps the size, fingerprint, context and threads of the model, and what the server loaded' {
        1..2 | ForEach-Object { $null = Invoke-LLMCall -Provider ollama -Model 'm' -Prompt 'p' }
        $s = Get-LlmPassSummary -Calls $script:LlmCallLog -Pass 'scoring' -PassModel ([pscustomobject]@{ Think = $null; NumCtx = 0 }) `
            -Detail (Get-LlmModelDetail -Provider ollama -Model 'm') -ServerVersion '0.40.25'
        $s.size_gb | Should-Be 9.6
        $s.digest | Should-BeString '99c220358273'
        $s.num_ctx | Should-Be 48000
        $s.num_thread | Should-Be 8
        $s.num_thread_source | Should-BeString 'model'
        $s.memory_gb | Should-Be 5.2
        $s.gpu_percent | Should-Be 25
        $s.context_loaded | Should-Be 48000
        $s.reasoning_seen | Should-BeTrue
        $s.tokens_out_avg | Should-Be 300
        $s.tokens_per_second | Should-Be 3
        $s.prompt_tokens_per_second | Should-Be 200
        $s.load_seconds | Should-Be 4
        @($s.calls_detail).Count | Should-Be 2
        $s.calls_detail[0].generation_seconds | Should-Be 100
    }

    It 'the setting wins over the threads of the model' {
        $null = Invoke-LLMCall -Provider ollama -Model 'm' -Prompt 'p'
        $s = Get-LlmPassSummary -Calls $script:LlmCallLog -Pass 'scoring' -Detail (Get-LlmModelDetail -Provider ollama -Model 'm') -NumThread 6
        $s.num_thread | Should-Be 6
        $s.num_thread_source | Should-BeString 'setting'
    }

    It 'asks nothing more than the answer outside the passes of a newsletter' {
        $script:LlmPass = ''
        $null = Invoke-LLMCall -Provider ollama -Model 'm' -Prompt 'p'
        $script:asked.Count | Should-Be 1
    }
}

Describe 'Machine of the worker' {
    It 'reads the temperature and the time slowed down by heat' {
        $sys = Join-Path $TestDrive 'sys'
        New-Item -ItemType Directory "$sys/class/thermal/thermal_zone0", "$sys/class/thermal/thermal_zone1", "$sys/devices/system/cpu/cpu4/thermal_throttle" -Force | Out-Null
        'acpitz' | Set-Content "$sys/class/thermal/thermal_zone0/type"; '99000' | Set-Content "$sys/class/thermal/thermal_zone0/temp"
        'x86_pkg_temp' | Set-Content "$sys/class/thermal/thermal_zone1/type"; '92000' | Set-Content "$sys/class/thermal/thermal_zone1/temp"
        '2987' | Set-Content "$sys/devices/system/cpu/cpu4/thermal_throttle/package_throttle_total_time_ms"
        $h = Get-CpuHeat -SysRoot $sys
        $h.Temperature | Should-Be 92
        $h.ThrottledMs | Should-Be 2987
    }

    It 'says nothing, without an error, when the system does not say' {
        $h = Get-CpuHeat -SysRoot (Join-Path $TestDrive 'none')
        $h.Temperature | Should-BeNull
        $h.ThrottledMs | Should-BeNull
        (Get-RunEnvironment -ProcRoot (Join-Path $TestDrive 'none')).cpu | Should-BeNull
    }

    It 'reads the processor, the cores allowed, the memory, the load and the kernel' {
        $proc = Join-Path $TestDrive 'proc'
        New-Item -ItemType Directory "$proc/self", "$proc/sys/kernel" -Force | Out-Null
        "model name`t: Test CPU @ 3.20GHz`ncpu MHz`t`t: 4300.0`ncpu MHz`t`t: 4100.0" | Set-Content "$proc/cpuinfo"
        "MemTotal:       25165824 kB`nMemAvailable:   12582912 kB" | Set-Content "$proc/meminfo"
        '6.63 8.10 8.95 1/4492 2354' | Set-Content "$proc/loadavg"
        "Name:`tpwsh`nCpus_allowed_list:`t0-6,10" | Set-Content "$proc/self/status"
        '7.0.14-34' | Set-Content "$proc/sys/kernel/osrelease"
        $e = Get-RunEnvironment -ProcRoot $proc
        $e.cpu | Should-BeString 'Test CPU @ 3.20GHz'
        $e.cpu_mhz | Should-Be 4200
        $e.cores_allowed | Should-BeString '0-6,10'
        $e.memory_gb | Should-Be 24
        $e.load_1 | Should-Be 6.63
        $e.load_15 | Should-Be 8.95
        $e.kernel | Should-BeString '7.0.14-34'
    }

    It 'never holds the name of the machine' {
        ($(Get-RunEnvironment) | ConvertTo-Json) | Should-NotMatchString ([regex]::Escape([Environment]::MachineName))
    }
}

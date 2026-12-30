[CmdletBinding()]
param(
    [ValidateRange(15, 3600)]
    [int]$DurationSeconds = 600,

    [ValidateRange(1, 10)]
    [int]$SampleIntervalSeconds = 1,

    [string]$VDisplayExe = "C:\Tools\vdisplay.exe",

    [string]$OutputRoot = (Join-Path (Get-Location) "diagnostics"),

    [string[]]$SunshineLogPath = @(),

    [string]$PresentMonPath,

    [switch]$EnableWpr
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$sessionDir = Join-Path $OutputRoot "vdisplay-$stamp"
New-Item -ItemType Directory -Path $sessionDir -Force | Out-Null

$processCsv = Join-Path $sessionDir "process-samples.csv"
$networkCsv = Join-Path $sessionDir "network-samples.csv"
$tcpCsv = Join-Path $sessionDir "tcp-stack-samples.csv"
$connectionCsv = Join-Path $sessionDir "network-connections.csv"
$gpuCsv = Join-Path $sessionDir "gpu-engine-samples.csv"
$nvidiaCsv = Join-Path $sessionDir "nvidia-smi-samples.csv"
$collectorLog = Join-Path $sessionDir "collector.log"
$manifestPath = Join-Path $sessionDir "manifest.json"

$processNames = @(
    "sunshine", "vdisplay", "dwm", "WUDFHost", "steam", "steamwebhelper",
    "steamservice", "Hydra", "HydraLauncher", "RecompLauncher", "nvcontainer", "audiodg"
)

$script:previousProcesses = @{}
$script:previousAdapters = @{}
$script:tcpStatsWarned = $false
$script:nvidiaSmiWarned = $false
$script:nvidiaSmi = $null
$script:gpuCounterPaths = @()
$script:gpuCounterDiscoveryAttempted = $false
$script:gpuCounterDiscoveryWarned = $false
$sampleCount = 0
$startTime = Get-Date
$lastSampleTime = Get-Date
$presentMonProcess = $null
$wprStarted = $false
$script:captureCompleted = $false
$script:captureFailure = $null
$wprExe = Join-Path $env:SystemRoot "System32\wpr.exe"

function Get-TargetProcesses {
    # Do not sort live System.Diagnostics.Process objects by CPU directly.
    # Their CPU getter can throw (for example, when a process exits while
    # PowerShell is reading TotalProcessorTime). Read each value defensively,
    # then sort plain numeric records instead.
    $named = @(Get-Process -Name $processNames -ErrorAction SilentlyContinue)
    $cpuCandidates = @(
        foreach ($process in @(Get-Process -ErrorAction SilentlyContinue)) {
            try {
                $cpuSeconds = $process.CPU
                if ($null -ne $cpuSeconds) {
                    [pscustomobject]@{
                        CpuSeconds = [double]$cpuSeconds
                        Process = $process
                    }
                }
            }
            catch {
                # Process exited or CPU time could not be queried; skip it.
            }
        }
    )

    $topCpu = @(
        $cpuCandidates |
            Sort-Object -Property CpuSeconds -Descending |
            Select-Object -First 16 |
            ForEach-Object { $_.Process }
    )

    # Deduplicate by the cached process ID without sorting Process objects.
    $byId = @{}
    foreach ($process in (@($named) + @($topCpu))) {
        try {
            $processId = [int]$process.Id
            if (-not $byId.ContainsKey($processId)) {
                $byId[$processId] = $process
            }
        }
        catch {
            # Process disappeared while building the sample list.
        }
    }

    foreach ($processId in $byId.Keys) {
        $byId[$processId]
    }
}

function Write-CollectorLog {
    param([string]$Message)
    $line = "[{0:yyyy-MM-dd HH:mm:ss.fff}] {1}" -f (Get-Date), $Message
    Add-Content -LiteralPath $collectorLog -Value $line -Encoding utf8
    Write-Host $line
}

function Get-SafeProperty {
    param($Object, [string]$Name)
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function Export-Row {
    param([string]$Path, [object]$Row)
    if (Test-Path -LiteralPath $Path) {
        $Row | Export-Csv -LiteralPath $Path -NoTypeInformation -Append -Encoding utf8
    }
    else {
        $Row | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding utf8
    }
}

function Get-ProcessSamples {
    param([datetime]$Now, [double]$IntervalSeconds)

    $processes = @(Get-TargetProcesses)
    $current = @{}
    foreach ($process in $processes) {
        try {
            $pidValue = [int]$process.Id
            $cpuSeconds = 0.0
            if ($null -ne $process.CPU) { $cpuSeconds = [double]$process.CPU }
        }
        catch {
            Write-CollectorLog "WARN process disappeared before CPU sampling."
            continue
        }

        $cpuOneCorePct = $null
        $cpuTotalPct = $null
        if ($script:previousProcesses.ContainsKey($pidValue)) {
            $previous = $script:previousProcesses[$pidValue]
            $elapsed = [Math]::Max(0.001, ($Now - $previous.Time).TotalSeconds)
            $cpuDelta = [Math]::Max(0.0, ($cpuSeconds - $previous.CpuSeconds))
            $cpuOneCorePct = [Math]::Round(100.0 * $cpuDelta / $elapsed, 2)
            $cpuTotalPct = [Math]::Round($cpuOneCorePct / [Math]::Max(1, [int]$env:NUMBER_OF_PROCESSORS), 2)
        }

        $current[$pidValue] = [pscustomobject]@{
            Time = $Now
            CpuSeconds = $cpuSeconds
        }

        try {
            $workingSetMB = [Math]::Round($process.WorkingSet64 / 1MB, 1)
            $privateMemoryMB = [Math]::Round($process.PrivateMemorySize64 / 1MB, 1)
            $threadCount = $process.Threads.Count
            $handleCount = $process.HandleCount
            $windowTitle = $process.MainWindowTitle
        }
        catch {
            Write-CollectorLog "WARN process $pidValue disappeared during sampling."
            continue
        }

        $row = [pscustomobject]@{
            Timestamp = $Now.ToString("o")
            Sample = $sampleCount
            ProcessName = $process.ProcessName
            PID = $pidValue
            CpuSeconds = [Math]::Round($cpuSeconds, 3)
            CpuOneCorePct = $cpuOneCorePct
            CpuTotalPct = $cpuTotalPct
            WorkingSetMB = $workingSetMB
            PrivateMemoryMB = $privateMemoryMB
            Threads = $threadCount
            Handles = $handleCount
            MainWindowTitle = $windowTitle
        }
        Export-Row -Path $processCsv -Row $row
    }
    $script:previousProcesses = $current
}

function Get-NetworkSamples {
    param([datetime]$Now, [double]$IntervalSeconds)

    try {
        $adapters = @(Get-NetAdapterStatistics -ErrorAction Stop)
        foreach ($adapter in $adapters) {
            $name = [string]$adapter.Name
            $adapterDetails = Get-NetAdapter -Name $name -ErrorAction SilentlyContinue | Select-Object -First 1
            $adapterStatus = if ($null -ne $adapterDetails) { [string]$adapterDetails.Status } else { $null }
            $adapterLinkSpeed = if ($null -ne $adapterDetails) { [string]$adapterDetails.LinkSpeed } else { $null }
            $adapterDescription = if ($null -ne $adapterDetails) { [string]$adapterDetails.InterfaceDescription } else { $null }
            $sent = [double]$adapter.SentBytes
            $received = [double]$adapter.ReceivedBytes
            $sentRate = $null
            $receivedRate = $null

            if ($script:previousAdapters.ContainsKey($name)) {
                $previous = $script:previousAdapters[$name]
                $elapsed = [Math]::Max(0.001, ($Now - $previous.Time).TotalSeconds)
                $sentRate = [Math]::Round([Math]::Max(0, $sent - $previous.Sent) / $elapsed, 0)
                $receivedRate = [Math]::Round([Math]::Max(0, $received - $previous.Received) / $elapsed, 0)
            }

            $script:previousAdapters[$name] = [pscustomobject]@{
                Time = $Now
                Sent = $sent
                Received = $received
            }

            Export-Row -Path $networkCsv -Row ([pscustomobject]@{
                Timestamp = $Now.ToString("o")
                Sample = $sampleCount
                Adapter = $name
                AdapterStatus = $adapterStatus
                LinkSpeed = $adapterLinkSpeed
                InterfaceDescription = $adapterDescription
                SentBytesPerSec = $sentRate
                ReceivedBytesPerSec = $receivedRate
                SentBytesTotal = $sent
                ReceivedBytesTotal = $received
                InboundErrors = (Get-SafeProperty -Object $adapter -Name "InboundPacketErrors")
                OutboundErrors = (Get-SafeProperty -Object $adapter -Name "OutboundPacketErrors")
                InboundDiscards = (Get-SafeProperty -Object $adapter -Name "InboundDiscardedPackets")
                OutboundDiscards = (Get-SafeProperty -Object $adapter -Name "OutboundDiscardedPackets")
            })
        }
    }
    catch {
        Write-CollectorLog "WARN network adapter sampling failed: $($_.Exception.Message)"
    }

    # Windows exposes TCP stack performance counters through the built-in
    # Win32_PerfFormattedData_Tcpip_TCPv4/TCPv6 CIM classes. There is no
    # dedicated TCP statistics cmdlet in the inbox NetTCPIP module.
    $tcpStatsFound = $false
    $tcpStatsErrors = @()
    foreach ($family in @("TCPv4", "TCPv6")) {
        $className = "Win32_PerfFormattedData_Tcpip_$family"
        try {
            $tcpStats = Get-CimInstance -ClassName $className -ErrorAction Stop
            if ($null -eq $tcpStats) { continue }

            $tcpStatsFound = $true
            Export-Row -Path $tcpCsv -Row ([pscustomobject]@{
                Timestamp = $Now.ToString("o")
                Sample = $sampleCount
                AddressFamily = $family
                TcpSegmentsRetransmittedPerSec = (Get-SafeProperty -Object $tcpStats -Name "SegmentsRetransmittedPersec")
                TcpSegmentsReceivedPerSec = (Get-SafeProperty -Object $tcpStats -Name "SegmentsReceivedPersec")
                TcpSegmentsSentPerSec = (Get-SafeProperty -Object $tcpStats -Name "SegmentsSentPersec")
                TcpConnectionFailuresTotal = (Get-SafeProperty -Object $tcpStats -Name "ConnectionFailures")
                TcpConnectionsResetTotal = (Get-SafeProperty -Object $tcpStats -Name "ConnectionsReset")
                TcpConnectionsEstablished = (Get-SafeProperty -Object $tcpStats -Name "ConnectionsEstablished")
            })
        }
        catch {
            $tcpStatsErrors += "${className}: $($_.Exception.Message)"
        }
    }

    if (-not $tcpStatsFound -and -not $script:tcpStatsWarned) {
        $details = if ($tcpStatsErrors.Count -gt 0) { $tcpStatsErrors -join " | " } else { "No TCP performance data returned." }
        Write-CollectorLog "WARN TCP performance counters unavailable: $details"
        $script:tcpStatsWarned = $true
    }

    $sunshine = @(Get-Process -Name "sunshine" -ErrorAction SilentlyContinue)
    foreach ($process in $sunshine) {
        try {
            $tcpConnections = @(Get-NetTCPConnection -OwningProcess $process.Id -ErrorAction SilentlyContinue)
            foreach ($connection in $tcpConnections) {
                Export-Row -Path $connectionCsv -Row ([pscustomobject]@{
                    Timestamp = $Now.ToString("o")
                    PID = $process.Id
                    Protocol = "TCP"
                    State = $connection.State
                    LocalAddress = $connection.LocalAddress
                    LocalPort = $connection.LocalPort
                    RemoteAddress = $connection.RemoteAddress
                    RemotePort = $connection.RemotePort
                })
            }
        }
        catch {
            Write-CollectorLog "WARN TCP connection sampling failed for PID $($process.Id): $($_.Exception.Message)"
        }

        try {
            $udpEndpoints = @(Get-NetUDPEndpoint -OwningProcess $process.Id -ErrorAction SilentlyContinue)
            foreach ($endpoint in $udpEndpoints) {
                Export-Row -Path $connectionCsv -Row ([pscustomobject]@{
                    Timestamp = $Now.ToString("o")
                    PID = $process.Id
                    Protocol = "UDP"
                    State = $null
                    LocalAddress = $endpoint.LocalAddress
                    LocalPort = $endpoint.LocalPort
                    RemoteAddress = $null
                    RemotePort = $null
                })
            }
        }
        catch {
            Write-CollectorLog "WARN UDP endpoint sampling failed for PID $($process.Id): $($_.Exception.Message)"
        }
    }
}

function Get-GpuSamples {
    param([datetime]$Now)

    try {
        if (-not $script:gpuCounterDiscoveryAttempted) {
            $script:gpuCounterDiscoveryAttempted = $true
            $gpuSets = @(Get-Counter -ListSet * -ErrorAction Stop |
                Where-Object { $_.CounterSetName -match "(?i)GPU Engine|Moteur GPU" })
            $script:gpuCounterPaths = @(
                foreach ($set in $gpuSets) {
                    foreach ($path in $set.PathsWithInstances) {
                        if ($path -match "engtype_(3D|Copy|VideoEncode|VideoDecode)") {
                            $path
                        }
                    }
                }
            ) | Select-Object -Unique
        }

        if ($script:gpuCounterPaths.Count -eq 0) { return }

        $targetPids = @(
            Get-TargetProcesses |
                ForEach-Object { [int]$_.Id }
        )
        if ($targetPids.Count -eq 0) { return }

        $targetPidPattern = "pid_(" + (($targetPids | ForEach-Object { [regex]::Escape([string]$_) }) -join "|") + ")(_|\\)"
        $paths = @($script:gpuCounterPaths | Where-Object { $_ -match $targetPidPattern } | Select-Object -First 64)
        if ($paths.Count -eq 0) { return }

        $sample = Get-Counter -Counter $paths -MaxSamples 1 -ErrorAction Stop
        foreach ($counter in $sample.CounterSamples) {
            Export-Row -Path $gpuCsv -Row ([pscustomobject]@{
                Timestamp = $Now.ToString("o")
                Sample = $sampleCount
                Counter = $counter.Path
                Instance = $counter.InstanceName
                UtilizationPct = [Math]::Round([double]$counter.CookedValue, 2)
            })
        }
    }
    catch {
        if (-not $script:gpuCounterDiscoveryWarned) {
            Write-CollectorLog "WARN GPU Engine counters unavailable: $($_.Exception.Message)"
            $script:gpuCounterDiscoveryWarned = $true
        }
    }
}

function Get-NvidiaSamples {
    param([datetime]$Now)

    if (-not $script:nvidiaSmi) { return }

    try {
        $columns = @(
            "timestamp", "name", "utilization.gpu", "utilization.memory",
            "utilization.encoder", "utilization.decoder", "memory.used",
            "memory.total", "temperature.gpu", "clocks.current.graphics",
            "clocks.current.memory", "power.draw", "pstate"
        )
        $header = @(
            "GpuTimestamp", "GpuName", "GpuUtilizationPct", "MemoryUtilizationPct",
            "EncoderUtilizationPct", "DecoderUtilizationPct", "MemoryUsedMiB",
            "MemoryTotalMiB", "TemperatureC", "GraphicsClockMHz",
            "MemoryClockMHz", "PowerWatts", "PerformanceState"
        )
        $output = @(& $script:nvidiaSmi ("--query-gpu=" + ($columns -join ",")) "--format=csv,noheader,nounits" 2>&1)
        if ($LASTEXITCODE -ne 0) {
            throw ($output -join " ")
        }

        foreach ($line in $output) {
            if ([string]::IsNullOrWhiteSpace([string]$line)) { continue }
            $parsed = [string]$line | ConvertFrom-Csv -Header $header
            $row = [ordered]@{
                CollectorTimestamp = $Now.ToString("o")
                Sample = $sampleCount
            }
            foreach ($column in $header) {
                $row[$column] = $parsed.$column
            }
            Export-Row -Path $nvidiaCsv -Row ([pscustomobject]$row)
        }
    }
    catch {
        if (-not $script:nvidiaSmiWarned) {
            Write-CollectorLog "WARN NVIDIA telemetry query failed: $($_.Exception.Message)"
            $script:nvidiaSmiWarned = $true
        }
    }
}

function Save-SystemInventory {
    $os = Get-CimInstance Win32_OperatingSystem
    $cpu = @(Get-CimInstance Win32_Processor)
    $gpu = @(Get-CimInstance Win32_VideoController)
    $computer = Get-CimInstance Win32_ComputerSystem

    $hags = $null
    try {
        $hags = (Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers" -Name "HwSchMode" -ErrorAction Stop).HwSchMode
    }
    catch { }

    $powerPlan = (& powercfg.exe /getactivescheme 2>&1 | Out-String).Trim()

    $script:nvidiaSmi = (Get-Command "nvidia-smi.exe" -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if (-not $script:nvidiaSmi) {
        $defaultNvidiaSmi = Join-Path $env:ProgramFiles "NVIDIA Corporation\NVSMI\nvidia-smi.exe"
        if (Test-Path -LiteralPath $defaultNvidiaSmi) { $script:nvidiaSmi = $defaultNvidiaSmi }
    }

    $inventory = [ordered]@{
        CapturedAt = (Get-Date).ToString("o")
        ComputerName = $env:COMPUTERNAME
        UserName = $env:USERNAME
        PowerShellVersion = $PSVersionTable.PSVersion.ToString()
        OS = [ordered]@{
            Caption = $os.Caption
            Version = $os.Version
            BuildNumber = $os.BuildNumber
            LastBootUpTime = $os.LastBootUpTime
        }
        CPU = @($cpu | ForEach-Object {
            [ordered]@{
                Name = $_.Name
                NumberOfCores = $_.NumberOfCores
                NumberOfLogicalProcessors = $_.NumberOfLogicalProcessors
                MaxClockSpeedMHz = $_.MaxClockSpeed
            }
        })
        GPU = @($gpu | ForEach-Object {
            [ordered]@{
                Name = $_.Name
                DriverVersion = $_.DriverVersion
                DriverDate = $_.DriverDate
                AdapterRAM = $_.AdapterRAM
                PNPDeviceID = $_.PNPDeviceID
            }
        })
        MemoryTotalGB = [Math]::Round($computer.TotalPhysicalMemory / 1GB, 1)
        HAGSRegistryValue = $hags
        ActivePowerPlan = $powerPlan
        VDisplayExe = $VDisplayExe
        VDisplayVersion = $null
        VDisplayStatus = $null
        PresentMonPath = $PresentMonPath
        NvidiaSmiPath = $script:nvidiaSmi
    }

    if (Test-Path -LiteralPath $VDisplayExe) {
        try { $inventory.VDisplayVersion = (& $VDisplayExe version 2>&1 | Out-String).Trim() } catch { }
        try { $inventory.VDisplayStatus = (& $VDisplayExe status 2>&1 | Out-String).Trim() } catch { }

    }

    $inventory | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $manifestPath -Encoding utf8
}

function Save-VDisplayLogs {
    if (-not (Test-Path -LiteralPath $VDisplayExe)) { return }
    $vdisplayDir = Split-Path -Parent $VDisplayExe
    foreach ($fileName in @("vdisplay.log", "vdisplay-telemetry.jsonl", "vdisplay.log.old", "vdisplay-telemetry.jsonl.old")) {
        $candidates = @(
            (Join-Path $vdisplayDir $fileName),
            (Join-Path $env:TEMP $fileName)
        )
        foreach ($source in $candidates) {
            if (Test-Path -LiteralPath $source) {
                Copy-Item -LiteralPath $source -Destination (Join-Path $sessionDir $fileName) -Force
            }
        }
    }
}

function Save-SunshineLogs {
    $candidates = @(
        "$env:ProgramFiles\Sunshine\config\sunshine.log",
        "$env:ProgramFiles\Sunshine\sunshine.log",
        "$env:ProgramData\Sunshine\config\sunshine.log",
        "$env:APPDATA\Sunshine\logs\sunshine.log",
        "$env:LOCALAPPDATA\Sunshine\logs\sunshine.log"
    ) + $SunshineLogPath

    $unique = @($candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique)
    $index = 0
    foreach ($source in $unique) {
        $index++
        $destination = Join-Path $sessionDir ("sunshine-{0}-{1}" -f $index, (Split-Path -Leaf $source))
        Copy-Item -LiteralPath $source -Destination $destination -Force
        Write-CollectorLog "Copied Sunshine log: $source"
    }
    if ($unique.Count -eq 0) {
        Write-CollectorLog "No Sunshine log found automatically. Pass -SunshineLogPath with the active log path."
    }
}

function Start-EtwCapture {
    if (-not $EnableWpr) { return }

    if (-not (Test-Path -LiteralPath $wprExe)) {
        Write-CollectorLog "WARN WPR not found; ETW capture skipped."
        return
    }

    $status = (& $wprExe -status 2>&1 | Out-String)
    if ($status -notmatch "(?is)\bno\b.*\bprofile\b|not recording|not running|no active recording") {
        Write-CollectorLog "WARN WPR status is ambiguous or a trace is already running; leaving WPR untouched. Status: $($status.Trim())"
        return
    }

    $profileOutput = (& $wprExe -profiles 2>&1 | Out-String)
    $profiles = @("GeneralProfile", "GPU", "Network") |
        Where-Object { $profileOutput -match "(?im)^\s*$([regex]::Escape($_))(?:\s|$)" }

    if ($profiles.Count -eq 0) {
        Write-CollectorLog "WARN No known WPR profiles found; ETW capture skipped."
        return
    }

    $arguments = @()
    foreach ($profile in $profiles) {
        $arguments += @("-start", $profile)
    }
    $arguments += "-filemode"

    $output = (& $wprExe @arguments 2>&1 | Out-String)
    if ($LASTEXITCODE -eq 0) {
        $script:wprStarted = $true
        Write-CollectorLog "WPR started with profiles: $($profiles -join ', ')"
    }
    else {
        Write-CollectorLog "WARN WPR start failed: $($output.Trim())"
    }
}

function Stop-EtwCapture {
    if (-not $script:wprStarted) { return }

    $etlPath = Join-Path $sessionDir "windows-performance.etl"
    $output = (& $wprExe -stop $etlPath "VDD and Sunshine streaming diagnostic capture" 2>&1 | Out-String)
    if ($LASTEXITCODE -eq 0) {
        Write-CollectorLog "WPR trace saved: $etlPath"
    }
    else {
        Write-CollectorLog "WARN WPR stop failed: $($output.Trim())"
    }
}

function Save-WindowsEvents {
    $since = $startTime.AddMinutes(-2)
    $providers = "Display|nvlddmkm|Kernel-PnP|DriverFrameworks-UserMode|WHEA-Logger|DxgKrnl|NDIS|Netwtw|NetAdapter|Tcpip|WLAN-AutoConfig|NetworkProfile"
    try {
        $systemEvents = @(Get-WinEvent -FilterHashtable @{ LogName = "System"; StartTime = $since } -ErrorAction SilentlyContinue |
            Where-Object { $_.ProviderName -match $providers })
        $systemEvents |
            Select-Object TimeCreated, ProviderName, Id, LevelDisplayName, ProcessId, ThreadId, Message |
            Export-Csv -LiteralPath (Join-Path $sessionDir "system-events.csv") -NoTypeInformation -Encoding utf8
    }
    catch {
        Write-CollectorLog "WARN Could not export System events: $($_.Exception.Message)"
    }

    try {
        $applicationEvents = @(Get-WinEvent -FilterHashtable @{ LogName = "Application"; StartTime = $since; Id = @(1000, 1001, 1002) } -ErrorAction SilentlyContinue)
        $applicationEvents |
            Select-Object TimeCreated, ProviderName, Id, LevelDisplayName, ProcessId, ThreadId, Message |
            Export-Csv -LiteralPath (Join-Path $sessionDir "application-hangs-and-crashes.csv") -NoTypeInformation -Encoding utf8
    }
    catch {
        Write-CollectorLog "WARN Could not export Application events: $($_.Exception.Message)"
    }
}

try {
    Write-CollectorLog "Capture folder: $sessionDir"
    Write-CollectorLog "Sampling for $DurationSeconds seconds, interval target $SampleIntervalSeconds second(s)."
    Save-SystemInventory
    Start-EtwCapture

    if ($PresentMonPath) {
        if (Test-Path -LiteralPath $PresentMonPath) {
            $presentMonOutput = Join-Path $sessionDir "presentmon.csv"
            $presentMonArgs = @(
                "--process_name", "sunshine.exe",
                "--process_name", "dwm.exe",
                "--process_name", "steam.exe",
                "--process_name", "steamwebhelper.exe",
                "--process_name", "Hydra.exe",
                "--process_name", "RecompLauncher.exe",
                "--output_file", $presentMonOutput,
                "--track_gpu_video"
            )
            $quotedPresentMonArgs = @($presentMonArgs | ForEach-Object {
                $argument = [string]$_
                if ($argument -match '[\s"]') {
                    '"' + $argument.Replace('"', '\"') + '"'
                }
                else {
                    $argument
                }
            })
            $presentMonProcess = Start-Process -FilePath $PresentMonPath -ArgumentList $quotedPresentMonArgs -PassThru -WindowStyle Hidden
            Start-Sleep -Milliseconds 250
            if ($presentMonProcess.HasExited) {
                Write-CollectorLog "WARN PresentMon exited immediately with code $($presentMonProcess.ExitCode). Check its version and command-line options."
                $presentMonProcess = $null
            }
            else {
                Write-CollectorLog "PresentMon started (PID $($presentMonProcess.Id))."
            }
        }
        else {
            Write-CollectorLog "WARN PresentMon path does not exist: $PresentMonPath"
        }
    }

    $deadline = (Get-Date).AddSeconds($DurationSeconds)
    while ((Get-Date) -lt $deadline) {
        $sampleStarted = Get-Date
        $sampleCount++
        $interval = [Math]::Max(0.001, ($sampleStarted - $lastSampleTime).TotalSeconds)
        Get-ProcessSamples -Now $sampleStarted -IntervalSeconds $interval
        Get-NetworkSamples -Now $sampleStarted -IntervalSeconds $interval
        Get-GpuSamples -Now $sampleStarted
        Get-NvidiaSamples -Now $sampleStarted
        $lastSampleTime = $sampleStarted

        $remaining = ($deadline - (Get-Date)).TotalSeconds
        if ($remaining -gt 0) {
            Start-Sleep -Seconds ([Math]::Min($SampleIntervalSeconds, [Math]::Max(1, [Math]::Floor($remaining))))
        }
    }
    $script:captureCompleted = $true
}
catch {
    $script:captureFailure = $_.Exception.ToString()
    Write-CollectorLog "ERROR Capture aborted: $($_.Exception.Message)"
    throw
}
finally {
    if ($null -ne $presentMonProcess -and -not $presentMonProcess.HasExited) {
        try {
            Stop-Process -Id $presentMonProcess.Id -Force -ErrorAction Stop
            Write-CollectorLog "PresentMon stopped."
        }
        catch {
            Write-CollectorLog "WARN Could not stop PresentMon: $($_.Exception.Message)"
        }
    }

    Stop-EtwCapture
    Save-WindowsEvents
    Save-VDisplayLogs
    Save-SunshineLogs

    $summary = [ordered]@{
        StartedAt = $startTime.ToString("o")
        FinishedAt = (Get-Date).ToString("o")
        DurationSecondsRequested = $DurationSeconds
        DurationSecondsElapsed = [Math]::Round(((Get-Date) - $startTime).TotalSeconds, 1)
        Completed = $script:captureCompleted
        Failure = $script:captureFailure
        Samples = $sampleCount
        OutputDirectory = $sessionDir
        Files = @(Get-ChildItem -LiteralPath $sessionDir -File | Select-Object Name, Length)
    }
    $summary | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $sessionDir "capture-summary.json") -Encoding utf8
    if ($script:captureCompleted) {
        Write-CollectorLog "Capture completed. Review and share: $sessionDir"
    }
    else {
        Write-CollectorLog "Capture aborted; partial diagnostics saved: $sessionDir"
    }
}

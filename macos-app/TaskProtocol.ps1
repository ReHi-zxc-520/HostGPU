param($Payload)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or $PSVersionTable.PSVersion -lt [Version]'5.1') {
    throw 'Remote tasks require Windows PowerShell 5.1 or newer.'
}
$jobGuid = [Guid]::Empty
if (-not [Guid]::TryParse([string]$Payload.id, [ref]$jobGuid)) { throw 'Invalid task ID.' }
$action = [string]$Payload.action
if ($action -notin @('run','status','stop','check')) { throw 'Invalid action.' }

function Reply($value) {
    $json = $value | ConvertTo-Json -Compress -Depth 8
    [Console]::WriteLine('HOSTGPU_JSON:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json)))
}
if ($action -eq 'check') {
    $gpuCommand = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    $gpu = 'nvidia-smi is not on PATH. Install the NVIDIA driver or use its full executable path.'
    if ($gpuCommand) { $gpu = (& $gpuCommand.Source -L 2>&1 | Out-String).Trim() }
    Reply @{state='checked';message=('Windows SSH connected as ' + [Environment]::UserName + ', PowerShell ' + $PSVersionTable.PSVersion);stdout=$gpu}
    return
}
$localData = [Environment]::GetFolderPath('LocalApplicationData')
$jobDir = Join-Path (Join-Path $localData 'HostGPU\jobs') $jobGuid.ToString()
$statePath = Join-Path $jobDir 'state.json'
$cancelPath = Join-Path $jobDir 'cancel.requested'

function Write-State($value) {
    $temporary = $statePath + '.' + [Guid]::NewGuid().ToString() + '.tmp'
    [IO.File]::WriteAllText($temporary, ($value | ConvertTo-Json -Compress -Depth 8), (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $temporary -Destination $statePath -Force
}
function Same-Process($processID, $startTicks) {
    if (-not $processID -or -not $startTicks) { return $false }
    try {
        $candidate = Get-Process -Id ([int]$processID) -ErrorAction Stop
        return $candidate.StartTime.ToUniversalTime().Ticks.ToString() -eq [string]$startTicks
    } catch { return $false }
}
function Read-Log($name) {
    $path = Join-Path $jobDir $name
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    $text = @(Get-Content -LiteralPath $path -Encoding UTF8 -Tail 150 -ErrorAction SilentlyContinue) -join "`n"
    if ($text.Length -gt 32768) { $text = $text.Substring($text.Length - 32768) }
    return $text
}
function Current-State {
    if (-not (Test-Path -LiteralPath $statePath)) { return @{state='missing';message='Task was not found on this Windows account.'} }
    $value = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($value.state -in @('starting','running','stopping')) {
        $workerAlive = Same-Process $value.workerPid $value.workerTicks
        $childAlive = Same-Process $value.childPid $value.childTicks
        if (-not $workerAlive -and -not $childAlive) {
            $value.state = 'interrupted'
            Write-State $value
        } elseif (Test-Path -LiteralPath $cancelPath) { $value.state = 'stopping' }
    }
    return $value
}
function Reply-State($value) {
    $response = @{state=[string]$value.state;exitCode=$value.exitCode;stdout=(Read-Log 'stdout.log');stderr=(Read-Log 'stderr.log');message=[string]$value.message}
    Reply $response
}
function Stop-Child($value) {
    if (Same-Process $value.childPid $value.childTicks) {
        & "$env:SystemRoot\System32\taskkill.exe" /PID ([string]$value.childPid) /T /F 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0 -and (Same-Process $value.childPid $value.childTicks)) { throw 'Unable to stop this task process tree.' }
    }
}

if ($action -eq 'status') { Reply-State (Current-State); return }
if ($action -eq 'stop') {
    $current = Current-State
    if ($current.state -notin @('starting','running','stopping')) { Reply-State $current; return }
    [IO.File]::WriteAllText($cancelPath, 'stop')
    Stop-Child $current
    # If the SSH worker has gone away, there is no worker left to write the final state.
    if (-not (Same-Process $current.workerPid $current.workerTicks)) {
        $current.state = 'stopped'
        Write-State $current
    } else { $current.state = 'stopping' }
    Reply-State $current
    return
}

if (Test-Path -LiteralPath $jobDir) {
    # Retrying an uncertain start must never execute the same job twice.
    Reply-State (Current-State)
    return
}
$command = [string]$Payload.command
if ([string]::IsNullOrWhiteSpace($command) -or $command.Length -gt 6000) { throw 'A command of 1-6000 characters is required.' }
$workingDir = [string]$Payload.workingDirectory
if ([string]::IsNullOrWhiteSpace($workingDir)) { $workingDir = [Environment]::GetFolderPath('UserProfile') }
if (-not (Test-Path -LiteralPath $workingDir -PathType Container)) { throw ('Working directory does not exist: ' + $workingDir) }
$scriptBytes = $null
if ($null -ne $Payload.scriptBase64) {
    $scriptBytes = [Convert]::FromBase64String([string]$Payload.scriptBase64)
    if ($scriptBytes.Length -gt 5MB) { throw 'Python script exceeds the 5 MB limit.' }
}
$null = New-Item -ItemType Directory -Path $jobDir
if ($null -ne $scriptBytes) { [IO.File]::WriteAllBytes((Join-Path $jobDir 'task.py'), $scriptBytes) }
$state = [ordered]@{
    state='starting';exitCode=$null;message='';workerPid=$PID
    workerTicks=([Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().Ticks.ToString())
    childPid=0;childTicks='';started=[DateTime]::UtcNow.ToString('o')
}
Write-State $state
try {
    $prefix = @'
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
[Console]::OutputEncoding=New-Object System.Text.UTF8Encoding($false)
$env:PYTHONUNBUFFERED='1'
$env:PYTHONIOENCODING='utf-8'
$global:LASTEXITCODE=0
try {
'@
    $suffix = @'
if (-not $?) { exit 1 }
exit $global:LASTEXITCODE
} catch {
  [Console]::Error.WriteLine($_.ToString())
  exit 1
}
'@
    $env:HOSTGPU_JOB_DIR = $jobDir
    $env:HOSTGPU_SCRIPT = Join-Path $jobDir 'task.py'
    $source = $prefix + "`n" + $command + "`n" + $suffix
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($source))
    if (Test-Path -LiteralPath $cancelPath) {
        $state.state = 'stopped'
    } else {
        $child = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
            -ArgumentList @('-NoLogo','-NoProfile','-NonInteractive','-EncodedCommand',$encoded) `
            -WorkingDirectory $workingDir -RedirectStandardOutput (Join-Path $jobDir 'stdout.log') `
            -RedirectStandardError (Join-Path $jobDir 'stderr.log') -PassThru
        # Retain the native handle: PowerShell 5.1 otherwise loses ExitCode after a short process exits.
        $null = $child.Handle
        $state.childPid = $child.Id
        $state.childTicks = $child.StartTime.ToUniversalTime().Ticks.ToString()
        $state.state = 'running'
        Write-State $state
        if (Test-Path -LiteralPath $cancelPath) { Stop-Child $state }
        $child.WaitForExit()
        $child.Refresh()
        $state.exitCode = $child.ExitCode
        if (Test-Path -LiteralPath $cancelPath) { $state.state = 'stopped' }
        elseif ($child.ExitCode -eq 0) { $state.state = 'completed' }
        else { $state.state = 'failed' }
    }
} catch {
    $state.state = 'failed'
    $state.message = $_.Exception.Message
} finally { Write-State $state }
Reply-State $state

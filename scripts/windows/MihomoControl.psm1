param([string]$ProxyBypassFile)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:MihomoConfig = @{
    ControllerApi     = 'http://127.0.0.1:9090'
    ApiSecret         = ''
    TaskName          = 'mihomo'
    ProxyPort         = 7890
    RegistryPath      = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    ProcessName       = 'mihomo-windows-amd64'
    StartupTimeoutSec = 15
    StopTimeoutSec    = 10
    RequestTimeoutSec = 3
    RetryCount        = 3
    RetryIntervalMs   = 400
    MutexName         = 'Local\mihomo-proxy-control'
}

$script:LocalProxyServer = "127.0.0.1:$($script:MihomoConfig.ProxyPort)"
$script:ResolveProxyBypassScript = "$PSScriptRoot\..\resolve_proxy_bypass.py"
$script:ProxyOverride = $null

function Get-MihomoHeaders {
    $headers = @{}
    if ($script:MihomoConfig.ApiSecret) {
        $headers['Authorization'] = "Bearer $($script:MihomoConfig.ApiSecret)"
    }
    return $headers
}

function Test-MihomoControllerAvailable {
    try {
        $null = Invoke-RestMethod `
            -Uri "$($script:MihomoConfig.ControllerApi)/version" `
            -Headers (Get-MihomoHeaders) `
            -TimeoutSec $script:MihomoConfig.RequestTimeoutSec `
            -Method GET
        return $true
    }
    catch {
        return $false
    }
}

function Get-MihomoScheduledTask {
    try {
        return Get-ScheduledTask -TaskName $script:MihomoConfig.TaskName -ErrorAction Stop
    }
    catch {
        if ($_.CategoryInfo.Category -eq [System.Management.Automation.ErrorCategory]::ObjectNotFound) {
            return $null
        }
        throw
    }
}

function Ensure-MihomoRunning {
    if (Test-MihomoControllerAvailable) {
        return
    }

    $task = Get-MihomoScheduledTask
    if ($null -eq $task) {
        throw "mihomo 控制器不可达，且找不到计划任务: $($script:MihomoConfig.TaskName)"
    }
    if ($task.State -ne 'Running') {
        Start-ScheduledTask -TaskName $script:MihomoConfig.TaskName
    }

    $deadline = (Get-Date).AddSeconds($script:MihomoConfig.StartupTimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-MihomoControllerAvailable) {
            return
        }
        Start-Sleep -Milliseconds $script:MihomoConfig.RetryIntervalMs
    }

    throw "mihomo 控制器未在 $($script:MihomoConfig.StartupTimeoutSec) 秒内就绪: $($script:MihomoConfig.ControllerApi)"
}

function Get-TunModeEnabled {
    $config = Invoke-RestMethod `
        -Uri "$($script:MihomoConfig.ControllerApi)/configs" `
        -Headers (Get-MihomoHeaders) `
        -TimeoutSec $script:MihomoConfig.RequestTimeoutSec `
        -Method GET
    $tunProperty = $config.PSObject.Properties['tun']
    if ($null -eq $tunProperty -or $null -eq $config.tun) {
        throw 'mihomo 控制器返回中缺少 tun 配置。'
    }

    $enableProperty = $config.tun.PSObject.Properties['enable']
    if ($null -eq $enableProperty) {
        throw 'mihomo 控制器返回中缺少 tun.enable 配置。'
    }

    return [bool]$config.tun.enable
}

function Set-TunMode {
    param(
        [Parameter(Mandatory)]
        [bool]$Enable
    )

    $body = @{ tun = @{ enable = $Enable } } | ConvertTo-Json -Compress
    $uri = "$($script:MihomoConfig.ControllerApi)/configs"

    for ($attempt = 1; $attempt -le $script:MihomoConfig.RetryCount; $attempt++) {
        try {
            $null = Invoke-RestMethod `
                -Uri $uri `
                -Headers (Get-MihomoHeaders) `
                -ContentType 'application/json' `
                -Method PATCH `
                -Body $body `
                -TimeoutSec $script:MihomoConfig.RequestTimeoutSec
            return
        }
        catch {
            if ($attempt -eq $script:MihomoConfig.RetryCount) {
                throw
            }
            Start-Sleep -Milliseconds $script:MihomoConfig.RetryIntervalMs
        }
    }
}

function Refresh-WinInetProxy {
    if (-not ('MihomoControl.WinInet' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace MihomoControl
{
    public static class WinInet
    {
        [DllImport("wininet.dll", EntryPoint = "InternetSetOptionW", ExactSpelling = true, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool InternetSetOption(IntPtr hInternet, uint dwOption, IntPtr lpBuffer, uint dwBufferLength);
    }
}
'@
    }

    # INTERNET_OPTION_SETTINGS_CHANGED
    if (-not [MihomoControl.WinInet]::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0)) {
        $win32Error = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "WinINet 设置变更通知失败，Win32 错误码: $win32Error"
    }

    # INTERNET_OPTION_REFRESH
    if (-not [MihomoControl.WinInet]::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0)) {
        $win32Error = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "WinINet 设置刷新失败，Win32 错误码: $win32Error"
    }
}

function Get-SystemProxySettings {
    $properties = Get-ItemProperty -Path $script:MihomoConfig.RegistryPath
    $proxyEnableProperty = $properties.PSObject.Properties['ProxyEnable']
    if ($null -eq $proxyEnableProperty) {
        throw "注册表中缺少 ProxyEnable: $($script:MihomoConfig.RegistryPath)"
    }

    $proxyServerProperty = $properties.PSObject.Properties['ProxyServer']
    $proxyServer = if ($null -eq $proxyServerProperty) {
        ''
    }
    else {
        [string]$proxyServerProperty.Value
    }

    return [pscustomobject]@{
        Enabled = [bool]$proxyEnableProperty.Value
        Server  = $proxyServer
    }
}

function Set-SystemProxyDisabled {
    Set-ItemProperty -Path $script:MihomoConfig.RegistryPath -Name ProxyEnable -Value 0
    Set-ItemProperty -Path $script:MihomoConfig.RegistryPath -Name ProxyServer -Value ''
    Refresh-WinInetProxy
}

function Enable-SystemProxyServer {
    param(
        [Parameter(Mandatory)]
        [string]$Server,
        [Parameter(Mandatory)]
        [string]$ProxyOverride
    )

    Set-ItemProperty -Path $script:MihomoConfig.RegistryPath -Name ProxyServer -Value $Server
    Set-ItemProperty -Path $script:MihomoConfig.RegistryPath -Name ProxyOverride -Value $ProxyOverride
    Set-ItemProperty -Path $script:MihomoConfig.RegistryPath -Name ProxyEnable -Value 1
    Refresh-WinInetProxy
}

function Get-SystemProxyOverride {
    if ($null -eq $script:ProxyOverride) {
        if ($ProxyBypassFile) {
            $script:ProxyOverride = (Get-Content -LiteralPath $ProxyBypassFile -Raw).Trim()
            return $script:ProxyOverride
        }
        try {
            $output = & uv run --script $script:ResolveProxyBypassScript --platform windows
            if ($LASTEXITCODE -ne 0) {
                throw "uv 退出码: $LASTEXITCODE"
            }
            $script:ProxyOverride = ($output -join [Environment]::NewLine).Trim()
        }
        catch {
            throw "无法解析代理 bypass 列表（请确认已安装 uv）: $($_.Exception.Message)"
        }
    }
    return $script:ProxyOverride
}

function Sync-LocalSystemProxyOverride {
    Invoke-WithMihomoControlLock -Action {
        $proxy = Get-SystemProxySettings
        if ($proxy.Enabled -and $proxy.Server -eq $script:LocalProxyServer -and -not (Get-TunModeEnabled)) {
            Set-ItemProperty -Path $script:MihomoConfig.RegistryPath -Name ProxyOverride -Value (Get-SystemProxyOverride)
            Refresh-WinInetProxy
        }
    }
}

function ConvertFrom-ProxyEndpoint {
    param(
        [Parameter(Mandatory)]
        [string]$Server
    )

    $value = $Server.Trim()
    $separatorIndex = $value.LastIndexOf(':')
    if ($separatorIndex -lt 1) {
        throw "代理地址格式无效，应为 host:port 或 [IPv6]:port: $Server"
    }

    $serverHost = $value.Substring(0, $separatorIndex)
    if ($serverHost.StartsWith('[') -and $serverHost.EndsWith(']')) {
        $serverHost = $serverHost.Substring(1, $serverHost.Length - 2)
    }
    elseif ($serverHost.Contains(':')) {
        throw "IPv6 代理地址必须使用方括号: $Server"
    }

    if ([string]::IsNullOrWhiteSpace($serverHost)) {
        throw "代理主机不能为空: $Server"
    }

    $portText = $value.Substring($separatorIndex + 1)
    $port = 0
    if (-not [int]::TryParse($portText, [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
        throw "代理端口无效: $Server"
    }

    return [pscustomobject]@{
        Host = $serverHost
        Port = $port
    }
}

function Test-TcpEndpoint {
    param(
        [Parameter(Mandatory)]
        [string]$Server,
        [int]$TimeoutMs = 1500
    )

    $endpoint = ConvertFrom-ProxyEndpoint -Server $Server
    $client = [System.Net.Sockets.TcpClient]::new()
    $asyncResult = $null

    try {
        $asyncResult = $client.BeginConnect($endpoint.Host, $endpoint.Port, $null, $null)
        if (-not $asyncResult.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            return $false
        }

        $client.EndConnect($asyncResult) | Out-Null
        return $client.Connected
    }
    catch {
        return $false
    }
    finally {
        if ($null -ne $asyncResult) {
            $asyncResult.AsyncWaitHandle.Close()
        }
        $client.Dispose()
    }
}

function Test-LocalMihomoRunning {
    if (Test-MihomoControllerAvailable) {
        return $true
    }

    $task = Get-MihomoScheduledTask
    if ($null -ne $task -and $task.State -eq 'Running') {
        return $true
    }

    $processes = @(Get-Process -Name $script:MihomoConfig.ProcessName -ErrorAction SilentlyContinue)
    return $processes.Count -gt 0
}

function Wait-MihomoCoreStopped {
    param(
        [int]$TimeoutSec = 10
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $task = Get-MihomoScheduledTask
        $processes = @(Get-Process -Name $script:MihomoConfig.ProcessName -ErrorAction SilentlyContinue)
        if (($null -eq $task -or $task.State -ne 'Running') -and $processes.Count -eq 0) {
            return $true
        }
        Start-Sleep -Milliseconds 200
    }

    return $false
}

function Stop-LocalMihomoCore {
    $failures = [System.Collections.Generic.List[string]]::new()

    try {
        $task = Get-MihomoScheduledTask
        if ($null -ne $task -and $task.State -eq 'Running') {
            Stop-ScheduledTask -TaskName $script:MihomoConfig.TaskName
        }
    }
    catch {
        $failures.Add("停止计划任务失败: $($_.Exception.Message)")
    }

    try {
        $processes = @(Get-Process -Name $script:MihomoConfig.ProcessName -ErrorAction SilentlyContinue)
        if ($processes.Count -gt 0) {
            # 只发一次停止请求；总等待时间由 Wait-MihomoCoreStopped 统一控制。
            $processes | Stop-Process -Force -ErrorAction Stop
        }
    }
    catch {
        $failures.Add("结束残留进程失败: $($_.Exception.Message)")
    }

    if (-not (Wait-MihomoCoreStopped -TimeoutSec $script:MihomoConfig.StopTimeoutSec)) {
        $failures.Add("停止超时（$($script:MihomoConfig.StopTimeoutSec) 秒）：计划任务或进程仍在运行")
    }

    if ($failures.Count -gt 0) {
        throw ($failures -join '；')
    }
}

function Assert-LocalMihomoCoreStopped {
    if (Wait-MihomoCoreStopped -TimeoutSec $script:MihomoConfig.StopTimeoutSec) {
        return
    }

    $task = Get-MihomoScheduledTask
    $processes = @(Get-Process -Name $script:MihomoConfig.ProcessName -ErrorAction SilentlyContinue)
    $taskState = if ($null -eq $task) { 'NotFound' } else { $task.State }
    throw "计划任务或进程仍在运行: task=$taskState, processes=$($processes.Count)"
}

function Assert-MihomoTargetState {
    param(
        [Parameter(Mandatory)]
        [ValidateSet('LocalSystemProxy', 'LocalTun', 'Direct', 'RemoteProxy', 'Stopped')]
        [string]$State,
        [string]$RemoteServer
    )

    $systemProxy = Get-SystemProxySettings

    switch ($State) {
        'LocalSystemProxy' {
            if (-not $systemProxy.Enabled -or $systemProxy.Server -ne $script:LocalProxyServer) {
                throw "Windows 系统代理未指向本机出口: $($systemProxy.Server)"
            }
            if (Get-TunModeEnabled) {
                throw 'mihomo TUN 仍处于开启状态。'
            }
        }
        'LocalTun' {
            if ($systemProxy.Enabled -or $systemProxy.Server) {
                throw 'Windows 系统代理未完全关闭。'
            }
            if (-not (Get-TunModeEnabled)) {
                throw 'mihomo TUN 未开启。'
            }
        }
        'Direct' {
            if ($systemProxy.Enabled -or $systemProxy.Server) {
                throw 'Windows 系统代理未完全关闭。'
            }
            if (Get-TunModeEnabled) {
                throw 'mihomo TUN 仍处于开启状态。'
            }
        }
        'RemoteProxy' {
            if (-not $systemProxy.Enabled -or $systemProxy.Server -ne $RemoteServer) {
                throw "Windows 系统代理未指向远端出口: $($systemProxy.Server)"
            }
            Assert-LocalMihomoCoreStopped
        }
        'Stopped' {
            if ($systemProxy.Enabled -or $systemProxy.Server) {
                throw 'Windows 系统代理未完全关闭。'
            }
            Assert-LocalMihomoCoreStopped
        }
    }
}

function Invoke-MihomoTransitionStep {
    param(
        [Parameter(Mandatory)]
        [string]$Step,
        [Parameter(Mandatory)]
        [string]$IntermediateState,
        [Parameter(Mandatory)]
        [scriptblock]$Action
    )

    try {
        & $Action | Out-Null
    }
    catch {
        throw "失败步骤: $Step。当前可能状态: $IntermediateState。原始错误: $($_.Exception.Message)"
    }
}

function Set-MihomoTargetStateCore {
    param(
        [Parameter(Mandatory)]
        [ValidateSet('LocalSystemProxy', 'LocalTun', 'Direct', 'RemoteProxy', 'Stopped')]
        [string]$State,
        [string]$RemoteServer
    )

    try {
        switch ($State) {
            'LocalSystemProxy' {
                $proxyOverride = Get-SystemProxyOverride
                Invoke-MihomoTransitionStep -Step '启动并确认本机控制器' -IntermediateState '本机内核可能已启动，原代理状态可能仍在' -Action {
                    Ensure-MihomoRunning
                }
                Invoke-MihomoTransitionStep -Step '关闭本机 TUN' -IntermediateState '本机内核运行，原系统代理状态可能仍在' -Action {
                    Set-TunMode -Enable $false
                }
                Invoke-MihomoTransitionStep -Step '启用本机系统代理' -IntermediateState 'TUN 已关闭，Windows 代理可能处于部分写入或直连状态' -Action {
                    Enable-SystemProxyServer -Server $script:LocalProxyServer -ProxyOverride $proxyOverride
                }
            }
            'LocalTun' {
                Invoke-MihomoTransitionStep -Step '启动并确认本机控制器' -IntermediateState '本机内核可能已启动，原代理状态可能仍在' -Action {
                    Ensure-MihomoRunning
                }
                Invoke-MihomoTransitionStep -Step '关闭 Windows 系统代理' -IntermediateState 'Windows 代理可能处于部分关闭状态' -Action {
                    Set-SystemProxyDisabled
                }
                Invoke-MihomoTransitionStep -Step '开启本机 TUN' -IntermediateState '接近直连状态，本机内核运行但 TUN 可能仍关闭' -Action {
                    Set-TunMode -Enable $true
                }
            }
            'Direct' {
                Invoke-MihomoTransitionStep -Step '关闭 Windows 系统代理' -IntermediateState 'Windows 代理可能处于部分关闭状态' -Action {
                    Set-SystemProxyDisabled
                }
                Invoke-MihomoTransitionStep -Step '启动并确认本机控制器' -IntermediateState 'Windows 代理已关闭，本机内核可能尚未就绪' -Action {
                    Ensure-MihomoRunning
                }
                Invoke-MihomoTransitionStep -Step '关闭本机 TUN' -IntermediateState 'Windows 代理已关闭，本机 TUN 可能仍开启' -Action {
                    Set-TunMode -Enable $false
                }
            }
            'RemoteProxy' {
                if (-not (Test-TcpEndpoint -Server $RemoteServer)) {
                    throw "远端代理不可达: $RemoteServer。未修改当前状态。"
                }
                $proxyOverride = Get-SystemProxyOverride
                $controllerAvailable = Test-MihomoControllerAvailable
                $localCoreRunning = if ($controllerAvailable) {
                    $true
                }
                else {
                    Test-LocalMihomoRunning
                }

                if ($localCoreRunning -and -not $controllerAvailable) {
                    throw '本机 mihomo 似乎正在运行，但控制器不可达，无法确认 TUN 已关闭。未修改当前状态。'
                }

                if ($controllerAvailable) {
                    Invoke-MihomoTransitionStep -Step '关闭本机 TUN' -IntermediateState '远端代理尚未启用，本机 TUN 可能仍开启' -Action {
                        Set-TunMode -Enable $false
                    }
                }
                Invoke-MihomoTransitionStep -Step '启用远端系统代理' -IntermediateState '本机 TUN 已关闭，Windows 代理可能处于部分写入状态' -Action {
                    Enable-SystemProxyServer -Server $RemoteServer -ProxyOverride $proxyOverride
                }
                Invoke-MihomoTransitionStep -Step '停止本机 mihomo 内核' -IntermediateState '远端系统代理已启用，但本机内核可能仍在运行' -Action {
                    Stop-LocalMihomoCore
                }
            }
            'Stopped' {
                Invoke-MihomoTransitionStep -Step '关闭 Windows 系统代理' -IntermediateState 'Windows 代理可能处于部分关闭状态；本机内核仍在运行' -Action {
                    Set-SystemProxyDisabled
                }
                Invoke-MihomoTransitionStep -Step '停止本机 mihomo 内核' -IntermediateState 'Windows 代理已关闭，但任务或进程可能仍在运行' -Action {
                    Stop-LocalMihomoCore
                }
            }
        }

        Invoke-MihomoTransitionStep -Step '验证目标代理状态' -IntermediateState '写入步骤已完成，但最终不变量未满足' -Action {
            Assert-MihomoTargetState -State $State -RemoteServer $RemoteServer
        }
    }
    catch {
        throw "切换到 $State 失败。$($_.Exception.Message)"
    }

    if ($State -eq 'Stopped') {
        try {
            Clear-DnsClientCache
        }
        catch {
            Write-Warning "停止状态已达到，但 DNS 缓存清理失败: $($_.Exception.Message)"
        }
    }

    return $State
}

function Invoke-WithMihomoControlLock {
    param(
        [Parameter(Mandatory)]
        [scriptblock]$Action
    )

    $mutex = [System.Threading.Mutex]::new($false, $script:MihomoConfig.MutexName)
    $acquired = $false

    try {
        try {
            $acquired = $mutex.WaitOne(0)
        }
        catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
            Write-Warning '上一次代理状态切换异常退出；将从当前状态继续收敛。'
        }

        if (-not $acquired) {
            throw '另一个 mihomo 代理状态切换正在执行，请等待其完成后重试。'
        }

        return & $Action
    }
    finally {
        if ($acquired) {
            $mutex.ReleaseMutex()
        }
        $mutex.Dispose()
    }
}

function Set-MihomoTargetState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('LocalSystemProxy', 'LocalTun', 'Direct', 'RemoteProxy', 'Stopped')]
        [string]$State,
        [string]$RemoteServer
    )

    if ($State -eq 'RemoteProxy') {
        if (-not $PSBoundParameters.ContainsKey('RemoteServer') -or [string]::IsNullOrWhiteSpace($RemoteServer)) {
            throw 'RemoteProxy 必须显式提供 -RemoteServer，且不会修改当前状态。'
        }
        $RemoteServer = $RemoteServer.Trim()
        $null = ConvertFrom-ProxyEndpoint -Server $RemoteServer
    }
    elseif ($PSBoundParameters.ContainsKey('RemoteServer')) {
        throw '只有 RemoteProxy 可以使用 -RemoteServer，且不会修改当前状态。'
    }

    return Invoke-WithMihomoControlLock -Action {
        Set-MihomoTargetStateCore -State $State -RemoteServer $RemoteServer
    }
}

function Switch-MihomoLocalMode {
    [CmdletBinding()]
    param()

    return Invoke-WithMihomoControlLock -Action {
        $systemProxy = Get-SystemProxySettings
        if (-not (Test-MihomoControllerAvailable)) {
            throw '当前不是可切换的本机系统代理状态或本机 TUN 状态：mihomo 控制器不可达。请显式指定 -State。'
        }

        $tunEnabled = Get-TunModeEnabled
        $targetState = if (
            $systemProxy.Enabled -and
            $systemProxy.Server -eq $script:LocalProxyServer -and
            -not $tunEnabled
        ) {
            'LocalTun'
        }
        elseif (
            -not $systemProxy.Enabled -and
            [string]::IsNullOrEmpty($systemProxy.Server) -and
            $tunEnabled
        ) {
            'LocalSystemProxy'
        }
        else {
            throw '当前不是完整的本机系统代理状态或本机 TUN 状态。ToggleLocal 不会猜测目标，请显式指定 -State。'
        }

        Set-MihomoTargetStateCore -State $targetState
    }
}

Export-ModuleMember -Function Set-MihomoTargetState, Switch-MihomoLocalMode

# PolyFi: Ranked - one optional machine-wide floating IPv4 address.
[CmdletBinding()]
param(
    [ValidateSet('check','install','status','remove','watch','test')]
    [string]$Action = 'check',
    [string]$ProfilePath
)
$ErrorActionPreference = 'Stop'
if (!$ProfilePath) { $ProfilePath = Join-Path $PSScriptRoot 'profile.json' }
$taskName = 'PolyFi-Ranked-FloatingIPv4'
$root = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PolyFi-Ranked-FloatingIPv4'
$scriptFile = "$root\floating_ip.ps1"
$log = "$root\state.log"

function Get-IPv4Number([string]$Value) {
    $ip = [ipaddress]::Parse($Value)
    if ($ip.AddressFamily -ne 'InterNetwork' -or $ip.ToString() -cne $Value) { throw "Invalid IPv4 address $Value" }
    $bytes = $ip.GetAddressBytes()
    [array]::Reverse($bytes)
    [BitConverter]::ToUInt32($bytes,0)
}
function Read-Profile($Path) {
    $p = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json
    if ($p.prefix -isnot [int] -and $p.prefix -isnot [long]) { throw 'Expected numeric prefix' }
    if ($p.prefix -lt 8 -or $p.prefix -gt 30) { throw 'Expected prefix 8..30' }
    $size = [math]::Pow(2,32-$p.prefix)
    $base = [math]::Floor((Get-IPv4Number $p.gateway)/$size)
    if ($p.address -notmatch '^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)') { throw 'Private IPv4 required' }
    $ips = @($p.gateway,$p.address,$p.ethernet.ip,$p.wifi.ip)
    if (@($ips | Select-Object -Unique).Count -ne 4) { throw 'Addresses must be distinct' }
    foreach ($ip in $ips) {
        $n = Get-IPv4Number $ip
        if ([math]::Floor($n/$size) -ne $base -or $n%$size -in 0,($size-1)) { throw "Invalid host $ip" }
    }
    foreach ($nic in $p.ethernet,$p.wifi) {
        if ($nic.mac -notmatch '^[0-9a-f]{12}$') { throw 'Expected twelve hex digits per MAC' }
    }
    if ($p.ethernet.mac -eq $p.wifi.mac) { throw 'MACs must differ' }
    $p
}
function Get-Links($p) {
    foreach ($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        $mac = $adapter.GetPhysicalAddress().ToString()
        if ($mac -notin $p.ethernet.mac,$p.wifi.mac) { continue }
        $props = $adapter.GetIPProperties()
        $v4 = $props.GetIPv4Properties()
        if (!$v4) { continue }
        $leases = @($props.UnicastAddresses | Where-Object {
            $_.PrefixOrigin -eq 'Dhcp' -and $_.PrefixLength -eq $p.prefix -and
            $_.DuplicateAddressDetectionState -eq 'Preferred'
        } | ForEach-Object { $_.Address.ToString() })
        [pscustomobject]@{
            Index=$v4.Index; Name=$adapter.Name; Mac=$mac; Leases=$leases
            Up=($adapter.OperationalStatus -eq 'Up' -and $v4.IsDhcpEnabled)
            Gateways=@($props.GatewayAddresses | ForEach-Object { $_.Address.ToString() })
        }
    }
}
function Select-Link($p,$links) {
    foreach ($nic in $p.ethernet,$p.wifi) {
        foreach ($link in $links) {
            if ($link.Up -and $link.Mac -eq $nic.mac -and $nic.ip -in $link.Leases -and
                $p.gateway -in $link.Gateways) { return $link }
        }
    }
}

if ($Action -eq 'status') {
    if (!(Test-Path -LiteralPath "$root\profile.json")) { 'Not installed'; return }
    Get-ScheduledTask -TaskName $taskName | Select-Object TaskName,State
    if (Test-Path $log) { Get-Content $log -Tail 8 }
    $ProfilePath = "$root\profile.json"
}
if ($Action -eq 'remove') { $ProfilePath = "$root\profile.json" }
$p = Read-Profile $ProfilePath

# IP Helper uses a volatile row. Never call New-NetIPAddress or change DHCP.
if ($Action -ne 'test') {
Add-Type -TypeDefinition @"
using System;
using System.Net;
using System.Runtime.InteropServices;
using System.ComponentModel;
public static class PolyFiIp {
    [StructLayout(LayoutKind.Explicit, Size=80)]
    public struct Row {
        [FieldOffset(0)] public ushort Family;
        [FieldOffset(4)] public uint Address;
        [FieldOffset(32)] public ulong Luid;
        [FieldOffset(40)] public uint Index;
        [FieldOffset(44)] public uint Origin;
        [FieldOffset(48)] public uint Suffix;
        [FieldOffset(52)] public uint Valid;
        [FieldOffset(56)] public uint Preferred;
        [FieldOffset(60)] public byte Prefix;
        [FieldOffset(61)] public byte Skip;
        [FieldOffset(64)] public uint Dad;
        [FieldOffset(72)] public long Created;
    }
    [DllImport("iphlpapi.dll")] static extern void InitializeUnicastIpAddressEntry(out Row row);
    [DllImport("iphlpapi.dll")] static extern int GetUnicastIpAddressEntry(ref Row row);
    [DllImport("iphlpapi.dll")] static extern int CreateUnicastIpAddressEntry(ref Row row);
    [DllImport("iphlpapi.dll")] static extern int SetUnicastIpAddressEntry(ref Row row);
    [DllImport("iphlpapi.dll")] static extern int DeleteUnicastIpAddressEntry(ref Row row);
    static void Check(int code) { if(code!=0) throw new Win32Exception(code); }
    static Row Key(uint index,string address) {
        Row row;
        InitializeUnicastIpAddressEntry(out row);
        row.Family=2; row.Index=index;
        row.Address=BitConverter.ToUInt32(IPAddress.Parse(address).GetAddressBytes(),0);
        return row;
    }
    public static Row Read(uint index,string address) {
        Row row=Key(index,address);
        int result=GetUnicastIpAddressEntry(ref row);
        if(result==1168) return new Row();
        Check(result);
        return row;
    }
    public static void Add(uint index,string address,byte prefix) {
        Row row=Key(index,address);
        row.Prefix=prefix; row.Skip=1;
        row.Origin=row.Suffix=1;
        row.Valid=row.Preferred=120;
        Check(CreateUnicastIpAddressEntry(ref row));
    }
    public static void Refresh(Row row) {
        row.Valid=row.Preferred=120;
        Check(SetUnicastIpAddressEntry(ref row));
    }
    public static void Drop(Row row) { Check(DeleteUnicastIpAddressEntry(ref row)); }
}
"@
}
function Write-State([string]$Message) {
    if ($script:lastMessage -ne $Message) {
        if ((Test-Path $log) -and (Get-Item $log).Length -gt 131072) {
            Move-Item $log "$log.old" -Force
        }
        Add-Content $log "$(Get-Date -Format s) $Message"
        $script:lastMessage = $Message
    }
}
function Sync-Address($p,[switch]$Clear) {
    $links = @(Get-Links $p)
    $target = if (!$Clear) { Select-Link $p $links }
    $found = $false
    foreach ($link in $links) {
        $r = [PolyFiIp]::Read($link.Index,$p.address)
        if (!$r.Family) { continue }
        if ($r.Skip -ne 1 -or $r.Origin -ne 1 -or $r.Prefix -ne $p.prefix -or $r.Valid -gt 120) {
            throw "Unmanaged address on $($link.Name). Refusing to touch it."
        }
        if (!$target -or $link.Index -ne $target.Index) {
            [PolyFiIp]::Drop($r)
            continue
        }
        $found = $true
        if ($r.Dad -eq 2) {
            [PolyFiIp]::Drop($r)
            throw 'Duplicate IP detected. Check LAN ownership before restarting.'
        }
        if ($r.Dad -ne 4) { Write-State "Waiting for address verification on $($link.Name)"; continue }
        if ($r.Valid -lt 75 -or (Get-Date) -ge $script:renewAt) {
            [PolyFiIp]::Refresh($r)
            $script:renewAt = (Get-Date).AddSeconds(40)
        }
        Write-State "Active $($p.address) on $($link.Name)"
    }
    if (!$target) { Write-State 'Idle - no eligible adapter'; return }
    if (!$found) {
        [PolyFiIp]::Add($target.Index,$p.address,$p.prefix)
        $script:renewAt = (Get-Date).AddSeconds(40)
        Write-State "Requested $($p.address) on $($target.Name)"
    }
}
if ($Action -eq 'test') { return }
if ($Action -in 'check','status','install') {
    $links = @(Get-Links $p)
    $chosen = Select-Link $p $links
    $links | Format-Table Name,Index,Up,Mac,Leases,Gateways | Out-Host
    "Preferred adapter: $($chosen.Name) / floating IPv4: $($p.address)"
    foreach ($link in $links) {
        $row = [PolyFiIp]::Read($link.Index,$p.address)
        if ($row.Family) { "$($link.Name): DAD=$($row.Dad) (4=preferred), lifetime=$($row.Valid)s" }
    }
    if ($Action -ne 'install') { return }
    if (!$chosen) { throw 'No eligible home connection' }
    if (Get-NetIPAddress -AddressFamily IPv4 | Where-Object IPAddress -eq $p.address) { throw 'Address already configured' }
}
if (!([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run from an administrator terminal.' }
if ($Action -eq 'watch') {
    $script:renewAt = Get-Date
    while ($true) {
        try { Sync-Address $p }
        catch {
            Write-State "Error: $_"
            if ("$_" -match 'Duplicate IP') {
                return
            }
            Start-Sleep 8
        }
        Start-Sleep 2
    }
}
if ($Action -eq 'remove') {
    $task = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
    if ($task) {
        if ($task.Actions.Arguments -notlike "*$scriptFile*") { throw 'Unexpected task definition' }
        Disable-ScheduledTask -InputObject $task | Out-Null
        Stop-ScheduledTask -InputObject $task
        Start-Sleep 2
        Unregister-ScheduledTask -InputObject $task -Confirm:$false
    }
    Sync-Address $p -Clear
    foreach ($name in 'state.log','state.log.old','profile.json','floating_ip.ps1') {
        if (Test-Path -LiteralPath "$root\$name") { Remove-Item -LiteralPath "$root\$name" }
    }
    [IO.Directory]::Delete($root)
    'Removed PolyFi floating IPv4.'
    return
}
if ((Test-Path $root) -or (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)) {
    throw 'Existing installation or task. Check status before removing.'
}
$null = New-Item -ItemType Directory -Path $root
$registered = $false
try {
    Copy-Item -LiteralPath $PSCommandPath -Destination $scriptFile
    $p | ConvertTo-Json | Set-Content -Encoding UTF8 "$root\profile.json"
    $exe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $argsText = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $scriptFile + '" -Action watch'
    $a = New-ScheduledTaskAction -Execute $exe -Argument $argsText -WorkingDirectory $root
    $t = New-ScheduledTaskTrigger -AtStartup
    $s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([timespan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $taskName -Action $a -Trigger $t -Settings $s -User SYSTEM -RunLevel Highest | Out-Null
    $registered = $true
    Start-ScheduledTask -TaskName $taskName
    for ($i=0; $i -lt 15; $i++) {
        Start-Sleep 1
        $row = [PolyFiIp]::Read($chosen.Index,$p.address)
        if ($row.Dad -eq 4 -and (Select-Link $p @(Get-Links $p)).Index -eq $chosen.Index) {
            "Verified $($p.address) on $($chosen.Name) with DHCP retained."
            return
        }
    }
    if (Test-Path $log) { Get-Content $log -Tail 6 }
    throw 'Windows did not confirm the address and DHCP lease within 15 seconds.'
} catch {
    $failure = $_
    if ($registered) {
        Disable-ScheduledTask -TaskName $taskName | Out-Null
        Stop-ScheduledTask -TaskName $taskName
        Start-Sleep 2
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Sync-Address $p -Clear
    }
    foreach ($name in 'state.log','state.log.old','profile.json','floating_ip.ps1') {
        if (Test-Path -LiteralPath "$root\$name") { Remove-Item -LiteralPath "$root\$name" }
    }
    [IO.Directory]::Delete($root)
    throw $failure
}

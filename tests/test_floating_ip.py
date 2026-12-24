"""Exercise the floating IP command without modifying Windows addresses."""
import os
from pathlib import Path
import subprocess
import sys

import pytest

from wifi_pref_manager import app


@pytest.mark.parametrize('bundled', [False, True])
def test_cli(tmp_path, monkeypatch, bundled):
    if bundled:
        monkeypatch.setattr(app, '__file__', str(tmp_path / 'app.py'))
    profile = tmp_path / 'test profile.json'
    profile.write_text('{}')
    monkeypatch.setenv('SystemRoot', 'Windows')
    application = app.Application()
    calls = []

    def run(command, check):
        calls.append(command)
        return subprocess.CompletedProcess(command, 7)

    monkeypatch.setattr(app.subprocess, 'run', run)
    assert application.run(['windows', 'floating-ip', 'check', '--profile', str(profile)]) == 7
    assert calls[0][-4:] == ['-Action', 'check', '-ProfilePath', str(profile.resolve())]
    assert Path(calls[0][-5]).is_file()
    with pytest.raises(SystemExit):
        application.run(['windows', 'floating-ip', 'install'])
    assert len(calls) == 1


@pytest.mark.skipif(sys.platform != 'win32', reason='Windows PowerShell integration')
def test_simulated_failover(tmp_path):
    script = Path(app.__file__).with_name('floating_ip.ps1')
    profile = tmp_path / 'profile.json'
    profile.write_text('''{
        "address":"10.0.0.10", "prefix":24, "gateway":"10.0.0.1",
        "ethernet":{"mac":"000000000001","ip":"10.0.0.2"},
        "wifi":{"mac":"000000000002","ip":"10.0.0.3"}
    }''')
    env = dict(os.environ, WORKER=str(script), NETWORK_PROFILE=str(profile))
    subprocess.run([
        'powershell.exe', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-Command', """
        . $env:WORKER test $env:NETWORK_PROFILE
        Add-Type -TypeDefinition @"
public class PolyFiIp {
    public static uint active=0, dad=4, skip=1, renewals=0;
    public uint Family=2, Origin=1, Valid=100, Prefix=24, Skip=skip, Dad=dad;
    public static PolyFiIp Read(uint index, string ip) {return index==active ? new PolyFiIp() : null;}
    public static void Drop(PolyFiIp row) {active=0;}
    public static void Add(uint index,string ip,int prefix) {
        if(active!=0) throw new System.Exception("two owners");
        active=index;
    }
    public static void Refresh(PolyFiIp row) {renewals++;}
}
"@
        function Write-State($Message) {}
        function Get-Links($p) { $lan; $wifi }
        $lan=@{Index=1; Mac=$p.ethernet.mac; Leases=@('10.0.0.2'); Up=$true; Gateways=@($p.gateway)}
        $wifi=@{Index=2; Mac=$p.wifi.mac; Leases=@('10.0.0.3'); Up=$true; Gateways=@($p.gateway)}
        function Expect($expected) {
            Sync-Address $p
            if ([PolyFiIp]::active -ne $expected) { throw "Expected $expected" }
        }
        Expect 1
        $script:renewAt=(Get-Date).AddMinutes(-1)
        Expect 1
        if ([PolyFiIp]::renewals -ne 1) {throw 'missing renewal'}
        $lan.Up=$false
        Expect 2
        $wifi.Gateways=@('10.0.0.9')
        Expect 0
        $wifi.Gateways=@($p.gateway)
        $wifi.Leases=@('10.0.0.9')
        Expect 0
        $lan.Up=$true
        Expect 1
        [PolyFiIp]::skip=0
        try { Expect 1; throw 'accepted foreign address' } catch { if ("$_" -notmatch 'Unmanaged') {throw} }
        [PolyFiIp]::skip=1
        [PolyFiIp]::dad=2
        try { Expect 1; throw 'accepted duplicate' } catch { if ("$_" -notmatch 'Duplicate IP') {throw} }
        if ([PolyFiIp]::active) { throw 'duplicate not removed' }
        [PolyFiIp]::dad=4
        Expect 1
        Sync-Address $p -Clear
        if ([PolyFiIp]::active) { throw 'cleanup failed' }
        """
    ], env=env, check=True, timeout=35)

#requires -Version 5.1
<#
.SYNOPSIS
    Experimental bootstrap for Sengled hubs that currently boot Bank2.

.DESCRIPTION
    If Bank1 is already active, this script simply launches the normal reclaim.
    If Bank2 is active, it first makes a byte-for-byte stock bootstrap copy of
    the currently running Bank2 firmware into inactive Bank1, preserving the
    original Bank1 0x30000-byte kernel prefix and advancing the bank mark by one.
    It writes Bank1 rootfs first and kernel last, verifies both writes, reboots,
    requires /proc/bootbank=1, then launches a temporary patched copy of the
    normal reclaim controller so the final reclaimed image is still Bank2.

    This is intentionally experimental. A complete 8 MiB flash backup is saved
    before any Bank1 write.
#>

[CmdletBinding()]
param(
    [string]$Hub,
    [ValidateRange(1024,65535)][int]$TftpPort = 6969,
    [switch]$SkipCoordinator,
    [switch]$ForceCoordinator,
    [switch]$NoReboot,
    [switch]$KeepWork
)

$ErrorActionPreference = 'Stop'
$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$Payload = Join-Path $ScriptRoot 'payload'
$Lib = Join-Path $ScriptRoot 'lib'
$Cache = Join-Path $ScriptRoot 'cache'
New-Item -ItemType Directory -Force -Path $Cache | Out-Null

function Write-Step([string]$Text) { Write-Host ''; Write-Host ('=== {0} ===' -f $Text) -ForegroundColor Cyan }
function Write-Ok([string]$Text) { Write-Host ('[OK] {0}' -f $Text) -ForegroundColor Green }
function Write-Warn([string]$Text) { Write-Host ('[!] {0}' -f $Text) -ForegroundColor Yellow }

function Test-Administrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object -TypeName Security.Principal.WindowsPrincipal -ArgumentList $id
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-TcpPort([string]$ComputerName,[int]$Port,[int]$TimeoutMs=700) {
    $client = New-Object Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($ComputerName,$Port,$null,$null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs,$false)) { return $false }
        $client.EndConnect($iar); return $client.Connected
    } catch { return $false } finally { $client.Dispose() }
}

function Wait-TcpPort([string]$ComputerName,[int]$Port,[int]$TimeoutSeconds,[string]$Label) {
    $until = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $until) {
        if (Test-TcpPort $ComputerName $Port 700) { Write-Ok "$Label is online at ${ComputerName}:$Port"; return }
        Start-Sleep -Seconds 2
    }
    throw "Timed out waiting for $Label at ${ComputerName}:$Port"
}

function Resolve-HubAddress([string]$Requested) {
    if (-not $Requested) { $Requested = Read-Host 'Enter Sengled hub IPv4 address' }
    $parsed = $null
    if (-not [Net.IPAddress]::TryParse($Requested.Trim(),[ref]$parsed) -or $parsed.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
        throw "Invalid hub IPv4 address: $Requested"
    }
    $address = $parsed.ToString()
    if (-not (Test-TcpPort $address 8686 1200) -and -not (Test-TcpPort $address 23 1200)) {
        throw "Hub $address is not reachable on TCP/8686 or TCP/23"
    }
    return $address
}

function Invoke-SengledAT([string]$ComputerName,[string[]]$Commands) {
    $client = New-Object Net.Sockets.TcpClient
    $stream = $null
    try {
        $client.ReceiveTimeout=500; $client.SendTimeout=3000; $client.Connect($ComputerName,8686)
        $stream=$client.GetStream()
        foreach ($command in $Commands) {
            Write-Host "AT backdoor: $command" -ForegroundColor DarkGray
            $bytes=[Text.Encoding]::ASCII.GetBytes($command+"`r`n"); $stream.Write($bytes,0,$bytes.Length); $stream.Flush()
            $reply=New-Object Text.StringBuilder; $deadline=[DateTime]::UtcNow.AddSeconds(4); $buffer=New-Object byte[] 4096
            while ([DateTime]::UtcNow -lt $deadline) {
                while ($stream.DataAvailable) {
                    $n=$stream.Read($buffer,0,$buffer.Length); if ($n -le 0) { break }
                    [void]$reply.Append([Text.Encoding]::ASCII.GetString($buffer,0,$n))
                }
                $text=$reply.ToString(); if ($text -match ':OK' -or $text -match ':FAIL') { break }
                Start-Sleep -Milliseconds 80
            }
            $text=$reply.ToString().Trim()
            if ($text -match ':FAIL') { throw "Hub rejected $command : $text" }
            if ($text -notmatch ':OK') { throw "Unexpected/no response to $command : $text" }
        }
    } finally { if ($stream) { $stream.Dispose() }; $client.Dispose() }
}

function Get-LocalIPv4ForRemote([string]$Remote) {
    $u=New-Object Net.Sockets.UdpClient
    try { $u.Connect($Remote,9); return ([Net.IPEndPoint]$u.Client.LocalEndPoint).Address.ToString() } finally { $u.Dispose() }
}

function Invoke-HubCommand {
    param([Parameter(Mandatory)][SengledReclaim.TelnetShell]$Shell,[Parameter(Mandatory)][string]$Command,[int]$TimeoutSeconds=30,[switch]$AllowFailure,[switch]$Quiet)
    $r=$Shell.Run($Command,$TimeoutSeconds*1000)
    if (-not $Quiet -and $r.Output) { Write-Host $r.Output -ForegroundColor DarkGray }
    if (-not $AllowFailure -and $r.ExitCode -ne 0) { throw "Hub command failed (rc=$($r.ExitCode)): $Command`n$($r.Output)" }
    return $r
}

function Connect-HubShell([string]$ComputerName,[int]$Attempts=5,[int]$DelaySeconds=2) {
    $last=$null
    for ($i=1;$i -le $Attempts;$i++) {
        $candidate=$null
        try {
            $candidate=New-Object -TypeName SengledReclaim.TelnetShell -ArgumentList @($ComputerName,23)
            $candidate.Connect(5000); Start-Sleep -Milliseconds 750; $candidate.SendRawLine(''); Start-Sleep -Milliseconds 350
            $p=$candidate.Run('echo __SENGLED_SHELL_READY__',7000)
            if ($p.ExitCode -ne 0 -or $p.Output -notmatch '__SENGLED_SHELL_READY__') { throw 'Telnet readiness probe failed' }
            Write-Ok "telnet command shell is responsive at ${ComputerName}:23"; return $candidate
        } catch { $last=$_.Exception; if ($candidate) { try{$candidate.Dispose()}catch{} }; if ($i -lt $Attempts){Start-Sleep -Seconds $DelaySeconds} }
    }
    throw "Hub shell did not become command-responsive: $($last.Message)"
}

function Ensure-HubShell([string]$ComputerName) {
    try { return Connect-HubShell $ComputerName 1 0 } catch { }
    Wait-TcpPort $ComputerName 8686 60 'stock debug service'
    Invoke-SengledAT $ComputerName @('AT+START_TELNETD=1'); Start-Sleep -Seconds 2
    return Connect-HubShell $ComputerName 8 2
}

function Send-FileToHub($Shell,[string]$LocalPath,[string]$HubPath,[string]$RemoteName,[string]$TftpRoot,[string]$PcIp,[int]$Port) {
    Copy-Item -Force -LiteralPath $LocalPath -Destination (Join-Path $TftpRoot $RemoteName)
    Invoke-HubCommand $Shell "tftp -g -r $RemoteName -l $HubPath $PcIp $Port" 180 -Quiet | Out-Null
    $expected=(Get-Item -LiteralPath $LocalPath).Length
    $r=Invoke-HubCommand $Shell "wc -c $HubPath" 20 -Quiet
    if ($r.Output -notmatch [Regex]::Escape([string]$expected)) { throw "Hub file size check failed for $HubPath" }
    Write-Ok "Transferred $RemoteName ($expected bytes)"
}

function Receive-FileFromHub($Shell,[string]$HubPath,[string]$RemoteName,[string]$TftpRoot,[string]$Destination,[long]$Expected,[string]$PcIp,[int]$Port) {
    $serverFile=Join-Path $TftpRoot $RemoteName
    Remove-Item -Force -ErrorAction SilentlyContinue $serverFile,($serverFile+'.part')
    Invoke-HubCommand $Shell "tftp -p -l $HubPath -r $RemoteName $PcIp $Port" 300 -Quiet | Out-Null
    $deadline=[DateTime]::UtcNow.AddSeconds(5)
    while (-not (Test-Path $serverFile) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 20 }
    if (-not (Test-Path $serverFile)) { throw "TFTP upload did not commit $RemoteName" }
    if ((Get-Item $serverFile).Length -ne $Expected) { throw "Backup $RemoteName size mismatch" }
    Copy-Item -Force $serverFile $Destination; Write-Ok "Backed up $RemoteName ($Expected bytes)"
}

function Install-HubExecutable($Shell,[string]$LocalPath,[string]$Name,[string]$TftpRoot,[string]$PcIp,[int]$Port) {
    $dat="/tmp/$Name.dat"; $exe="/tmp/$Name"
    Send-FileToHub $Shell $LocalPath $dat $Name $TftpRoot $PcIp $Port
    $r=Invoke-HubCommand $Shell "cp /bin/busybox $exe && cat $dat > $exe && rm -f $dat && ls -l $exe" 30 -Quiet
    if ($r.Output -notmatch 'rwx') { throw "Executable bootstrap failed for $Name" }
    return $exe
}

function Get-GitBlobSha1([string]$Path) {
    [byte[]]$data=[IO.File]::ReadAllBytes($Path); [byte[]]$header=[Text.Encoding]::ASCII.GetBytes("blob $($data.Length)`0")
    $ms=New-Object IO.MemoryStream
    try { $ms.Write($header,0,$header.Length);$ms.Write($data,0,$data.Length);$ms.Position=0;$sha=[Security.Cryptography.SHA1]::Create();try{$h=$sha.ComputeHash($ms)}finally{$sha.Dispose()} } finally {$ms.Dispose()}
    return (-join ($h|ForEach-Object{$_.ToString('x2')}))
}

function Backup-AllFlash($Shell,[string]$BackupDir,[string]$TftpRoot,[string]$PcIp,[int]$Port) {
    New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
    $parts=@(
        @('/dev/mtdblock0','mtd0-bank1-kernel.bin',0x130000),
        @('/dev/mtdblock1','mtd1-bank1-rootfs.bin',0x2D0000),
        @('/dev/mtdblock2','mtd2-bank2-kernel.bin',0x130000),
        @('/dev/mtdblock3','mtd3-bank2-rootfs.bin',0x2D0000)
    )
    foreach($p in $parts){Receive-FileFromHub $Shell $p[0] $p[1] $TftpRoot (Join-Path $BackupDir $p[1]) $p[2] $PcIp $Port}
    $full=Join-Path $BackupDir 'fullflash-8mb.bin';$out=[IO.File]::Create($full)
    try{foreach($p in $parts){$s=[IO.File]::OpenRead((Join-Path $BackupDir $p[1]));try{$s.CopyTo($out)}finally{$s.Dispose()}}}finally{$out.Dispose()}
    if((Get-Item $full).Length -ne 0x800000){throw 'Assembled full flash backup is not 8 MiB'}
    Get-ChildItem $BackupDir -Filter '*.bin'|ForEach-Object{(Get-FileHash -Algorithm SHA256 $_.FullName).Hash.ToLowerInvariant()+'  '+$_.Name}|Set-Content -Encoding ASCII (Join-Path $BackupDir 'BACKUP-SHA256.txt')
}

function Write-And-VerifyBank1($Shell,[string]$Flasher,[string]$Image,[string]$HubPath,[string]$Sentinel,[string]$Label,[string]$TftpRoot,[string]$PcIp,[int]$Port,[int]$Timeout) {
    Send-FileToHub $Shell $Image $HubPath ([IO.Path]::GetFileName($Image)) $TftpRoot $PcIp $Port
    Invoke-HubCommand $Shell "echo 1 > $Sentinel" 10 -Quiet|Out-Null
    try{$r=Invoke-HubCommand $Shell $Flasher $Timeout -AllowFailure -Quiet;Write-Host $r.Output -ForegroundColor DarkGray;if($r.ExitCode-ne 0 -or $r.Output-notmatch 'VERIFY: PASS'){throw "$Label flash/verify failed"}}finally{Invoke-HubCommand $Shell "rm -f $Sentinel" 10 -AllowFailure -Quiet|Out-Null}
    Write-Ok "$Label written and byte-for-byte verified"
}

function Invoke-NormalReclaim([string]$HubAddress) {
    $source=Join-Path $ScriptRoot 'Reclaim-SengledHub.ps1'
    $temp=Join-Path $ScriptRoot '.Reclaim-SengledHub-bank-normalized.tmp.ps1'
    $text=Get-Content -Raw -LiteralPath $source
    $needle="Add-Type -Path `$support"
    $replacement="Add-Type -Path `$support`r`n    Add-Type -Path (Join-Path `$Lib 'BankNormalizationSupport.cs')"
    if($text.IndexOf($needle,[StringComparison]::Ordinal)-lt 0){throw 'Could not patch Add-Type hook in reclaim controller'}
    $text=$text.Replace($needle,$replacement)
    $text=$text.Replace('[SengledReclaim.ImageBuilder]::BuildKernel($bank1Kernel,$bank2Kernel,$outKernel)','[SengledReclaim.BankNormalizationSupport]::BuildKernelFromSource($bank1Kernel,$bank2Kernel,$outKernel)')
    $text=$text.Replace('[SengledReclaim.ImageBuilder]::Verify($outKernel,$outRoot)','[SengledReclaim.BankNormalizationSupport]::Verify($outKernel,$outRoot)')
    Set-Content -Encoding UTF8 -LiteralPath $temp -Value $text
    try {
        $args=@('-NoProfile','-ExecutionPolicy','Bypass','-File',$temp,'-Hub',$HubAddress,'-TftpPort',[string]$TftpPort)
        if($SkipCoordinator){$args+='-SkipCoordinator'};if($ForceCoordinator){$args+='-ForceCoordinator'};if($NoReboot){$args+='-NoReboot'};if($KeepWork){$args+='-KeepWork'}
        & powershell.exe @args
        if($LASTEXITCODE-ne 0){throw "Normal reclaim controller exited with code $LASTEXITCODE"}
    } finally { Remove-Item -Force -ErrorAction SilentlyContinue $temp }
}

if(-not(Test-Administrator)){throw 'Run from an elevated Windows PowerShell session.'}
$Hub=Resolve-HubAddress $Hub
Add-Type -Path (Join-Path $Lib 'ReclaimSupport.cs')
Add-Type -Path (Join-Path $Lib 'BankNormalizationSupport.cs')

$shell=$null;$tftp=$null;$firewallRule="Sengled Reclaim Normalize TFTP $TftpPort";$runDir=$null
try {
    $shell=Ensure-HubShell $Hub
    $boot=Invoke-HubCommand $shell 'cat /proc/bootbank' 15 -Quiet
    if($boot.Output -match '(?m)^1\s*$'){
        Write-Ok 'Bank1 is already active; no normalization is needed.'
        $shell.Dispose();$shell=$null
        Invoke-NormalReclaim $Hub
        return
    }
    if($boot.Output -notmatch '(?m)^2\s*$'){throw "Unexpected /proc/bootbank output: $($boot.Output)"}

    Write-Warn 'Bank2 is active. Experimental normalization to Bank1 is required before the final Bank2 reclaim.'
    $dual=Invoke-HubCommand $shell 'flash get DUALBANK_ENABLED' 15 -Quiet
    if($dual.Output-notmatch 'DUALBANK_ENABLED=1'){throw 'DUALBANK_ENABLED is not 1'}
    $mtd=Invoke-HubCommand $shell 'cat /proc/mtd' 15 -Quiet
    foreach($n in @('mtd0: 00130000','mtd1: 002d0000','mtd2: 00130000','mtd3: 002d0000')){if($mtd.Output.ToLowerInvariant()-notmatch[Regex]::Escape($n)){throw "Unexpected MTD layout; missing $n"}}

    $stamp=(Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
    $runDir=Join-Path $ScriptRoot ("output\{0}-{1}-bank-normalize" -f ($Hub-replace'[^0-9A-Za-z.-]','_'),$stamp)
    $backupDir=Join-Path $runDir 'backup';$buildDir=Join-Path $runDir 'build';$tftpRoot=Join-Path $runDir 'tftp'
    New-Item -ItemType Directory -Force -Path $backupDir,$buildDir,$tftpRoot|Out-Null
    $pcIp=Get-LocalIPv4ForRemote $Hub
    & netsh advfirewall firewall delete rule name="$firewallRule" 2>$null|Out-Null
    & netsh advfirewall firewall add rule name="$firewallRule" dir=in action=allow protocol=UDP localport=$TftpPort|Out-Null
    $tftp=New-Object -TypeName SengledReclaim.TftpServer -ArgumentList @($tftpRoot,$TftpPort);$tftp.Start()

    Write-Step 'Backing up all four flash partitions before Bank1 normalization'
    Backup-AllFlash $shell $backupDir $tftpRoot $pcIp $TftpPort

    $sourceKernel=Join-Path $backupDir 'mtd2-bank2-kernel.bin';$targetKernel=Join-Path $backupDir 'mtd0-bank1-kernel.bin'
    $bootstrapKernel=Join-Path $buildDir 'mtd0-bank1-kernel-bootstrap.bin';$bootstrapRoot=Join-Path $buildDir 'mtd1-bank1-rootfs-bootstrap.bin'
    Copy-Item -Force (Join-Path $backupDir 'mtd3-bank2-rootfs.bin') $bootstrapRoot
    Write-Host ([SengledReclaim.BankNormalizationSupport]::BuildKernelFromSource($sourceKernel,$targetKernel,$bootstrapKernel)) -ForegroundColor DarkGray

    $mirror=Join-Path $Cache 'mirror-flash-bank1-safe-v1'
    $mirrorUrl='https://raw.githubusercontent.com/lostallmymoney/sengled-hub-reclaim-ubuntu/405e5af6cf04e981cdb1c98455aa497554852964/payload/mirror-flash-bank1-safe-v1'
    $mirrorBlob='10160649e11ad69beee166510fad694715b50578'
    if(-not(Test-Path $mirror) -or (Get-GitBlobSha1 $mirror)-ne $mirrorBlob){Invoke-WebRequest -UseBasicParsing -Uri $mirrorUrl -OutFile $mirror}
    if((Get-GitBlobSha1 $mirror)-ne $mirrorBlob){throw 'Downloaded mirror Bank1 flasher Git blob SHA-1 mismatch'}
    $flasher=Install-HubExecutable $shell $mirror 'mirror-flash-bank1-safe-v1' $tftpRoot $pcIp $TftpPort
    $probe=Invoke-HubCommand $shell $flasher 30 -AllowFailure -Quiet;Write-Host $probe.Output -ForegroundColor DarkGray
    if($probe.Output-notmatch 'ACTIVE BOOT BANK REPORTS: 2' -or $probe.Output-notmatch 'mtdblock0.*OK' -or $probe.Output-notmatch 'mtdblock1.*OK'){throw 'Mirror flasher read-only probe did not match Bank2-active layout'}

    Write-Host '';Write-Warn 'EXPERIMENTAL: this will overwrite inactive Bank1 with a stock bootstrap copied from the currently running Bank2.'
    Write-Host "Backup is saved at: $backupDir" -ForegroundColor White
    $answer=Read-Host 'Type NORMALIZE to write Bank1 and continue'
    if($answer-cne 'NORMALIZE'){throw 'Cancelled by user'}

    Write-And-VerifyBank1 $shell $flasher $bootstrapRoot '/tmp/mtd1-bank1-rootfs-reclaimed.bin' '/tmp/FLASH_BANK1_ROOTFS_NOW' 'Bank1 bootstrap rootfs' $tftpRoot $pcIp $TftpPort 420
    Write-And-VerifyBank1 $shell $flasher $bootstrapKernel '/tmp/mtd0-bank1-kernel-reclaimed.bin' '/tmp/FLASH_BANK1_KERNEL_NOW' 'Bank1 bootstrap kernel' $tftpRoot $pcIp $TftpPort 300
    $still=Invoke-HubCommand $shell 'cat /proc/bootbank' 10 -Quiet
    if($still.Output-notmatch '(?m)^2\s*$'){throw 'Active bank changed before reboot; refusing to continue'}

    Write-Step 'Rebooting into normalized Bank1'
    $shell.SendRawLine('reboot');$shell.Dispose();$shell=$null;Start-Sleep -Seconds 5
    Wait-TcpPort $Hub 8686 90 'stock debug service after normalization'
    Invoke-SengledAT $Hub @('AT+START_TELNETD=1');Start-Sleep -Seconds 2
    $shell=Connect-HubShell $Hub 12 3
    $now=Invoke-HubCommand $shell 'cat /proc/bootbank' 15 -Quiet
    if($now.Output-notmatch '(?m)^1\s*$'){throw "Normalization reboot did not enter Bank1: $($now.Output)"}
    Write-Ok 'Normalization succeeded: Bank1 is active and Bank2 remains untouched.'
    $shell.Dispose();$shell=$null
    $tftp.Stop();$tftp=$null
    & netsh advfirewall firewall delete rule name="$firewallRule" 2>$null|Out-Null

    Write-Step 'Continuing with normal Bank2 reclaim using dynamic next-bank mark'
    Invoke-NormalReclaim $Hub
}
finally {
    if($shell){try{$shell.Dispose()}catch{}}
    if($tftp){try{$tftp.Stop()}catch{}}
    try{& netsh advfirewall firewall delete rule name="$firewallRule" 2>$null|Out-Null}catch{}
    if(-not$KeepWork -and $runDir){try{Remove-Item -Recurse -Force -ErrorAction SilentlyContinue (Join-Path $runDir 'tftp')}catch{}}
}

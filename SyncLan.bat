@echo off
chcp 65001 >nul
title SyncLan Service Launcher
set "SYNCLAN_DIR=%~dp0"
set "SYNCLAN_BAT=%~f0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand JABwAD0AJABlAG4AdgA6AFMAWQBOAEMATABBAE4AXwBCAEEAVAA7ACQAcwA9AFsASQBPAC4ARgBpAGwAZQBdADoAOgBSAGUAYQBkAEEAbABsAFQAZQB4AHQAKAAkAHAALABbAFQAZQB4AHQALgBFAG4AYwBvAGQAaQBuAGcAXQA6ADoAVQBUAEYAOAApADsAJABjAD0AJABzAC4AUwB1AGIAcwB0AHIAaQBuAGcAKAAkAHMALgBJAG4AZABlAHgATwBmACgAJwAjAF8AXwBQAFMAXwBTAFQAQQBSAFQAXwBfACcAKQArADEAMwApADsAJgAgACgAWwBTAGMAcgBpAHAAdABCAGwAbwBjAGsAXQA6ADoAQwByAGUAYQB0AGUAKAAkAGMAKQApAA==
exit /b
#__PS_START__
$ErrorActionPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
try { [Console]::WindowWidth = 160 } catch {}
$sw = [Diagnostics.Stopwatch]::StartNew()
$script:Base = $env:SYNCLAN_DIR
$script:Stopping = $false
$script:Devices = @{}
$script:Messages = New-Object System.Collections.Generic.List[object]
$script:MsgSeq = 0
$script:Files = @{}
$script:FileSeq = 0
$script:Groups = @{}
$script:GroupSeq = 0
$script:AccountFile = Join-Path $script:Base 'accounts.json'
# 防刷号：每 IP 注册上限与冷却（内存态，重启清零）
$script:RegByIp = @{}
$script:MaxRegsPerIp = 3
$script:RegCooldownSec = 60
$script:Accounts = @{}
$script:Tokens = @{}
$script:SseClients = New-Object System.Collections.Generic.List[object]
$script:Listener = $null
$script:HtmlBytes = $null
$script:LastLog = @{}

function W([string]$msg) {
    $t = (Get-Date).ToString('HH:mm:ss.fff')
    $ms = $sw.ElapsedMilliseconds.ToString('00000000')
    [Console]::WriteLine("[$t | +${ms}ms] $msg")
}

# 聊天记录：写入服务端目录下「聊天记录」文件夹，按表分 SQL 明文文件
$script:ChatLogDir = Join-Path $script:Base '聊天记录'
try { if (-not (Test-Path $script:ChatLogDir)) { New-Item -ItemType Directory -Path $script:ChatLogDir -Force | Out-Null } } catch {}
function Sql-Q([string]$v) { if ($null -eq $v) { $v = '' }; return "'" + ($v -replace "'", "''") + "'" }
function Log-SQL([string]$table, [string]$sql) {
    try {
        $f = Join-Path $script:ChatLogDir ($table + '.sql')
        if (-not (Test-Path $f)) { [IO.File]::AppendAllText($f, '-- 同学聊天室 SQL 明文记录（表 ' + $table + '）' + "`r`n", [Text.Encoding]::UTF8) }
        [IO.File]::AppendAllText($f, (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff') + '  ' + $sql + "`r`n", [Text.Encoding]::UTF8)
    } catch {}
}

# 解析 SQL VALUES 字段串（支持 '' 转义与 N'...' 前缀）
function Parse-SqlRow([string]$s) {
    $vals = @(); $cur = ''; $inStr = $false; $i = 0
    while ($i -lt $s.Length) {
        $ch = $s[$i]
        if ($inStr) {
            if ($ch -eq "'") {
                if ($i + 1 -lt $s.Length -and $s[$i + 1] -eq "'") { $cur += "'"; $i += 2; continue }
                $inStr = $false; $i++; continue
            }
            $cur += $ch; $i++
        } else {
            if ($ch -eq "'") { if ($cur -eq 'N') { $cur = '' }; $inStr = $true; $i++; continue }
            if ($ch -eq ',') { $vals += $cur.Trim(); $cur = ''; $i++; continue }
            $cur += $ch; $i++
        }
    }
    $vals += $cur.Trim()
    return $vals
}

# 启动时把 SQL 明文聊天记录回放进内存（消息/群/成员/群消息）
function Restore-ChatLog {
    $mCnt = 0; $gCnt = 0; $gmCnt = 0; $memCnt = 0
    try {
        $mf = Join-Path $script:ChatLogDir 'messages.sql'
        if (Test-Path $mf) {
            foreach ($line in [IO.File]::ReadAllLines($mf, [Text.Encoding]::UTF8)) {
                if ($line -notlike '*INSERT INTO messages (*') { continue }
                $rowTs = Get-Date
                try { $rowTs = [DateTime]::ParseExact($line.Substring(0, 23).Trim(), 'yyyy-MM-dd HH:mm:ss.fff', $null) } catch {}
                $v = ($line -replace '^.*VALUES \(', '') -replace '\);\s*$', ''
                $f = Parse-SqlRow $v
                if ($f.Count -ge 7 -and $f[0] -match '^m\d+$') {
                    $script:MsgSeq++
                    [void]$script:Messages.Add([pscustomobject]@{ id=$f[0]; from=$f[2]; to=$f[3]; content=$f[5]; time=$f[1]; ip=$f[4]; account=$f[6]; ts=$rowTs.ToString('yyyy-MM-dd HH:mm:ss.fff') })
                    $mCnt++
                } elseif ($f.Count -ge 6) {
                    $script:MsgSeq++
                    [void]$script:Messages.Add([pscustomobject]@{ id=('m' + $script:MsgSeq); from=$f[1]; to=$f[2]; content=$f[4]; time=$f[0]; ip=$f[3]; account=$f[5]; ts=$rowTs.ToString('yyyy-MM-dd HH:mm:ss.fff') })
                    $mCnt++
                }
            }
        }
        $gf = Join-Path $script:ChatLogDir 'groups.sql'
        if (Test-Path $gf) {
            foreach ($line in [IO.File]::ReadAllLines($gf, [Text.Encoding]::UTF8)) {
                if ($line -notlike '*INSERT INTO groups (*') { continue }
                $v = ($line -replace '^.*VALUES \(', '') -replace '\);\s*$', ''
                $f = Parse-SqlRow $v
                if ($f.Count -ge 6) {
                    $gid = $f[0]
                    if (-not $script:Groups.ContainsKey($gid)) {
                        $script:Groups[$gid] = [pscustomobject]@{ id=$gid; name=$f[1]; owner=$f[2]; joinType=$f[3]; question=$f[4]; answer=$f[5]; members=@($f[2]); pending=@(); messages=@() }
                        if ($gid -match '(\d+)') { $n = [int]$Matches[1]; if ($n -gt $script:GroupSeq) { $script:GroupSeq = $n } }
                        $gCnt++
                    }
                }
            }
        }
        $mf2 = Join-Path $script:ChatLogDir 'group_members.sql'
        if (Test-Path $mf2) {
            foreach ($line in [IO.File]::ReadAllLines($mf2, [Text.Encoding]::UTF8)) {
                if ($line -notlike '*INSERT INTO group_members (*') { continue }
                $v = ($line -replace '^.*VALUES \(', '') -replace '\);\s*$', ''
                $f = Parse-SqlRow $v
                if ($f.Count -ge 3 -and $script:Groups.ContainsKey($f[0])) {
                    $g = $script:Groups[$f[0]]
                    if (@($g.members) -notcontains $f[2]) { $g.members = @($g.members) + $f[2]; $memCnt++ }
                }
            }
        }
        $gmf = Join-Path $script:ChatLogDir 'group_messages.sql'
        if (Test-Path $gmf) {
            foreach ($line in [IO.File]::ReadAllLines($gmf, [Text.Encoding]::UTF8)) {
                if ($line -notlike '*INSERT INTO group_messages (*') { continue }
                $v = ($line -replace '^.*VALUES \(', '') -replace '\);\s*$', ''
                $f = Parse-SqlRow $v
                if ($f.Count -ge 5 -and $script:Groups.ContainsKey($f[0])) {
                    $g = $script:Groups[$f[0]]
                    $acct = if ($f.Count -ge 6) { $f[5] } else { $f[2] }
                    $g.messages = @($g.messages) + [pscustomobject]@{ from=$f[2]; content=$f[4]; time=$f[3]; groupId=$f[0]; groupName=$g.name; account=$acct }
                    $gmCnt++
                }
            }
        }
    } catch { W "聊天记录回放出错：$($_.Exception.Message)" }
    if ($mCnt -or $gCnt) { W "聊天记录：已回放 $mCnt 条消息、$gCnt 个群（成员 $memCnt，群消息 $gmCnt）" }
}

function Log-Access([string]$peer, [string]$method, [string]$path) {
    $ipOnly = ($peer -split ':')[0]
    $key = "$ipOnly|$method|$path"
    $now = [DateTime]::UtcNow
    if ($script:LastLog.ContainsKey($key) -and ($now - $script:LastLog[$key]).TotalMilliseconds -lt 1000) { return }
    $script:LastLog[$key] = $now
    W "访问来源 $peer → $method $path"
}

function New-Salt {
    $b = New-Object byte[] 16
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
    return ([BitConverter]::ToString($b)).Replace('-', '').ToLower()
}

function Hash-Pwd([string]$pwd, [string]$saltHex) {
    if ($saltHex) {
        $salt = New-Object byte[] ($saltHex.Length / 2)
        for ($i = 0; $i -lt $salt.Length; $i++) { $salt[$i] = [Convert]::ToByte($saltHex.Substring($i * 2, 2), 16) }
    } else {
        $salt = [Text.Encoding]::UTF8.GetBytes('synclan_room_legacy')
    }
    $pbkdf = New-Object Security.Cryptography.Rfc2898DeriveBytes($pwd, $salt, 10000)
    return ([BitConverter]::ToString($pbkdf.GetBytes(32))).Replace('-', '').ToLower()
}

function Save-Accounts {
    $arr = @()
    foreach ($k in $script:Accounts.Keys) {
        $arr += [pscustomobject]@{ username=$k; salt=$script:Accounts[$k].salt; hash=$script:Accounts[$k].hash; created=$script:Accounts[$k].created }
    }
    $obj = [pscustomobject]@{ users=@($arr) }
    [IO.File]::WriteAllText($script:AccountFile, (ConvertTo-Json -InputObject $obj -Compress -Depth 5), (New-Object Text.UTF8Encoding($false)))
}

function Load-Accounts {
    if (-not (Test-Path $script:AccountFile)) {
        [IO.File]::WriteAllText($script:AccountFile, '{"users":[]}', (New-Object Text.UTF8Encoding($false)))
        W "首次启动：已在同目录创建账户文件 $script:AccountFile"
    }
    try {
        $j = [IO.File]::ReadAllText($script:AccountFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
        foreach ($u in @($j.users)) {
            $script:Accounts[[string]$u.username] = @{ salt=[string]$u.salt; hash=[string]$u.hash; created=[string]$u.created }
        }
        W "已加载账户文件：$($script:Accounts.Count) 个账户"
    } catch {
        W "账户文件读取失败：$($_.Exception.Message)"
    }
}

function Get-LocalIPv4 {
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($nic.OperationalStatus -ne 'Up') { continue }
        if ($nic.NetworkInterfaceType -eq [Net.NetworkInformation.NetworkInterfaceType]::Loopback) { continue }
        foreach ($ua in $nic.GetIPProperties().UnicastAddresses) {
            if ($ua.Address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork) {
                $ip = $ua.Address.ToString()
                if (-not $list.Contains($ip)) { $list.Add($ip) }
            }
        }
    }
    return ,$list.ToArray()
}

function Json($obj) {
    return (ConvertTo-Json -InputObject $obj -Compress -Depth 6)
}

function Esc-Json([string]$s) {
    if ($null -eq $s) { return '' }
    return ($s.Replace('\', '\\').Replace('"', '\"').Replace("`r", '\r').Replace("`n", '\n'))
}

function Get-Field([string]$text, [string]$key) {
    if ([string]::IsNullOrWhiteSpace($text)) { return '' }
    $m = [regex]::Match($text, '"' + [regex]::Escape($key) + '"\s*:\s*"((?:\\.|[^"\\])*)"')
    if ($m.Success) {
        $v = $m.Groups[1].Value
        $v = [regex]::Replace($v, '\\u([0-9a-fA-F]{4})', { param($m) [char][Convert]::ToInt32($m.Groups[1].Value, 16) })
        return ($v -replace '\\([\\"/])', '$1').Replace('\n', "`n").Replace('\r', '')
    }
    return ''
}

function Resolve-Dev([string]$v) {
    if ([string]::IsNullOrWhiteSpace($v)) { return '' }
    if ($script:Devices.ContainsKey($v)) { return [string]$script:Devices[$v].Name }
    foreach ($k in $script:Devices.Keys) {
        if ([string]$script:Devices[$k].Name -eq $v) { return $v }
    }
    if ($v.Length -gt 12) { return $v.Substring(0, 8) }
    return $v
}

function Broadcast-Sse([string]$eventName, [string]$dataJson) {
    $payload = [Text.Encoding]::UTF8.GetBytes("event: $eventName`r`ndata: $dataJson`r`n`r`n")
    foreach ($s in $script:SseClients.ToArray()) {
        try { $s.Stream.Write($payload, 0, $payload.Length); $s.Stream.Flush(); $s.Last = [DateTime]::UtcNow }
        catch {
            try { $s.Client.Close() } catch {}
            [void]$script:SseClients.Remove($s)
        }
    }
}

function Send-Raw($client, [byte[]]$bytes, [string]$ctype, [string]$extraHead, [string]$status) {
    if (-not $status) { $status = '200 OK' }
    $head = "HTTP/1.1 $status`r`nContent-Type: $ctype`r`nContent-Length: $($bytes.Length)`r`n" +
            "Access-Control-Allow-Origin: *`r`n" +
            "Access-Control-Allow-Methods: GET,POST,PATCH,PUT,DELETE,OPTIONS`r`n" +
            "Access-Control-Allow-Headers: Content-Type, X-File-Name, Authorization`r`n" +
            "Cache-Control: no-store`r`nConnection: close`r`n"
    if ($extraHead) { $head += $extraHead + "`r`n" }
    $head += "`r`n"
    $hb = [Text.Encoding]::UTF8.GetBytes($head)
    try {
        $client.GetStream().Write($hb, 0, $hb.Length)
        if ($bytes.Length -gt 0) { $client.GetStream().Write($bytes, 0, $bytes.Length) }
        $client.GetStream().Flush()
    } catch {}
    try { $client.Close() } catch {}
}

function Send-Json($client, $obj, [string]$status) {
    Send-Raw $client ([Text.Encoding]::UTF8.GetBytes((Json $obj))) 'application/json; charset=utf-8' '' $status
}

function Get-FileName([string]$path, $headers, [string]$bodyText) {
    $q = [regex]::Match($path, '[?&]name=([^&]+)')
    if ($q.Success) {
        try { return [Uri]::UnescapeDataString($q.Groups[1].Value.Replace('+', ' ')) } catch {}
    }
    if ($headers.ContainsKey('x-file-name')) {
        try { return [Uri]::UnescapeDataString($headers['x-file-name']) } catch { return $headers['x-file-name'] }
    }
    if ($bodyText -and $bodyText.Length -lt 65536) {
        $m = [regex]::Match($bodyText, "filename\*?=(?:UTF-8''|`")?([^`";\r\n]+)", [Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ($m.Success) {
            $n = $m.Groups[1].Value.Trim().Trim('"')
            try { $n = [Uri]::UnescapeDataString($n) } catch {}
            return $n
        }
    }
    return '未命名文件'
}

function Extract-MultipartFile([byte[]]$body, [string]$ctype, [ref]$outName) {
    $m = [regex]::Match($ctype, 'boundary=(?:"([^"]+)"|([^;\s]+))', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $m.Success) { return $null }
    $bnd = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
    $delim = [Text.Encoding]::UTF8.GetBytes('--' + $bnd)
    $idx = -1
    for ($i = 0; $i -le $body.Length - $delim.Length; $i++) {
        $ok = $true
        for ($j = 0; $j -lt $delim.Length; $j++) { if ($body[$i + $j] -ne $delim[$j]) { $ok = $false; break } }
        if ($ok) { $idx = $i; break }
    }
    if ($idx -lt 0) { return $null }
    $start = $idx + $delim.Length
    if ($start + 2 -le $body.Length -and $body[$start] -eq 45 -and $body[$start + 1] -eq 45) { return (New-Object byte[] 0) }
    $hdrEnd = -1
    for ($i = $start; $i -le $body.Length - 4; $i++) {
        if ($body[$i] -eq 13 -and $body[$i + 1] -eq 10 -and $body[$i + 2] -eq 13 -and $body[$i + 3] -eq 10) { $hdrEnd = $i; break }
    }
    if ($hdrEnd -lt 0) { return $null }
    $hdr = [Text.Encoding]::UTF8.GetString($body, $start, $hdrEnd - $start)
    $fn = [regex]::Match($hdr, "filename\*?=(?:UTF-8''|`")?([^`";\r\n]+)", [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($fn.Success) {
        $n = $fn.Groups[1].Value.Trim().Trim('"')
        try { $n = [Uri]::UnescapeDataString($n) } catch {}
        $outName.Value = $n
    }
    $dataStart = $hdrEnd + 4
    $next = [Text.Encoding]::UTF8.GetBytes("`r`n--" + $bnd)
    $end = -1
    for ($i = $dataStart; $i -le $body.Length - $next.Length; $i++) {
        $ok = $true
        for ($j = 0; $j -lt $next.Length; $j++) { if ($body[$i + $j] -ne $next[$j]) { $ok = $false; break } }
        if ($ok) { $end = $i; break }
    }
    if ($end -lt 0) { $end = $body.Length }
    $len = $end - $dataStart
    if ($len -lt 0) { return (New-Object byte[] 0) }
    $out = New-Object byte[] $len
    [Array]::Copy($body, $dataStart, $out, 0, $len)
    return $out
}

function Handle-Request($client, [string]$method, [string]$path, $headers, [byte[]]$body, [string]$peer) {
    $u = $path -split '\?', 2
    $route = $u[0].TrimEnd('/')
    $qs = if ($u.Count -gt 1) { $u[1] } else { '' }
    if (-not $route) { $route = '/' }
    $ct = if ($headers.ContainsKey('content-type')) { $headers['content-type'] } else { '' }
    $bodyText = ''
    if ($body.Length -gt 0 -and $body.Length -le 1048576) { $bodyText = [Text.Encoding]::UTF8.GetString($body) }

    if ($method -eq 'OPTIONS') { Send-Raw $client (New-Object byte[] 0) 'text/plain' '' '204 No Content'; return }
    if ($route -eq '/favicon.ico') { Send-Raw $client (New-Object byte[] 0) 'image/x-icon' '' '204 No Content'; return }
    Log-Access $peer $method $path

    # ---------- AI 助手专用接口（X-Agent-Key 鉴权，密钥每次启动轮换，仅 AI 使用） ----------
    if ($route -like '/api/v1/agent*') {
        $agentKey = ''
        if ($headers.ContainsKey('x-agent-key')) { $agentKey = [string]$headers['x-agent-key'] }
        if (-not $agentKey -or $agentKey -ne $script:AgentKey) {
            W "AI 助手：$peer 密钥校验失败，拒绝 $method $route"
            Send-Json $client @{ error='该接口仅限 AI 助手调用' } '403 Forbidden'
            return
        }
        W "AI 助手：$peer 调用 $method $route"
        if ($method -eq 'GET' -and $route -eq '/api/v1/agent/status') {
            Send-Json $client @{
                ok=$true; port=$script:Port; uptimeMs=$sw.ElapsedMilliseconds; ips=$script:Ips
                devices=@($script:Devices.Values).Count; accounts=$script:Accounts.Count
                messages=$script:Messages.Count; files=$script:Files.Count
                groups=$script:Groups.Count; sseClients=$script:SseClients.Count
            } ''
            return
        }
        if ($method -eq 'GET' -and $route -eq '/api/v1/agent/users') {
            $arr = @()
            foreach ($k in $script:Accounts.Keys) { $arr += [pscustomobject]@{ username=$k; created=$script:Accounts[$k].created } }
            Send-Json $client @{ ok=$true; count=$arr.Count; users=$arr } ''
            return
        }
        if ($method -eq 'GET' -and $route -eq '/api/v1/agent/messages') {
            $limit = 50
            if ($qs -match '(^|&)limit=(\d+)') { $limit = [int]$Matches[2]; if ($limit -gt 500) { $limit = 500 }; if ($limit -lt 1) { $limit = 1 } }
            $arr = @()
            $cnt = $script:Messages.Count
            $startIdx = $cnt - $limit
            if ($startIdx -lt 0) { $startIdx = 0 }
            for ($i = $startIdx; $i -lt $cnt; $i++) { $arr += $script:Messages[$i] }
            Send-Json $client @{ ok=$true; count=$arr.Count; messages=$arr } ''
            return
        }
        if ($method -eq 'POST' -and $route -eq '/api/v1/agent/messages') {
            $content = Get-Field $bodyText 'content'
            if (-not $content) { Send-Json $client @{ error='缺少 content' } '400 Bad Request'; return }
            $obj = [pscustomobject]@{ from='AI 助手'; to='所有人'; content=$content; time=(Get-Date).ToString('HH:mm:ss.fff'); ip=($peer -split ':')[0] }
            [void]$script:Messages.Add($obj)
            W "AI 助手：发送公告「$content」"
            Log-SQL 'messages' "INSERT INTO messages (time, from_user, to_user, ip, content) VALUES ($(Sql-Q $obj.time), N'AI 助手', N'所有人', $(Sql-Q $obj.ip), $(Sql-Q $content));"
            Broadcast-Sse 'message' (Json $obj)
            Send-Json $client @{ ok=$true; message=$obj } '201 Created'
            return
        }
        if ($method -eq 'GET' -and $route -eq '/api/v1/agent/groups') {
            $arr = @()
            foreach ($k in $script:Groups.Keys) {
                $g = $script:Groups[$k]
                $arr += [pscustomobject]@{ id=$g.id; name=$g.name; owner=$g.owner; joinType=$g.joinType; question=$g.question; answer=$g.answer; members=@($g.members); pending=@($g.pending); messageCount=@($g.messages).Count }
            }
            Send-Json $client @{ ok=$true; count=$arr.Count; groups=$arr } ''
            return
        }
        if ($route -like '/api/v1/agent/groups/*/messages' -and $method -eq 'GET') {
            $gid = $route.Split('/')[4]
            if ($script:Groups.ContainsKey($gid)) {
                Send-Json $client @{ ok=$true; group=$script:Groups[$gid].name; messages=@($script:Groups[$gid].messages) } ''
            } else { Send-Json $client @{ error='群聊不存在' } '404 Not Found' }
            return
        }
        if ($method -eq 'GET' -and $route -eq '/api/v1/agent/files') {
            $arr = @()
            foreach ($k in $script:Files.Keys) {
                $f = $script:Files[$k]
                $arr += [pscustomobject]@{ id=$f.id; name=$f.name; size=$f.size; sender=$f.sender; time=$f.time }
            }
            Send-Json $client @{ ok=$true; count=$arr.Count; files=$arr } ''
            return
        }
        if ($method -eq 'POST' -and $route -eq '/api/v1/agent/clear') {
            $script:Devices.Clear(); $script:Messages.Clear(); $script:Files.Clear(); $script:Groups.Clear()
            W "AI 助手：$peer 已清空设备、消息、文件与群聊缓存"
            Log-SQL 'messages' "-- AI 助手于 $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')) 执行清空缓存（内存数据清空，SQL 记录保留）"
            Broadcast-Sse 'reset' '{}'
            Send-Json $client @{ ok=$true } ''
            return
        }
        Send-Json $client @{ error='未知的 AI 助手接口' } '404 Not Found'
        return
    }

    if ($route -like '/api/v1/auth/*') {
        if ($method -eq 'POST' -and $route -eq '/api/v1/auth/register') {
            $username = Get-Field $bodyText 'username'
            $password = Get-Field $bodyText 'password'
            $ipOnly = ($peer -split ':')[0]
            if ($script:RegByIp.ContainsKey($ipOnly)) {
                $r = $script:RegByIp[$ipOnly]
                $gap = ((Get-Date) - $r.Last).TotalSeconds
                if ($gap -lt $script:RegCooldownSec) {
                    W "防刷号：拦截 $peer 注册（冷却中，还需 $([Math]::Ceiling($script:RegCooldownSec - $gap)) 秒）"
                    Send-Json $client @{ ok=$false; message="注册太频繁，请 $([Math]::Ceiling($script:RegCooldownSec - $gap)) 秒后再试" } '429 Too Many Requests'
                    return
                }
                if ($r.Count -ge $script:MaxRegsPerIp) {
                    W "防刷号：拦截 $peer 注册（该 IP 已注册 $($r.Count) 个账号，超出上限 $script:MaxRegsPerIp）"
                    Send-Json $client @{ ok=$false; message="该网络注册账号已达上限（$script:MaxRegsPerIp 个），无法再注册" } '429 Too Many Requests'
                    return
                }
            }
            if (-not $username -or $username.Length -lt 2 -or $username.Length -gt 16) { Send-Json $client @{ ok=$false; message='用户名需 2-16 个字符' } '400 Bad Request'; return }
            if (-not $password -or $password.Length -lt 4) { Send-Json $client @{ ok=$false; message='密码至少 4 位' } '400 Bad Request'; return }
            if ($script:Accounts.ContainsKey($username)) { Send-Json $client @{ ok=$false; message='用户名已存在' } '409 Conflict'; return }
            $salt = New-Salt
            $script:Accounts[$username] = @{ salt=$salt; hash=(Hash-Pwd $password $salt); created=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
            Save-Accounts
            Log-SQL 'users' "INSERT INTO users (username, salt, hash, created) VALUES ($(Sql-Q $username), $(Sql-Q $salt), $(Sql-Q $script:Accounts[$username].hash), $(Sql-Q $script:Accounts[$username].created));"
            $token = [guid]::NewGuid().ToString('N')
            $script:Tokens[$token] = $username
            if ($script:RegByIp.ContainsKey($ipOnly)) { $script:RegByIp[$ipOnly].Count = $script:RegByIp[$ipOnly].Count + 1; $script:RegByIp[$ipOnly].Last = (Get-Date) }
            else { $script:RegByIp[$ipOnly] = @{ Count=1; Last=(Get-Date) } }
            W "账户：$peer 注册账号 «$username»"
            Send-Json $client @{ ok=$true; user=$username; token=$token } '201 Created'
            return
        }
        if ($method -eq 'POST' -and $route -eq '/api/v1/auth/login') {
            $username = Get-Field $bodyText 'username'
            $password = Get-Field $bodyText 'password'
            $acc = if ($script:Accounts.ContainsKey($username)) { $script:Accounts[$username] } else { $null }
            if (-not $acc -or $acc.hash -ne (Hash-Pwd $password ([string]$acc.salt))) {
                W "账户：$peer 登录失败 «$username»"
                Send-Json $client @{ ok=$false; message='用户名或密码错误' } '401 Unauthorized'
                return
            }
            $token = [guid]::NewGuid().ToString('N')
            # 单点登录：同账号新登录时，旧会话（含 SSE 连接）全部下线
            $oldTokens = @($script:Tokens.Keys | Where-Object { $script:Tokens[$_] -eq $username -and $_ -ne $token })
            foreach ($ot in $oldTokens) {
                [void]$script:Tokens.Remove($ot)
                $dead = @($script:SseClients | Where-Object { $_.Token -eq $ot })
                foreach ($sc in $dead) { try { $sc.Client.Close() } catch {}; [void]$script:SseClients.Remove($sc) }
                if ($dead.Count) { W "账户：账号 «$username» 在其他浏览器登录，旧会话已下线（$($dead.Count) 处）" }
            }
            $script:Tokens[$token] = $username
            W "账户：$peer 登录成功 «$username»"
            Log-SQL 'logins' "INSERT INTO logins (username, ip, time) VALUES ($(Sql-Q $username), $(Sql-Q ($peer -split ':')[0]), $(Sql-Q (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')));"
            Send-Json $client @{ ok=$true; user=$username; token=$token } ''
            return
        }
        if ($method -eq 'POST' -and $route -eq '/api/v1/auth/logout') {
            $tok = ''
            if ($headers.ContainsKey('authorization')) { $tok = ($headers['authorization'] -replace '(?i)^Bearer\s+', '').Trim() }
            $usr = if ($script:Tokens.ContainsKey($tok)) { $script:Tokens[$tok] } else { '' }
            [void]$script:Tokens.Remove($tok)
            if ($usr) { W "账户：$peer 退出登录 «$usr»" }
            Send-Json $client @{ ok=$true } ''
            return
        }
        Send-Json $client @{ ok=$false; message='接口不存在' } '404 Not Found'
        return
    }

    if ($route -like '/api/v1/*') {
        $tok = ''
        if ($headers.ContainsKey('authorization')) { $tok = ($headers['authorization'] -replace '(?i)^Bearer\s+', '').Trim() }
        if (-not $tok) {
            $tq = [regex]::Match($path, '[?&]token=([^&]+)')
            if ($tq.Success) { $tok = [Uri]::UnescapeDataString($tq.Groups[1].Value) }
        }
        if (-not $script:Tokens.ContainsKey($tok)) {
            Send-Json $client @{ ok=$false; message='请先登录账户' } '401 Unauthorized'
            return
        }
        $authUser = [string]$script:Tokens[$tok]
    }

    if ($method -eq 'GET' -and ($route -eq '/' -or $route -eq '/index.html')) {
        Send-Raw $client $script:HtmlBytes 'text/html; charset=utf-8' '' ''
        return
    }

    if ($method -eq 'GET' -and $route -eq '/events') {
        $s = $client.GetStream()
        $h = [Text.Encoding]::UTF8.GetBytes("HTTP/1.1 200 OK`r`nContent-Type: text/event-stream; charset=utf-8`r`nCache-Control: no-cache`r`nAccess-Control-Allow-Origin: *`r`nConnection: keep-alive`r`n`r`n")
        try { $s.Write($h, 0, $h.Length); $s.Flush() } catch { try { $client.Close() } catch {}; return }
        [void]$script:SseClients.Add([pscustomobject]@{ Client=$client; Stream=$s; Last=[DateTime]::UtcNow })
        return
    }

    if ($route -eq '/api/v1/devices') {
        if ($method -eq 'GET') {
            $arr = @()
            foreach ($k in $script:Devices.Keys) { $arr += $script:Devices[$k] }
            Send-Json $client $arr ''
            return
        }
        if ($method -eq 'POST') {
            $name = Get-Field $bodyText 'name'
            if (-not $name) { $name = Get-Field $bodyText 'nickname' }
            if (-not $name) { $name = '未命名设备' }
            $id = Get-Field $bodyText 'id'
            if (-not $id) { $id = [guid]::NewGuid().ToString() }
            $ip = ($peer -split ':')[0]
            $dev = [pscustomobject]@{ id=$id; name=$name; ip=$ip; lastSeen=(Get-Date).ToString('HH:mm:ss') }
            $script:Devices[$id] = $dev
            W "设备：$peer 注册设备 «$name»"
            Broadcast-Sse 'device' (Json $dev)
            Send-Json $client $dev '201 Created'
            return
        }
    }

    if ($route -like '/api/v1/devices/*' -and $method -eq 'PATCH') {
        $id = $route.Substring('/api/v1/devices/'.Length)
        $name = Get-Field $bodyText 'name'
        if (-not $name) { $name = Get-Field $bodyText 'nickname' }
        if ($name) {
            if ($script:Devices.ContainsKey($id)) {
                $old = $script:Devices[$id]
                $dev = [pscustomobject]@{ id=$id; name=$name; ip=$old.ip; lastSeen=(Get-Date).ToString('HH:mm:ss') }
            } else {
                $dev = [pscustomobject]@{ id=$id; name=$name; ip=($peer -split ':')[0]; lastSeen=(Get-Date).ToString('HH:mm:ss') }
            }
            $script:Devices[$id] = $dev
            W "设备：$peer 更新资料 «$name»"
            Broadcast-Sse 'device' (Json $dev)
            Send-Json $client $dev ''
            return
        }
    }

    if ($route -eq '/api/v1/messages') {
        if ($method -eq 'GET') {
            $arr = @()
            foreach ($m in $script:Messages) { if ($arr.Count -lt 200) { $arr += $m } }
            Send-Json $client $arr ''
            return
        }
        if ($method -eq 'POST') {
            $to = Get-Field $bodyText 'to'
            if (-not $to) { $to = Get-Field $bodyText 'receiver' }
            $content = Get-Field $bodyText 'content'
            if (-not $content) { $content = Get-Field $bodyText 'plainContent' }
            if (-not $content) { $content = Get-Field $bodyText 'text' }
            $aName = if ($authUser) { $authUser } else { Resolve-Dev (Get-Field $bodyText 'from') }
            if (-not $aName) { $aName = ($peer -split ':')[0] }
            $bName = Resolve-Dev $to
            if (-not $bName) { $bName = '所有人' }
            $script:MsgSeq++
            $obj = [pscustomobject]@{ id=('m' + $script:MsgSeq); from=$aName; to=$bName; content=$content; time=(Get-Date).ToString('HH:mm:ss.fff'); ip=($peer -split ':')[0]; account=$authUser; ts=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff') }
            [void]$script:Messages.Add($obj)
            W "消息：$aName → $bName：$content"
            Log-SQL 'messages' "INSERT INTO messages (id, time, from_user, to_user, ip, content, account) VALUES ($(Sql-Q $obj.id), $(Sql-Q $obj.time), $(Sql-Q $aName), $(Sql-Q $bName), $(Sql-Q $obj.ip), $(Sql-Q $content), $(Sql-Q $authUser));"
            Broadcast-Sse 'message' (Json $obj)
            Send-Json $client $obj '201 Created'
            return
        }
    }

    if ($route -like '/api/v1/messages/*/recall' -and $method -eq 'POST') {
        $mid = $route.Split('/')[4]
        $found = $null
        foreach ($m in $script:Messages) { if ($m.id -eq $mid) { $found = $m; break } }
        if (-not $found) { Send-Json $client @{ ok=$false; message='消息不存在' } '404 Not Found'; return }
        if ($found.account -ne $authUser) { Send-Json $client @{ ok=$false; message='只能撤回自己发的消息' } '403 Forbidden'; return }
        $age = ((Get-Date) - [DateTime]::ParseExact([string]$found.ts, 'yyyy-MM-dd HH:mm:ss.fff', $null)).TotalSeconds
        if ($age -gt 120) { Send-Json $client @{ ok=$false; message='超过 2 分钟，无法撤回' } '400 Bad Request'; return }
        [void]$script:Messages.Remove($found)
        W "消息：$authUser 撤回了一条消息"
        Log-SQL 'messages' "DELETE FROM messages WHERE time=$(Sql-Q $found.time) AND from_user=$(Sql-Q $found.from) AND content=$(Sql-Q $found.content);"
        Broadcast-Sse 'recall' (Json @{ id=$mid; by=$authUser })
        Send-Json $client @{ ok=$true; id=$mid } ''
        return
    }

    if (($route -eq '/api/v1/upload' -or $route -eq '/api/v1/upload/chunk/init') -and $method -eq 'POST') {
        $fname = Get-FileName $path $headers $bodyText
        $data = $body
        if ($ct -match 'multipart/form-data') {
            $refName = [ref]$fname
            $mp = Extract-MultipartFile $body $ct $refName
            if ($null -ne $mp) { $data = $mp; $fname = $refName.Value }
        }
        $fname = [regex]::Replace($fname, '[\\/:*?"<>|]', '_')
        $script:FileSeq++
        $fid = 'f' + $script:FileSeq
        $fobj = [pscustomobject]@{ id=$fid; name=$fname; size=$data.Length; sender=($peer -split ':')[0]; time=(Get-Date).ToString('HH:mm:ss'); data=$data }
        $script:Files[$fid] = $fobj
        $meta = [pscustomobject]@{ id=$fid; name=$fname; size=$data.Length; sender=$fobj.sender; time=$fobj.time }
        W "文件传输：$peer 上传文件 «$fname»（$($data.Length) 字节）"
        Log-SQL 'files' "INSERT INTO files (id, name, size, sender, time) VALUES ($(Sql-Q $fid), $(Sql-Q $fname), $($data.Length), $(Sql-Q $fobj.sender), $(Sql-Q $fobj.time));"
        Broadcast-Sse 'file' (Json $meta)
        Send-Json $client $meta '201 Created'
        return
    }

    if ($route -eq '/api/v1/files' -and $method -eq 'GET') {
        $arr = @()
        foreach ($k in $script:Files.Keys) {
            $f = $script:Files[$k]
            $arr += [pscustomobject]@{ id=$f.id; name=$f.name; size=$f.size; sender=$f.sender; time=$f.time }
        }
        Send-Json $client $arr ''
        return
    }

    if (($route -like '/api/v1/download/*' -or $route -like '/api/v1/files/*/download') -and $method -eq 'GET') {
        $fid = if ($route -like '/api/v1/files/*/download') { $route.Split('/')[4] } else { $route.Substring('/api/v1/download/'.Length) }
        if ($script:Files.ContainsKey($fid)) {
            $f = $script:Files[$fid]
            $enc = [Uri]::EscapeDataString($f.name)
            $ascii = [regex]::Replace($f.name, '[^\x20-\x7E]', '_')
            $extra = "Content-Disposition: attachment; filename=`"$ascii`"; filename*=UTF-8''$enc"
            W "文件传输：向 $peer 发送文件 «$($f.name)»（$($f.size) 字节）"
            Send-Raw $client $f.data 'application/octet-stream' $extra ''
        } else { Send-Json $client @{ error='文件不存在' } '404 Not Found' }
        return
    }

    # ---------- 群聊 ----------
    if ($route -eq '/api/v1/groups' -and $method -eq 'GET') {
        Send-Json $client (Group-List) ''
        return
    }
    if ($route -eq '/api/v1/groups/pending' -and $method -eq 'GET') {
        Send-Json $client (Pending-List) ''
        return
    }
    if ($route -eq '/api/v1/groups' -and $method -eq 'POST') {
        $name = Get-Field $bodyText 'name'
        if (-not $name) { $name = '未命名群聊' }
        $owner = Get-Field $bodyText 'owner'
        if (-not $owner) { $owner = ($peer -split ':')[0] }
        $jt = Get-Field $bodyText 'joinType'
        if (-not $jt) { $jt = 'free' }
        $q = Get-Field $bodyText 'question'
        $ans = Get-Field $bodyText 'answer'
        $opts = @((Get-Field $bodyText 'optA'), (Get-Field $bodyText 'optB'), (Get-Field $bodyText 'optC'), (Get-Field $bodyText 'optD'))
        $script:GroupSeq++
        $gid = 'g' + $script:GroupSeq
        $g = [pscustomobject]@{ id=$gid; name=$name; owner=$owner; joinType=$jt; question=$q; options=$opts; answer=$ans; members=@($owner); pending=@(); messages=@() }
        $script:Groups[$gid] = $g
        W "群聊：$peer 创建群 «$name»（加入方式：$jt）"
        Log-SQL 'groups' "INSERT INTO groups (id, name, owner, join_type, question, answer) VALUES ($(Sql-Q $gid), $(Sql-Q $name), $(Sql-Q $owner), $(Sql-Q $jt), $(Sql-Q $q), $(Sql-Q $ans));"
        Broadcast-Sse 'groups' (Json (Group-List))
        Broadcast-Sse 'pending' (Json (Pending-List))
        Send-Json $client @{ id=$gid; name=$name; owner=$owner; joinType=$jt; question=$q; options=$opts } '201 Created'
        return
    }
    if ($route -like '/api/v1/groups/*/join' -and $method -eq 'POST') {
        $gid = $route.Split('/')[4]
        if ($script:Groups.ContainsKey($gid)) {
            $g = $script:Groups[$gid]
            $user = Get-Field $bodyText 'user'
            if (-not $user) { $user = ($peer -split ':')[0] }
            $ans = Get-Field $bodyText 'answer'
            $jt = [string]$g.joinType
            $msg = ''
            if ($jt -eq 'free') {
                if (@($g.members) -notcontains $user) { $g.members = @($g.members) + $user }
                $msg = "加入群聊成功（$($g.name)）"
                W "群聊：$user 加入 «$($g.name)»（自由加入）"
                Log-SQL 'group_members' "INSERT INTO group_members (group_id, group_name, user, how, time) VALUES ($(Sql-Q $gid), $(Sql-Q $g.name), $(Sql-Q $user), N'自由加入', $(Sql-Q (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')));"
                Send-Json $client @{ status='joined'; message=$msg; groupId=$gid } ''
            } elseif ($jt -eq 'choice') {
                if ($ans.Trim().ToUpper() -eq ([string]$g.answer).ToUpper()) {
                    if (@($g.members) -notcontains $user) { $g.members = @($g.members) + $user }
                    $msg = "回答正确，加入成功（$($g.name)）"
                    W "群聊：$user 答对并加入 «$($g.name)»"
                    Log-SQL 'group_members' "INSERT INTO group_members (group_id, group_name, user, how, time) VALUES ($(Sql-Q $gid), $(Sql-Q $g.name), $(Sql-Q $user), N'答题加入', $(Sql-Q (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')));"
                    Send-Json $client @{ status='joined'; message=$msg; groupId=$gid } ''
                } else {
                    Send-Json $client @{ status='wrong'; message='答案不正确，请重试' } ''
                    return
                }
            } else {
                $g.pending = @($g.pending) + [pscustomobject]@{ user=$user; answer=$ans; time=(Get-Date).ToString('HH:mm:ss') }
                $msg = "正在等待群主响应（$($g.name)）"
                W "群聊：$user 申请加入 «$($g.name)»，等待群主响应"
                Send-Json $client @{ status='pending'; message=$msg; groupId=$gid } ''
            }
            Broadcast-Sse 'groups' (Json (Group-List))
            Broadcast-Sse 'pending' (Json (Pending-List))
            return
        }
        Send-Json $client @{ error='群聊不存在' } '404 Not Found'
        return
    }
    if ($route -like '/api/v1/groups/*/review' -and $method -eq 'POST') {
        $gid = $route.Split('/')[4]
        if ($script:Groups.ContainsKey($gid)) {
            $g = $script:Groups[$gid]
            $owner = Get-Field $bodyText 'owner'
            $user = Get-Field $bodyText 'user'
            $ok = Get-Field $bodyText 'approve'
            if ($owner -ne $g.owner) { Send-Json $client @{ error='仅群主可审核' } '403 Forbidden'; return }
            $kept = @()
            foreach ($p in @($g.pending)) { if ($p.user -ne $user) { $kept += $p } }
            $g.pending = $kept
            if ($ok -eq 'true') {
                if (@($g.members) -notcontains $user) { $g.members = @($g.members) + $user }
                W "群聊：群主 «$owner» 批准 «$user» 加入 «$($g.name)»"
                Log-SQL 'group_members' "INSERT INTO group_members (group_id, group_name, user, how, time) VALUES ($(Sql-Q $gid), $(Sql-Q $g.name), $(Sql-Q $user), N'群主批准', $(Sql-Q (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')));"
                Send-Json $client @{ status='approved'; message="已批准 $user 加入（$($g.name)）" } ''
            } else {
                W "群聊：群主 «$owner» 拒绝 «$user» 加入 «$($g.name)»"
                Send-Json $client @{ status='rejected'; message="已拒绝 $user 加入（$($g.name)）" } ''
            }
            Broadcast-Sse 'groups' (Json (Group-List))
            Broadcast-Sse 'pending' (Json (Pending-List))
            return
        }
        Send-Json $client @{ error='群聊不存在' } '404 Not Found'
        return
    }
    if ($route -like '/api/v1/groups/*/messages' -and $method -eq 'GET') {
        $gid = $route.Split('/')[4]
        if ($script:Groups.ContainsKey($gid)) { Send-Json $client @($script:Groups[$gid].messages) ''; return }
        Send-Json $client @{ error='群聊不存在' } '404 Not Found'
        return
    }
    if ($route -like '/api/v1/groups/*/messages' -and $method -eq 'POST') {
        $gid = $route.Split('/')[4]
        if ($script:Groups.ContainsKey($gid)) {
            $g = $script:Groups[$gid]
            $from = if ($authUser) { $authUser } else { Get-Field $bodyText 'from' }
            $content = Get-Field $bodyText 'content'
            if (-not $content) { $content = Get-Field $bodyText 'text' }
            $m = [pscustomobject]@{ from=$from; content=$content; time=(Get-Date).ToString('HH:mm:ss.fff'); groupId=$gid; groupName=$g.name; account=$authUser }
            $g.messages = @($g.messages) + $m
            W "群聊 «$($g.name)»：$from：$content"
            Log-SQL 'group_messages' "INSERT INTO group_messages (group_id, group_name, from_user, time, content, account) VALUES ($(Sql-Q $gid), $(Sql-Q $g.name), $(Sql-Q $from), $(Sql-Q $m.time), $(Sql-Q $content), $(Sql-Q $authUser));"
            $ev = [pscustomobject]@{ groupId=$gid; groupName=$g.name; from=$from; content=$content; time=$m.time }
            Broadcast-Sse 'group_message' (Json $ev)
            Send-Json $client $ev '201 Created'
            return
        }
        Send-Json $client @{ error='群聊不存在' } '404 Not Found'
        return
    }

    if ($route -eq '/api/v1/clear' -and $method -eq 'POST') {
        $script:Devices.Clear(); $script:Messages.Clear(); $script:Files.Clear(); $script:Groups.Clear()
        W "虚拟/测试数据：$peer 已清空设备、消息、文件与群聊缓存"
        Log-SQL 'messages' "-- 用户 $peer 于 $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')) 执行清空缓存（内存数据清空，SQL 记录保留）"
        Broadcast-Sse 'reset' '{}'
        Send-Json $client @{ ok=$true } ''
        return
    }

    Send-Json $client @{ error='接口不存在'; path=$path } '404 Not Found'
}

function Group-List {
    $arr = @()
    foreach ($k in $script:Groups.Keys) {
        $g = $script:Groups[$k]
        $arr += [pscustomobject]@{
            id=$g.id; name=$g.name; owner=$g.owner; joinType=$g.joinType
            question=$g.question; options=@($g.options); members=@($g.members); pending=@($g.pending)
            memberCount=@($g.members).Count; pendingCount=@($g.pending).Count
        }
    }
    return ,$arr
}

function Pending-List {
    $arr = @()
    foreach ($k in $script:Groups.Keys) {
        $g = $script:Groups[$k]
        foreach ($p in @($g.pending)) {
            $arr += [pscustomobject]@{ groupId=$g.id; groupName=$g.name; owner=$g.owner; user=$p.user; answer=$p.answer; time=$p.time }
        }
    }
    return ,$arr
}

function New-ConnCtx([string]$peer) {
    return @{
        Peer = $peer
        Buf = (New-Object byte[] 65536)
        HeadBuf = (New-Object IO.MemoryStream)
        BodyBuf = (New-Object IO.MemoryStream)
        ChunkRaw = (New-Object IO.MemoryStream)
        Phase = 'head'
        Method = ''; Path = ''; Headers = @{}
        BodyLen = -1; Chunked = $false; ChunkPos = 0
        Last = [DateTime]::UtcNow
    }
}

function Finish-Chunked($c, [byte[]]$newData) {
    if ($newData.Length -gt 0) { $c.ChunkRaw.Write($newData, 0, $newData.Length) }
    $raw = $c.ChunkRaw.ToArray()
    while ($true) {
        $lineEnd = -1
        for ($i = $c.ChunkPos; $i -le $raw.Length - 2; $i++) {
            if ($raw[$i] -eq 13 -and $raw[$i + 1] -eq 10) { $lineEnd = $i; break }
        }
        if ($lineEnd -lt 0) { return $false }
        $sizeLine = [Text.Encoding]::ASCII.GetString($raw, $c.ChunkPos, $lineEnd - $c.ChunkPos).Split(';')[0].Trim()
        $size = 0
        if (-not [int]::TryParse($sizeLine, [Globalization.NumberStyles]::HexNumber, $null, [ref]$size)) { return $true }
        if ($size -eq 0) { return $true }
        $dataStart = $lineEnd + 2
        if ($raw.Length -lt $dataStart + $size + 2) { return $false }
        $c.BodyBuf.Write($raw, $dataStart, $size)
        $c.ChunkPos = $dataStart + $size + 2
    }
}

# ---------- 内嵌 WebUI ----------
$script:Html = @'
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>同学聊天室</title>
<style>
/* SnowLuma 深色主题令牌（固定深色，背景 #070E16） */
:root{--radius:.75rem;--background:#070E16;--foreground:oklch(96% .01 240);--card:oklch(20% .025 250);--primary:oklch(75% .14 230);--secondary:oklch(25% .025 250);--muted:oklch(24% .02 250);--muted-foreground:oklch(68% .02 240);--accent:oklch(28% .05 230);--border:oklch(28% .02 250);--input:oklch(26% .02 250);--ring:oklch(75% .14 230);--shadow-card:0 1px 2px oklch(0% 0 0/.36),0 16px 38px -24px oklch(0% 0 0/.72),inset 0 1px oklch(100% 0 0/.025);
--bg:#070E16;--line:var(--border);--text:var(--foreground);--sub:var(--muted-foreground);--blue:var(--primary);--blue2:color-mix(in oklab,var(--primary) 10%,transparent);--green:#34d399;--hdr:#080f1d;--hdrtext:#f2f6ff;--hdrsub:#aebfdb;--badge:#1a2b4a;--badgetext:#a8caff;--hdrinput:#162643;--hdrline:#2f4773;--msg:#202d47;--msgme:#2f6de0;--dash:#3a5b95;--empty:#6c7f9e;--shadow:0 1px 4px rgba(0,0,0,.3);--gshadow:0 12px 36px rgba(0,0,0,.45);--line-color:var(--primary)}
*{box-sizing:border-box;margin:0;padding:0}
[hidden]{display:none !important}
html{background:#070E16;color-scheme:dark}
body{font-family:"Microsoft YaHei",system-ui,sans-serif;background:#070E16;color:var(--text);height:100vh;display:flex;align-items:center;justify-content:center;padding:20px;overflow:hidden}
/* 固定底色 #070E16，仅保留 SnowLuma 波纹线条 */
#snowluma-bg-layer{position:fixed;inset:0;z-index:0;pointer-events:none;background:#070E16;overflow:hidden}
#snowluma-bg-layer .bg-glow,#snowluma-bg-layer .bg-veil{display:none}
.login-waves{position:fixed;inset:0;z-index:0;pointer-events:none;overflow:hidden;color:var(--line-color)}
.login-waves svg{display:block;width:100%;height:100%}
.login-waves path{fill:none;stroke:currentColor;stroke-width:1px;stroke-opacity:.5}
/* 登录成功：绿色线条从中心重新扩散至周围，扩散同时在中央画绿色对勾 */
.login-waves.reveal{animation:wave-spread .95s cubic-bezier(.16,1,.3,1) both}
@keyframes wave-spread{0%{clip-path:circle(0px at 50% 50%);opacity:0}16%{opacity:1}to{clip-path:circle(150% at 50% 50%);opacity:1}}
@media(prefers-reduced-motion:reduce){.login-waves.reveal{animation:none}}
.check-reveal{position:fixed;left:50%;top:50%;width:150px;height:150px;transform:translate(-50%,-50%);z-index:2;pointer-events:none;opacity:0;fill:none;stroke:#34d399;stroke-width:6;stroke-linecap:round;stroke-linejoin:round;filter:drop-shadow(0 0 14px rgba(52,211,153,.55))}
.check-reveal circle{stroke-dasharray:327;stroke-dashoffset:327;transform:rotate(-90deg);transform-origin:60px 60px}
.check-reveal path{stroke-width:7;stroke-dasharray:80;stroke-dashoffset:80}
.check-reveal.reveal{animation:check-fade 1.4s cubic-bezier(.16,1,.3,1) both}
.check-reveal.reveal circle{animation:check-ring .45s cubic-bezier(.16,1,.3,1) both}
.check-reveal.reveal path{animation:check-draw .5s .4s cubic-bezier(.16,1,.3,1) both}
@keyframes check-ring{0%{stroke-dashoffset:327}to{stroke-dashoffset:0}}
@keyframes check-draw{0%{stroke-dashoffset:80}to{stroke-dashoffset:0}}
@keyframes check-fade{0%{opacity:1}70%{opacity:1}to{opacity:0}}
/* 唯一透明毛玻璃窗框：标题 / 用户 / 群聊 / 消息 / 文件传输全部融合在此 */
.glass-shell{position:relative;z-index:1;width:min(1240px,96vw);height:min(860px,94vh);display:flex;flex-direction:column;border-radius:18px;overflow:hidden;background:color-mix(in oklab,var(--card) var(--glass-alpha,62%),transparent);backdrop-filter:blur(26px) saturate(150%);-webkit-backdrop-filter:blur(26px) saturate(150%);border:1px solid color-mix(in oklab,var(--foreground) 16%,transparent);box-shadow:0 26px 80px -24px rgba(0,0,0,.5),inset 0 1px 0 color-mix(in oklab,#fff 26%,transparent)}
.shell-head{padding:12px 18px;display:flex;align-items:center;gap:12px;flex-wrap:wrap;border-bottom:1px solid color-mix(in oklab,var(--foreground) 10%,transparent);background:color-mix(in oklab,var(--background) 16%,transparent)}
.shell-head h1{font-size:17px;font-weight:600;letter-spacing:.5px;color:var(--text)}
.badge{background:color-mix(in oklab,var(--primary) 16%,transparent);color:var(--primary);padding:3px 9px;border-radius:6px;font-size:12px}
.spacer{flex:1}
.shell-body{flex:1;display:grid;grid-template-columns:230px 1fr 260px;min-height:0}
.pane{display:flex;flex-direction:column;min-height:0;border-right:1px solid color-mix(in oklab,var(--foreground) 10%,transparent)}
.pane:last-child{border-right:none}
.pane h2{font-size:13px;color:var(--sub);padding:12px 14px;border-bottom:1px solid color-mix(in oklab,var(--foreground) 10%,transparent);display:flex;justify-content:space-between;align-items:center}
.pane h2 span{font-size:11px;color:var(--blue);cursor:pointer}
.list{flex:1;overflow-y:auto;padding:8px}
.dev{padding:9px 10px;border-radius:8px;cursor:pointer;margin-bottom:4px;display:flex;align-items:center;gap:8px;font-size:13px}
.dev:hover{background:color-mix(in oklab,var(--blue) 12%,transparent)}
.dev.active{background:color-mix(in oklab,var(--blue) 18%,transparent);color:var(--blue);font-weight:600}
.dot{width:8px;height:8px;border-radius:50%;background:var(--green);flex:none}
.dev small{display:block;color:var(--sub);font-size:11px;font-weight:400}
#chat{flex:1;overflow-y:auto;padding:14px;display:flex;flex-direction:column;gap:10px}
.msg{max-width:78%;padding:9px 12px;border-radius:10px;background:color-mix(in oklab,var(--foreground) 8%,transparent);font-size:13px;line-height:1.55;word-break:break-word}
.msg.me{align-self:flex-end;background:var(--blue);color:#fff}
.msg.me:hover{outline:1px dashed color-mix(in oklab,#fff 40%,transparent);cursor:pointer}
.msg.recalled{opacity:.55;font-style:italic}
.msg .meta{font-size:11px;opacity:.7;margin-bottom:3px}
.composer{border-top:1px solid color-mix(in oklab,var(--foreground) 10%,transparent);padding:10px;display:flex;gap:8px}
.composer input{flex:1;border:1px solid color-mix(in oklab,var(--foreground) 14%,transparent);background:color-mix(in oklab,var(--background) 26%,transparent);color:var(--text);border-radius:8px;padding:9px 11px;font-size:13px;outline:none}
.composer input:focus{border-color:var(--blue)}
button{background:var(--blue);color:#fff;border:none;border-radius:8px;padding:9px 15px;font-size:13px;cursor:pointer}
button:hover{opacity:.9}
button.ghost{background:color-mix(in oklab,var(--blue) 16%,transparent);color:var(--blue)}
.up{padding:12px;border-bottom:1px solid color-mix(in oklab,var(--foreground) 10%,transparent)}
.up label{display:block;border:1px dashed var(--dash);background:color-mix(in oklab,var(--blue) 10%,transparent);color:var(--blue);border-radius:8px;padding:16px 8px;text-align:center;font-size:13px;cursor:pointer}
.up input{display:none}
.file{padding:10px 12px;border-bottom:1px solid color-mix(in oklab,var(--foreground) 10%,transparent);font-size:12px;display:flex;align-items:center;gap:8px}
.file .fn{flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.file small{color:var(--sub);display:block}
.file a{color:var(--blue);text-decoration:none;font-size:12px;flex:none}
#status{padding:8px 14px;color:var(--sub);font-size:12px;border-top:1px solid color-mix(in oklab,var(--foreground) 10%,transparent)}
.guide{position:fixed;inset:0;background:transparent;display:flex;align-items:center;justify-content:center;z-index:99;padding:20px}
.guide[hidden]{display:none}
.guide-card{position:relative;z-index:100;background:color-mix(in oklab,var(--card) var(--glass-alpha,62%),transparent);backdrop-filter:blur(26px) saturate(150%);-webkit-backdrop-filter:blur(26px) saturate(150%);border:1px solid color-mix(in oklab,var(--foreground) 16%,transparent);border-radius:18px;padding:28px;width:min(460px,100%);box-shadow:0 26px 80px -24px rgba(0,0,0,.5),inset 0 1px 0 color-mix(in oklab,#fff 26%,transparent)}
.guide-card h2{font-size:19px;color:var(--text);margin-bottom:12px;line-height:1.5;font-weight:600}
.guide-card p{font-size:12px;color:var(--sub);line-height:1.85;margin-bottom:20px}
.guide-row{display:flex;gap:8px}
.guide-row input{flex:1;border:1px solid color-mix(in oklab,var(--foreground) 16%,transparent);background:color-mix(in oklab,var(--background) 26%,transparent);color:var(--text);border-radius:8px;padding:10px 12px;font-size:14px;outline:none}
.guide-row input:focus{border-color:var(--blue)}
.guide-tip{font-size:11px;color:var(--sub);margin-top:10px;min-height:16px}
.icon-btn{display:inline-flex;align-items:center;justify-content:center;padding:7px 9px}
.modal{position:fixed;inset:0;background:transparent;display:flex;align-items:center;justify-content:center;z-index:98;padding:20px}
.modal[hidden]{display:none}
/* 打开弹窗（设置/群聊等）时，把后面的主窗格直接清掉 */
body.modal-open #shell{display:none}
.modal-card{position:relative;z-index:100;background:var(--card);border:1px solid color-mix(in oklab,var(--foreground) 18%,transparent);border-radius:14px;width:min(420px,100%);box-shadow:0 24px 70px -18px rgba(0,0,0,.72),inset 0 1px 0 color-mix(in oklab,#fff 6%,transparent);overflow:hidden}
.modal-head{padding:16px 20px;border-bottom:1px solid var(--line);display:flex;align-items:center;justify-content:space-between}
.modal-head h2{font-size:16px;color:var(--text);font-weight:600}
.modal-head .close{background:none;color:var(--sub);font-size:20px;padding:0 4px;line-height:1}
.modal-body{padding:18px 20px}
.row{margin-bottom:16px;display:flex;flex-direction:column;gap:7px}
.row label{font-size:12px;color:var(--sub)}
.row select,.row input{background:var(--bg);border:1px solid var(--line);color:var(--text);border-radius:8px;padding:8px 10px;font-size:13px;outline:none}
.row select:focus,.row input:focus{border-color:var(--blue)}
.row-in{display:flex;gap:8px}
.row-in input{flex:1}
.ro{font-size:12px;color:var(--text);background:var(--bg);border:1px solid var(--line);border-radius:8px;padding:8px 10px}
.hint{font-size:11px;color:var(--sub);line-height:1.7;min-height:16px}
.notice{background:color-mix(in oklab,var(--blue) 28%,transparent);color:var(--blue)}
.icon-btn#openPlus{font-size:20px;font-weight:600;line-height:1;padding:5px 11px}
.subhead{border-top:1px solid color-mix(in oklab,var(--foreground) 10%,transparent)}
.list.users{flex:0 0 38%}
.list.groups{flex:1;border-top:1px solid color-mix(in oklab,var(--foreground) 10%,transparent)}
.modal-card.small{width:min(280px,100%)}
.modal-body .wide{width:100%;margin-bottom:10px}
.join-row{padding:10px 14px;border-bottom:1px solid color-mix(in oklab,var(--foreground) 10%,transparent);font-size:13px;display:flex;align-items:center;gap:8px}
.join-row .fn{flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.join-row small{color:var(--sub);display:block;font-size:11px;margin-top:3px}
.opt-grid{display:grid;grid-template-columns:1fr 1fr;gap:8px}
.auth-tabs{display:flex;gap:8px;margin-bottom:16px}
.auth-tabs button{flex:1}
@media(max-width:720px){.glass-shell{overflow:auto}.shell-body{display:flex;flex-direction:column;overflow:auto}.pane{border-right:none;border-bottom:1px solid color-mix(in oklab,var(--foreground) 10%,transparent);min-height:240px}.pane:last-child{min-height:180px}}
</style>
</head>
<body>
<div id="snowluma-bg-layer" aria-hidden="true"><div class="bg-glow"></div><div class="bg-veil"></div></div>
<div class="login-waves" id="loginWaves" aria-hidden="true"><svg></svg></div>
<svg class="check-reveal" id="checkReveal" viewBox="0 0 120 120" aria-hidden="true"><circle cx="60" cy="60" r="52"/><path d="M34 62 L54 82 L88 44"/></svg>
<div class="glass-shell" id="shell">
<div class="shell-head">
<h1>同学聊天室</h1>
<span class="badge" id="addr">连接中…</span>
<span class="badge notice" id="notice" hidden></span>
<span class="spacer"></span>
<button class="ghost icon-btn" id="openPlus" title="创建 / 加入群聊" aria-label="群聊操作">+</button>
<button class="ghost icon-btn" id="openSettings" title="设置" aria-label="设置"><svg viewBox="0 0 24 24" width="16" height="16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 1 1-4 0v-.09A1.65 1.65 0 0 0 9 19.4a1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 1 1 0-4h.09A1.65 1.65 0 0 0 4.6 9a1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06A1.65 1.65 0 0 0 9 4.6a1.65 1.65 0 0 0 1-1.51V3a2 2 0 1 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82V9a1.65 1.65 0 0 0 1.51 1H21a2 2 0 1 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z"/></svg></button>
</div>
<div class="shell-body">
<section class="pane">
<h2>用户 <span id="refresh">刷新</span></h2>
<div class="list users" id="devices"></div>
<h2 class="subhead">群聊</h2>
<div class="list groups" id="groups"></div>
<div id="status">实时通道连接中…</div>
</section>
<section class="pane">
<h2>消息 <span id="target">目标：所有人</span></h2>
<div id="chat"></div>
<div class="composer"><input id="input" placeholder="输入消息，回车发送…"><button id="send">发送</button></div>
</section>
<section class="pane">
<h2>文件传输</h2>
<div class="up"><label>点击选择文件上传（仅内存暂存）<input type="file" id="file"></label></div>
<div class="list" id="files"></div>
</section>
</div>
</div>
<div class="modal" id="settings" hidden>
<div class="modal-card">
<div class="modal-head"><h2>设置</h2><button class="close" id="closeSettings" title="关闭">×</button></div>
<div class="modal-body">
<div class="row"><label>界面主题色</label><span class="ro">账号名即昵称，无需设置</span></div>
<div class="row"><label>线条颜色</label><select id="lineColor"><option value="green">翠绿</option><option value="theme">主题蓝</option><option value="aurora">极光青</option><option value="sky">晴空蓝</option><option value="sunset">日落橙</option><option value="forest">森野绿</option><option value="rose">霞光粉</option><option value="violet">星云紫</option></select></div>
<div class="row"><label>波纹动效</label><select id="waveFx"><option value="on">开启（鼠标交互）</option><option value="off">关闭</option></select></div>
<div class="row"><label>服务地址</label><span class="ro" id="setAddr"></span></div>
<div class="row"><label>账户</label><button class="ghost" id="logoutBtn">退出登录</button></div>
<div class="row"><label>群主审核</label><button class="ghost" id="openReview">查看待审核申请</button></div>
<div class="row"><label>内存缓存</label><button class="ghost" id="clearCache">清空设备 / 消息 / 文件 / 群聊</button></div>
<div class="hint" id="setTip">数据仅存内存，关闭服务即清空，不写入任何文件。</div>
</div>
</div>
</div>
<div class="modal" id="plusMenu" hidden>
<div class="modal-card small">
<div class="modal-head"><h2>群聊</h2><button class="close" data-close="plusMenu" title="关闭">×</button></div>
<div class="modal-body">
<button class="wide" id="btnCreate">创建群聊</button>
<button class="wide ghost" id="btnJoin">加入群聊</button>
</div>
</div>
</div>
<div class="modal" id="createModal" hidden>
<div class="modal-card">
<div class="modal-head"><h2>创建群聊</h2><button class="close" data-close="createModal" title="关闭">×</button></div>
<div class="modal-body">
<div class="row"><label>群聊名称</label><input id="gName" maxlength="20" placeholder="输入群聊名称"></div>
<div class="row"><label>其他人加入方式</label><select id="gJoinType"><option value="free">自由</option><option value="approve">需群主批准</option><option value="choice">选择题（需输入正确答案）</option><option value="qa">问答题（完成后群主审核）</option></select></div>
<div class="row" id="gChoiceRow" hidden><label>选择题题目</label><input id="gQuestion" placeholder="输入题目"><div class="opt-grid"><input id="gOptA" maxlength="30" placeholder="A 选项"><input id="gOptB" maxlength="30" placeholder="B 选项"><input id="gOptC" maxlength="30" placeholder="C 选项"><input id="gOptD" maxlength="30" placeholder="D 选项"></div></div>
<div class="row" id="gAnswerRow" hidden><label>正确答案</label><select id="gAnswer"><option value="A">A</option><option value="B">B</option><option value="C">C</option><option value="D">D</option></select></div>
<div class="row" id="gQaRow" hidden><label>问答题问题</label><input id="gQaQuestion" placeholder="输入问题"></div>
<div class="hint" id="createTip"></div>
<div class="row-in"><button id="doCreate">创建</button></div>
</div>
</div>
</div>
<div class="modal" id="joinModal" hidden>
<div class="modal-card">
<div class="modal-head"><h2>加入群聊</h2><button class="close" data-close="joinModal" title="关闭">×</button></div>
<div class="list" id="joinList" style="max-height:320px"></div>
</div>
</div>
<div class="modal" id="applyModal" hidden>
<div class="modal-card">
<div class="modal-head"><h2 id="applyTitle">加入群聊</h2><button class="close" data-close="applyModal" title="关闭">×</button></div>
<div class="modal-body">
<div class="hint" id="applyDesc"></div>
<div class="row" id="applyQuestionRow" hidden><label id="applyQuestionLabel"></label></div>
<div class="row" id="applyChoiceRow" hidden><select id="applyChoice"></select></div>
<div class="row" id="applyAnswerRow" hidden><input id="applyAnswer" placeholder="请输入"></div>
<div class="hint" id="applyTip"></div>
<div class="row-in"><button id="doApply">提交</button></div>
</div>
</div>
</div>
<div class="modal" id="reviewModal" hidden>
<div class="modal-card">
<div class="modal-head"><h2>待审核申请</h2><button class="close" data-close="reviewModal" title="关闭">×</button></div>
<div class="list" id="reviewList" style="max-height:320px"></div>
</div>
</div>
<div class="guide" id="auth" hidden>
<div class="guide-card">
<h2 id="authTitle">登录同学聊天室</h2>
<div class="auth-tabs"><button id="tabLogin">登录</button><button class="ghost" id="tabReg">注册</button></div>
<div class="row"><label>用户名</label><input id="authUser" maxlength="16" placeholder="2-16 个字符" autocomplete="username"></div>
<div class="row"><label>密码</label><input id="authPwd" type="password" placeholder="至少 4 位" autocomplete="current-password"></div>
<div class="row" id="authPwd2Row" hidden><label>确认密码</label><input id="authPwd2" type="password" placeholder="再次输入密码" autocomplete="new-password"></div>
<div class="hint" id="authTip"></div>
<div class="row-in"><button id="authSubmit">登录</button></div>
</div>
</div>
<script>
var $=function(s){return document.querySelector(s)};
var uid=localStorage.getItem('sl_uid')||'';
if(!uid){uid='d-'+Math.random().toString(36).slice(2,10);localStorage.setItem('sl_uid',uid)}
var nick=localStorage.getItem('sl_nick')||localStorage.getItem('sl_user')||'';
$('#addr').textContent=location.host;
/* ===== SnowLuma 波纹线条引擎（底色固定 #070E16，仅线条可调） ===== */
var mqReduce=window.matchMedia('(prefers-reduced-motion: reduce)');
var syncWaves=function(){};
var LINE_COLORS={theme:'#6ba3ff',green:'#34d399',aurora:'#22d3ee',sky:'#0ea5e9',sunset:'#f97316',forest:'#10b981',rose:'#fb7185',violet:'#a855f7'};
function applyLineColor(){
  var c=localStorage.getItem('sl_linecolor')||'theme';
  document.documentElement.style.setProperty('--line-color',LINE_COLORS[c]||LINE_COLORS.theme);
}
function playWaveReveal(){
  var w=$('#loginWaves'), c=$('#checkReveal');
  w.classList.remove('reveal'); c.classList.remove('reveal');
  void w.offsetWidth;
  document.documentElement.style.setProperty('--line-color','#34d399');
  w.classList.add('reveal');
  if(c){c.classList.add('reveal'); setTimeout(function(){c.classList.remove('reveal')},1450)}
  setTimeout(applyLineColor,980);
}
$('#lineColor').value=localStorage.getItem('sl_linecolor')||'theme';
$('#waveFx').value=localStorage.getItem('sl_wavefx')||'on';
applyLineColor();
$('#lineColor').onchange=function(){localStorage.setItem('sl_linecolor',this.value);applyLineColor()};
$('#waveFx').onchange=function(){localStorage.setItem('sl_wavefx',this.value);syncWaves()};
/* 任意弹窗打开时隐藏主窗格，关闭后恢复 */
var syncModalLayer=function(){document.body.classList.toggle('modal-open',!!document.querySelector('.modal:not([hidden])'))};
if(window.MutationObserver){new MutationObserver(syncModalLayer).observe(document.body,{attributes:true,subtree:true,attributeFilter:['hidden']})}
/* SnowLuma login-waves：3D Perlin 噪声 + 鼠标速度场 SVG 波纹 */
function WaveGrad(x,y,z){this.x=x;this.y=y;this.z=z}
WaveGrad.prototype.dot2=function(x,y){return this.x*x+this.y*y};
var WAVE_GRAD=[new WaveGrad(1,1,0),new WaveGrad(-1,1,0),new WaveGrad(1,-1,0),new WaveGrad(-1,-1,0),new WaveGrad(1,0,1),new WaveGrad(-1,0,1),new WaveGrad(1,0,-1),new WaveGrad(-1,0,-1),new WaveGrad(0,1,1),new WaveGrad(0,-1,1),new WaveGrad(0,1,-1),new WaveGrad(0,-1,-1)];
var WAVE_PERM=[151,160,137,91,90,15,131,13,201,95,96,53,194,233,7,225,140,36,103,30,69,142,8,99,37,240,21,10,23,190,6,148,247,120,234,75,0,26,197,62,94,252,219,203,117,35,11,32,57,177,33,88,237,149,56,87,174,20,125,136,171,168,68,175,74,165,71,134,139,48,27,166,77,146,158,231,83,111,229,122,60,211,133,230,220,105,92,41,55,46,245,40,244,102,143,54,65,25,63,161,1,216,80,73,209,76,132,187,208,89,18,169,200,196,135,130,116,188,159,86,164,100,109,198,173,186,3,64,52,217,226,250,124,123,5,202,38,147,118,126,255,82,85,212,207,206,59,227,47,16,58,17,182,189,28,42,223,183,170,213,119,248,152,2,44,154,163,70,221,153,101,155,167,43,172,9,129,22,39,253,19,98,108,110,79,113,224,232,178,185,112,104,218,246,97,228,251,34,242,193,238,210,144,12,191,179,162,241,81,51,145,235,249,14,239,107,49,192,214,31,181,199,106,157,184,84,204,176,115,121,50,45,127,4,150,254,138,236,205,93,222,114,67,29,24,72,243,141,128,195,78,66,215,61,156,180];
function WavePerlin(seed){
  this.perm=new Array(512);this.gradP=new Array(512);
  if(seed>0&&seed<1)seed*=65536;seed=Math.floor(seed);if(seed<256)seed|=seed<<8;
  for(var i=0;i<256;i++){
    var n=(i&1)?(WAVE_PERM[i]^(seed&255)):(WAVE_PERM[i]^(seed>>8&255));
    this.perm[i]=this.perm[i+256]=n;
    this.gradP[i]=this.gradP[i+256]=WAVE_GRAD[n%12];
  }
}
WavePerlin.prototype.fade=function(t){return t*t*t*(t*(t*6-15)+10)};
WavePerlin.prototype.lerp=function(a,b,t){return(1-t)*a+t*b};
WavePerlin.prototype.perlin2=function(x,y){
  var X=Math.floor(x),Y=Math.floor(y);x-=X;y-=Y;X&=255;Y&=255;
  var g=this.gradP,p=this.perm;
  var i=g[p[X]+Y].dot2(x,y),j=g[p[X]+Y+1].dot2(x,y-1);
  var k=g[p[X+1]+Y].dot2(x-1,y),l=g[p[X+1]+Y+1].dot2(x-1,y-1);
  var u=this.fade(x),v=this.fade(y);
  return this.lerp(this.lerp(i,k,u),this.lerp(j,l,u),v);
};
function createSnowWaves(){
  var host=document.getElementById('loginWaves'),svg=host.querySelector('svg');
  var noise=new WavePerlin(Math.random());
  var a={x:-10,y:0,lx:0,ly:0,sx:0,sy:0,v:0,vs:0,a:0,set:false};
  var rect=host.getBoundingClientRect(),grid=[],paths=[],raf=0;
  var off=function(){return mqReduce.matches||localStorage.getItem('sl_wavefx')==='off'};
  function size(){rect=host.getBoundingClientRect();svg.style.width=rect.width+'px';svg.style.height=rect.height+'px'}
  function build(){
    var w=rect.width,h=rect.height;grid=[];
    while(paths.length){paths.pop().remove()}
    var n=w+200,hh=h+30,cols=Math.ceil(n/10),rows=Math.ceil(hh/32);
    var ox=(w-10*cols)/2,oy=(h-32*rows)/2;
    for(var i=0;i<=cols;i++){
      var row=[];
      for(var j=0;j<=rows;j++)row.push({x:ox+10*i,y:oy+32*j,wave:{x:0,y:0},cursor:{x:0,y:0,vx:0,vy:0}});
      var path=document.createElementNS('http://www.w3.org/2000/svg','path');
      svg.appendChild(path);paths.push(path);grid.push(row);
    }
  }
  function move(x,y){a.x=x-rect.left;a.y=y-rect.top;if(!a.set){a.sx=a.x;a.sy=a.y;a.lx=a.x;a.ly=a.y;a.set=true}}
  function onMouse(e){move(e.pageX,e.pageY)}
  function onTouch(e){var t=e.touches[0];if(t)move(t.clientX,t.clientY)}
  function onResize(){size();build();sync()}
  function update(t){
    for(var i=0;i<grid.length;i++)for(var j=0;j<grid[i].length;j++){
      var p=grid[i][j];
      var n=noise.perlin2((p.x+t*.0125)*.002,(p.y+t*.005)*.0015)*12;
      p.wave.x=Math.cos(n)*32;p.wave.y=Math.sin(n)*16;
      var dx=p.x-a.sx,dy=p.y-a.sy,d=Math.hypot(dx,dy),c=Math.max(175,a.vs);
      if(d<c){var k=1-d/c,m=Math.cos(d*.001)*k;p.cursor.vx+=Math.cos(a.a)*m*c*a.vs*65e-5;p.cursor.vy+=Math.sin(a.a)*m*c*a.vs*65e-5}
      p.cursor.vx+=(0-p.cursor.x)*.005;p.cursor.vy+=(0-p.cursor.y)*.005;
      p.cursor.vx*=.925;p.cursor.vy*=.925;
      p.cursor.x+=p.cursor.vx*2;p.cursor.y+=p.cursor.vy*2;
      p.cursor.x=Math.min(100,Math.max(-100,p.cursor.x));p.cursor.y=Math.min(100,Math.max(-100,p.cursor.y));
    }
  }
  function draw(){
    for(var i=0;i<grid.length;i++){
      var row=grid[i],p0=row[0];
      var s='M '+Math.round((p0.x+p0.wave.x)*10)/10+' '+Math.round((p0.y+p0.wave.y)*10)/10;
      for(var j=0;j<row.length;j++){
        var p=row[j],last=j===row.length-1;
        s+='L '+Math.round((p.x+p.wave.x+(last?0:p.cursor.x))*10)/10+' '+Math.round((p.y+p.wave.y+(last?0:p.cursor.y))*10)/10;
      }
      paths[i].setAttribute('d',s);
    }
  }
  function frame(t){
    a.sx+=(a.x-a.sx)*.1;a.sy+=(a.y-a.sy)*.1;
    var dx=a.x-a.lx,dy=a.y-a.ly,r=Math.hypot(dx,dy);
    a.v=r;a.vs+=(r-a.vs)*.1;a.vs=Math.min(100,a.vs);
    a.lx=a.x;a.ly=a.y;a.a=Math.atan2(dy,dx);
    update(t);draw();raf=requestAnimationFrame(frame);
  }
  function sync(){
    if(off()){if(raf)cancelAnimationFrame(raf);raf=0;update(0);draw()}
    else if(!raf){raf=requestAnimationFrame(frame)}
  }
  size();build();
  window.addEventListener('resize',onResize);
  window.addEventListener('mousemove',onMouse);
  window.addEventListener('touchmove',onTouch,{passive:true});
  if(mqReduce.addEventListener)mqReduce.addEventListener('change',sync);
  sync();
  return sync;
}
syncWaves=createSnowWaves();
$('#setAddr').textContent=location.host;
var JT={free:'自由',approve:'需群主批准',choice:'选择题',qa:'问答题'};
var session={type:'all',id:'',name:'所有人'};
var groups=[];
var joinCtx=null;
var noticeTimer=null;
function showNotice(txt){var n=$('#notice');n.textContent=txt;n.hidden=false;clearTimeout(noticeTimer);noticeTimer=setTimeout(function(){n.hidden=true},6000)}
document.querySelectorAll('[data-close]').forEach(function(b){b.onclick=function(){$('#'+b.getAttribute('data-close')).hidden=true}});
$('#openSettings').onclick=function(){$('#setTip').textContent='数据仅存内存，关闭服务即清空，不写入任何文件。';$('#settings').hidden=false};
$('#closeSettings').onclick=function(){$('#settings').hidden=true};
$('#settings').onclick=function(e){if(e.target===this)this.hidden=true};
document.addEventListener('keydown',function(e){if(e.key==='Escape')$('#settings').hidden=true});
var confirmClear=false;
$('#clearCache').onclick=function(){
  if(!confirmClear){confirmClear=true;$('#clearCache').textContent='再点一次确认清空';setTimeout(function(){confirmClear=false;$('#clearCache').textContent='清空设备 / 消息 / 文件 / 群聊'},4000);return}
  confirmClear=false;$('#clearCache').textContent='清空设备 / 消息 / 文件 / 群聊';
  api('/api/v1/clear',{method:'POST'}).then(function(){$('#chat').innerHTML='';session={type:'all',id:'',name:'所有人'};$('#target').textContent='目标：所有人';renderDevices();renderFiles();renderGroups();$('#settings').hidden=true});
};
function api(p,opt){opt=opt||{};opt.headers=opt.headers||{};var tk=localStorage.getItem('sl_token');if(tk)opt.headers['Authorization']='Bearer '+tk;return fetch(p,opt).then(function(r){if(r.status===401&&p.indexOf('/api/v1/auth/')<0){localStorage.removeItem('sl_token');location.reload();return {}}return r.json()})}
function saveNick(){
  var v=nick||('账号-'+uid.slice(2,6));
  nick=v;localStorage.setItem('sl_nick',v);
  api('/api/v1/devices',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({id:uid,name:v})});
}
var authMode='login';
function setAuthMode(m){
  authMode=m;
  $('#authTitle').textContent=m==='login'?'登录同学聊天室':'注册同学聊天室';
  $('#authPwd2Row').hidden=m!=='register';
  $('#authSubmit').textContent=m==='login'?'登录':'注册';
  $('#authTip').textContent='';
  $('#tabLogin').className=m==='login'?'':'ghost';
  $('#tabReg').className=m==='register'?'':'ghost';
}
$('#tabLogin').onclick=function(){setAuthMode('login')};
$('#tabReg').onclick=function(){setAuthMode('register')};
$('#authUser').onkeydown=$('#authPwd').onkeydown=$('#authPwd2').onkeydown=function(e){if(e.key==='Enter')$('#authSubmit').click()};
$('#authSubmit').onclick=function(){
  var u=$('#authUser').value.trim(),p=$('#authPwd').value;
  if(authMode==='register'&&$('#authPwd2').value!==p){$('#authTip').textContent='两次密码不一致';return}
  api('/api/v1/auth/'+(authMode==='login'?'login':'register'),{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({username:u,password:p})}).then(function(r){
    if(!r.ok){$('#authTip').textContent=r.message;return}
    localStorage.setItem('sl_token',r.token);localStorage.setItem('sl_user',r.user);
    nick=r.user;localStorage.setItem('sl_nick',nick);localStorage.setItem('sl_onboarded','1');
    $('#auth').hidden=true;
    startApp();
    playWaveReveal();
  });
};
$('#logoutBtn').onclick=function(){api('/api/v1/auth/logout',{method:'POST'}).then(function(){localStorage.removeItem('sl_token');localStorage.removeItem('sl_user');location.reload()})};
var started=false;
function startApp(){
  if(started)return;
  started=true;
  $('#shell').hidden=false;
  if(nick)saveNick();
  selectSession('all','','所有人');
  renderDevices();renderFiles();renderGroups();connect();
}
function renderDevices(){
  api('/api/v1/devices').then(function(ds){
    var box=$('#devices');box.innerHTML='';
    ds.forEach(function(d){
      var el=document.createElement('div');
      el.className='dev'+((session.type==='all'&&d.id===uid)||(session.type==='user'&&session.name===d.name)?' active':'');
      el.innerHTML='<span class="dot"></span><div>'+esc(d.name)+(d.id===uid?'（我）':'')+'<small>'+esc(d.ip||'')+' · '+esc(d.lastSeen||'')+'</small></div>';
      el.onclick=function(){if(d.id===uid){selectSession('all','','所有人')}else{selectSession('user',d.id,d.name)}};
      box.appendChild(el);
    });
  });
}
function esc(s){return String(s||'').replace(/[&<>"]/g,function(c){return {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]})}
function addMsg(m){
  var el=document.createElement('div');
  el.className='msg'+(m.from===nick?' me':'');
  if(m.id)el.dataset.id=m.id;
  el.innerHTML='<div class="meta">'+esc(m.from)+' → '+esc(m.to)+' · '+esc(m.time)+'</div>'+esc(m.content);
  if(m.from===nick&&m.id){
    el.title='点击撤回（2 分钟内有效）';
    el.onclick=function(){
      if(!confirm('撤回这条消息？'))return;
      api('/api/v1/messages/'+m.id+'/recall',{method:'POST'}).then(function(r){if(!r.ok){$('#status').textContent=r.message||'撤回失败';setTimeout(function(){$('#status').textContent='实时通道已连接'},3000)}});
    };
  }
  var c=$('#chat');c.appendChild(el);c.scrollTop=c.scrollHeight;
}
function renderFiles(){
  api('/api/v1/files').then(function(fs){
    var box=$('#files');box.innerHTML='';
    if(!fs.length){box.innerHTML='<div style="padding:14px;color:var(--empty);font-size:12px">暂无文件</div>';return}
    fs.forEach(function(f){
      var el=document.createElement('div');el.className='file';
      el.innerHTML='<div class="fn">'+esc(f.name)+'<small>'+fmt(f.size)+' · '+esc(f.sender)+' · '+esc(f.time)+'</small></div><a href="/api/v1/download/'+encodeURIComponent(f.id)+'">下载</a>';
      box.appendChild(el);
    });
  });
}
function fmt(n){return n<1024?n+' B':n<1048576?(n/1024).toFixed(1)+' KB':(n/1048576).toFixed(2)+' MB'}
function selectSession(type,id,name){
  session={type:type,id:id,name:name};
  $('#target').textContent=(type==='group'?'群聊：':'目标：')+(name||'所有人');
  $('#chat').innerHTML='';
  if(type==='group'){
    api('/api/v1/groups/'+id+'/messages').then(function(ms){(ms||[]).forEach(addGroupMsg)});
  }else{
    api('/api/v1/messages').then(function(ms){(ms||[]).forEach(function(m){if(!name||name==='所有人'||m.to===name||m.from===name||m.to==='所有人')addMsg(m)})});
  }
  renderDevices();renderGroups();
}
function addGroupMsg(m){
  if(session.type!=='group'||session.id!==m.groupId)return;
  var el=document.createElement('div');
  el.className='msg'+(m.from===nick?' me':'');
  el.innerHTML='<div class="meta">'+esc(m.from)+' · '+esc(m.time)+'</div>'+esc(m.content);
  var c=$('#chat');c.appendChild(el);c.scrollTop=c.scrollHeight;
}
function send(){
  var v=$('#input').value.trim();if(!v)return;
  if(session.type==='group'){
    api('/api/v1/groups/'+session.id+'/messages',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({from:nick||'我',content:v})});
  }else{
    api('/api/v1/messages',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({from:nick||'我',to:session.name||'所有人',content:v})});
  }
  $('#input').value='';
}
$('#send').onclick=send;
$('#input').onkeydown=function(e){if(e.key==='Enter')send()};
$('#refresh').onclick=function(){renderDevices();renderFiles();renderGroups()};
$('#file').onchange=function(e){
  var f=e.target.files[0];if(!f)return;
  fetch('/api/v1/upload?name='+encodeURIComponent(f.name),{method:'POST',headers:{'Content-Type':'application/octet-stream','X-File-Name':encodeURIComponent(f.name),'Authorization':'Bearer '+(localStorage.getItem('sl_token')||'')},body:f})
    .then(function(r){return r.json()}).then(function(){renderFiles()});
  e.target.value='';
};
function closeModal(id){$('#'+id).hidden=true}
function renderGroups(){
  api('/api/v1/groups').then(function(gs){
    groups=gs||[];
    var box=$('#groups');box.innerHTML='';
    var mine=groups.filter(function(g){return (g.members||[]).indexOf(nick)>=0||g.owner===nick});
    if(!mine.length){box.innerHTML='<div style="padding:12px;color:var(--empty);font-size:12px">暂无群聊，点右上角 + 创建或加入</div>';renderJoinList(groups);return}
    mine.forEach(function(g){
      var el=document.createElement('div');
      el.className='dev'+(session.type==='group'&&session.id===g.id?' active':'');
      var pend=(g.owner===nick&&g.pendingCount>0)?' <span style="color:#f59e0b">待审'+g.pendingCount+'</span>':'';
      el.innerHTML='<span class="dot"></span><div>'+esc(g.name)+pend+'<small>'+esc(JT[g.joinType]||g.joinType)+' · '+g.memberCount+' 人</small></div>';
      el.onclick=function(){selectSession('group',g.id,g.name)};
      box.appendChild(el);
    });
    renderJoinList(groups);
  });
}
function renderJoinList(gs){
  var box=$('#joinList');box.innerHTML='';
  if(!gs||!gs.length){box.innerHTML='<div style="padding:14px;color:var(--empty);font-size:12px">暂无群聊</div>';return}
  gs.forEach(function(g){
    var joined=(g.members||[]).indexOf(nick)>=0||g.owner===nick;
    var el=document.createElement('div');el.className='join-row';
    el.innerHTML='<div class="fn">'+esc(g.name)+'<small>'+esc(JT[g.joinType]||g.joinType)+'</small></div>'+(joined?'<span class="ro" style="padding:4px 8px">已加入</span>':'<button class="ghost">加入</button>');
    var b=el.querySelector('button');
    if(b)b.onclick=function(){startJoin(g)};
    box.appendChild(el);
  });
}
$('#openPlus').onclick=function(){$('#plusMenu').hidden=false};
$('#btnCreate').onclick=function(){closeModal('plusMenu');$('#createTip').textContent='';$('#gName').value='';$('#gJoinType').value='free';syncJoinFields();$('#createModal').hidden=false};
$('#btnJoin').onclick=function(){closeModal('plusMenu');api('/api/v1/groups').then(renderJoinList);$('#joinModal').hidden=false};
function syncJoinFields(){var t=$('#gJoinType').value;$('#gChoiceRow').hidden=t!=='choice';$('#gAnswerRow').hidden=t!=='choice';$('#gQaRow').hidden=t!=='qa'}
$('#gJoinType').onchange=syncJoinFields;
$('#doCreate').onclick=function(){
  var name=$('#gName').value.trim();
  if(!name){$('#createTip').textContent='请输入群聊名称';return}
  var t=$('#gJoinType').value,q='',a='',optA='',optB='',optC='',optD='';
  if(t==='choice'){
    q=$('#gQuestion').value.trim();a=$('#gAnswer').value;
    optA=$('#gOptA').value.trim();optB=$('#gOptB').value.trim();optC=$('#gOptC').value.trim();optD=$('#gOptD').value.trim();
    if(!q||!optA||!optB||!optC||!optD){$('#createTip').textContent='请填写题目和 A/B/C/D 四个选项';return}
  }
  if(t==='qa'){q=$('#gQaQuestion').value.trim();if(!q){$('#createTip').textContent='请填写问题';return}}
  api('/api/v1/groups',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({name:name,owner:nick||'我',joinType:t,question:q,answer:a,optA:optA,optB:optB,optC:optC,optD:optD})}).then(function(r){
    closeModal('createModal');showNotice('创建群聊成功（'+r.name+'）');renderGroups();selectSession('group',r.id,r.name);
  });
};
function startJoin(g){
  closeModal('joinModal');joinCtx=g;$('#applyTip').textContent='';$('#applyAnswer').value='';
  $('#applyQuestionRow').hidden=true;$('#applyAnswerRow').hidden=true;$('#applyChoiceRow').hidden=true;
  if(g.joinType==='free'){doJoin('');return}
  if(g.joinType==='choice'){
    $('#applyTitle').textContent='选择题 · '+g.name;$('#applyDesc').textContent='从下拉框选择正确答案即可加入群聊';
    $('#applyQuestionLabel').textContent=g.question||'请选择正确答案';$('#applyQuestionRow').hidden=false;
    var opts=g.options||[];var sel=$('#applyChoice');sel.innerHTML='';
    ['A','B','C','D'].forEach(function(k,i){var o=document.createElement('option');o.value=k;o.textContent=k+'. '+(opts[i]||'');sel.appendChild(o)});
    $('#applyChoiceRow').hidden=false;$('#applyAnswerRow').hidden=true;
    $('#doApply').textContent='提交答案';
  }else if(g.joinType==='qa'){
    $('#applyTitle').textContent='问答题 · '+g.name;$('#applyDesc').textContent='回答后需等待群主审核';
    $('#applyQuestionLabel').textContent=g.question||'请回答以下问题';$('#applyQuestionRow').hidden=false;$('#applyAnswerRow').hidden=false;
    $('#applyAnswer').placeholder='输入你的回答';$('#doApply').textContent='提交回答';
  }else{
    $('#applyTitle').textContent='申请加入 · '+g.name;$('#applyDesc').textContent='提交后需等待群主响应';
    $('#applyAnswerRow').hidden=false;$('#applyAnswer').placeholder='选填申请理由';$('#doApply').textContent='提交申请';
  }
  $('#applyModal').hidden=false;
}
function doJoin(answer){
  var g=joinCtx;if(!g)return;
  api('/api/v1/groups/'+g.id+'/join',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({user:nick||'我',answer:answer||''})}).then(function(r){
    if(r.status==='wrong'){$('#applyTip').textContent=r.message;return}
    closeModal('applyModal');showNotice(r.message);renderGroups();
    if(r.status==='joined')selectSession('group',g.id,g.name);
  });
}
$('#doApply').onclick=function(){doJoin($('#applyChoiceRow').hidden?$('#applyAnswer').value.trim():$('#applyChoice').value)};
$('#applyAnswer').onkeydown=function(e){if(e.key==='Enter')$('#doApply').click()};
$('#openReview').onclick=function(){closeModal('settings');renderReview();$('#reviewModal').hidden=false};
function renderReview(){
  api('/api/v1/groups/pending').then(function(ps){
    var box=$('#reviewList');box.innerHTML='';
    var mine=(ps||[]).filter(function(p){return p.owner===(nick||'我')});
    if(!mine.length){box.innerHTML='<div style="padding:14px;color:var(--empty);font-size:12px">暂无待审核申请</div>';return}
    mine.forEach(function(p){
      var el=document.createElement('div');el.className='join-row';
      el.innerHTML='<div class="fn">'+esc(p.user)+' 申请加入 «'+esc(p.groupName)+'»<small>'+(p.answer?'回答：'+esc(p.answer)+' · ':'')+esc(p.time)+'</small></div><div style="display:flex;gap:6px"><button class="ghost" data-ok="1">通过</button><button class="ghost" data-ok="0">拒绝</button></div>';
      el.querySelector('[data-ok="1"]').onclick=function(){review(p,true)};
      el.querySelector('[data-ok="0"]').onclick=function(){review(p,false)};
      box.appendChild(el);
    });
  });
}
function review(p,ok){
  api('/api/v1/groups/'+p.groupId+'/review',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({owner:nick||'我',user:p.user,approve:ok?'true':'false'})}).then(function(){
    showNotice((ok?'已通过 ':'已拒绝 ')+p.user+'（'+p.groupName+'）');renderReview();renderGroups();
  });
}
function connect(){
  var es=new EventSource('/events?token='+encodeURIComponent(localStorage.getItem('sl_token')||''));
  var lastOpen=0;
  es.onopen=function(){$('#status').textContent='实时通道已连接';var now=Date.now();if(now-lastOpen>1500){lastOpen=now;renderDevices();renderFiles();renderGroups()}};
  es.onerror=function(){$('#status').textContent='实时通道断开，重连中…';fetch('/api/v1/devices',{headers:{'Authorization':'Bearer '+(localStorage.getItem('sl_token')||'')}}).then(function(r){if(r.status===401){localStorage.removeItem('sl_token');location.reload()}})};
  es.addEventListener('message',function(e){var m=JSON.parse(e.data);if(session.type!=='group'&&(!session.name||session.name==='所有人'||m.to===session.name||m.from===session.name||m.to==='所有人'))addMsg(m)});
  es.addEventListener('group_message',function(e){addGroupMsg(JSON.parse(e.data))});
  es.addEventListener('recall',function(e){var r=JSON.parse(e.data);var el=document.querySelector('[data-id="'+r.id+'"]');if(el){el.className='msg recalled';el.innerHTML='<div class="meta">'+esc(r.by)+' 撤回了一条消息</div>'}});
  es.addEventListener('device',function(e){renderDevices()});
  es.addEventListener('file',function(e){renderFiles()});
  es.addEventListener('groups',function(e){renderGroups()});
  es.addEventListener('pending',function(e){renderGroups();if(!$('#reviewModal').hidden)renderReview()});
  es.addEventListener('reset',function(){$('#chat').innerHTML='';session={type:'all',id:'',name:'所有人'};$('#target').textContent='目标：所有人';renderDevices();renderFiles();renderGroups()});
}
if(localStorage.getItem('sl_token')){startApp()}else{$('#shell').hidden=true;$('#auth').hidden=false;setAuthMode('login')}
/* 界面衔接：左右滑动切换 用户/消息/文件 三个面板 */
(function(){
  var panes=document.querySelectorAll('.pane');
  var paneIdx=0;
  function showPane(i){
    paneIdx=(i+panes.length)%panes.length;
    try{panes[paneIdx].scrollIntoView({behavior:'smooth',inline:'center',block:'nearest'})}catch(e){}
  }
  var tsx=0,tsy=0,tOK=false;
  document.addEventListener('touchstart',function(e){tsx=e.touches[0].clientX;tsy=e.touches[0].clientY;tOK=true},{passive:true});
  document.addEventListener('touchend',function(e){
    if(!tOK)return;tOK=false;
    var dx=e.changedTouches[0].clientX-tsx,dy=e.changedTouches[0].clientY-tsy;
    if(Math.abs(dx)>60&&Math.abs(dx)>Math.abs(dy)*1.5)showPane(paneIdx+(dx<0?1:-1));
  },{passive:true});
})();
</script>
</body>
</html>
'@
$script:HtmlBytes = [Text.Encoding]::UTF8.GetBytes($script:Html)

# ---------- main ----------
Load-Accounts
W '====== 同学聊天室（单文件服务） ======'
$inputPort = ''
try { $inputPort = (Read-Host '请输入服务端口（直接回车使用默认 53317）').Trim() } catch {}
if ([string]::IsNullOrWhiteSpace($inputPort)) {
    $port = 53317
} elseif ($inputPort -match '^\d+$' -and [int]$inputPort -ge 1 -and [int]$inputPort -le 65535) {
    $port = [int]$inputPort
} else {
    W "端口输入无效：$inputPort，已使用默认端口 53317"
    $port = 53317
}
try {
    $script:Listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Any, $port)
    $script:Listener.Start()
} catch {
    W "错误：端口 $port 监听失败：$($_.Exception.Message)"
    exit 1
}
$ips = Get-LocalIPv4
$script:Port = $port
$script:Ips = @($ips)
Restore-ChatLog
$script:AgentKey = [guid]::NewGuid().ToString('N')
$script:AgentKeyFile = Join-Path $script:Base 'agent_key.txt'
try { [IO.File]::WriteAllText($script:AgentKeyFile, $script:AgentKey, [Text.Encoding]::UTF8) } catch { W "警告：AI 助手密钥写入失败：$($_.Exception.Message)" }
W "服务端口：$port（Win10 自带 PowerShell，账户存同目录 accounts.json）"
W "本机 IP：$($ips -join '，')"
W "本机访问地址：http://127.0.0.1:$port/"
foreach ($ip in $ips) { W "局域网访问地址：http://$ip`:$port/" }
W 'AI 助手接口：已启用 /api/v1/agent/*，密钥见同目录 agent_key.txt（每次启动自动更换，仅 AI 助手使用）'
W '日志已开启：中文公屏实时输出；数据仅存内存，退出即清空；按 Ctrl+C 停止服务'
W '------------------------------------------------------------------------'

try { Start-Process "http://127.0.0.1:$port/" } catch {}

$conns = New-Object System.Collections.Generic.List[object]
try {
    while (-not $script:Stopping) {
        try {
            if ($script:Listener.Pending()) {
                $client = $script:Listener.AcceptTcpClient()
                $client.ReceiveTimeout = 100
                $ep = $client.Client.RemoteEndPoint
                $peer = $ep.Address.ToString() + ':' + $ep.Port
                [void]$conns.Add((New-ConnCtx $peer))
                $conns[$conns.Count - 1].Client = $client
            }
            foreach ($c in $conns.ToArray()) {
                $alive = $true
                try {
                    $st = $c.Client.GetStream()
                    while ($st.DataAvailable -and $c.Phase -ne 'done') {
                        $n = $st.Read($c.Buf, 0, $c.Buf.Length)
                        if ($n -le 0) { $alive = $false; break }
                        $c.Last = [DateTime]::UtcNow
                        if ($c.Phase -eq 'head') {
                            $c.HeadBuf.Write($c.Buf, 0, $n)
                            $hb = $c.HeadBuf.ToArray()
                            $sep = -1
                            for ($i = 0; $i -le $hb.Length - 4; $i++) {
                                if ($hb[$i] -eq 13 -and $hb[$i+1] -eq 10 -and $hb[$i+2] -eq 13 -and $hb[$i+3] -eq 10) { $sep = $i; break }
                            }
                            if ($sep -ge 0) {
                                $headText = [Text.Encoding]::UTF8.GetString($hb, 0, $sep)
                                $lines = $headText -split "`r`n"
                                $parts = $lines[0] -split ' '
                                if ($parts.Length -ge 2) { $c.Method = $parts[0]; $c.Path = $parts[1] }
                                for ($i = 1; $i -lt $lines.Length; $i++) {
                                    $pos = $lines[$i].IndexOf(':')
                                    if ($pos -gt 0) { $c.Headers[$lines[$i].Substring(0, $pos).Trim().ToLower()] = $lines[$i].Substring($pos + 1).Trim() }
                                }
                                $rest = New-Object byte[] ($hb.Length - $sep - 4)
                                if ($rest.Length -gt 0) { [Array]::Copy($hb, $sep + 4, $rest, 0, $rest.Length) }
                                $cl = -1
                                if ($c.Headers.ContainsKey('content-length')) { [int]::TryParse($c.Headers['content-length'], [ref]$cl) | Out-Null }
                                if ($c.Headers.ContainsKey('transfer-encoding') -and $c.Headers['transfer-encoding'] -match 'chunked') {
                                    $c.Chunked = $true; $c.Phase = 'body'
                                    $doneChunk = Finish-Chunked $c $rest
                                    if ($doneChunk) { $c.Phase = 'done' }
                                } elseif ($cl -gt 0) {
                                    $c.BodyLen = $cl; $c.Phase = 'body'
                                    if ($rest.Length -gt 0) {
                                        $take = [Math]::Min($rest.Length, $c.BodyLen - [int]$c.BodyBuf.Length)
                                        if ($take -gt 0) { $c.BodyBuf.Write($rest, 0, $take) }
                                    }
                                    if ($c.BodyBuf.Length -ge $c.BodyLen) { $c.Phase = 'done' }
                                } else {
                                    $c.Phase = 'done'
                                }
                            } elseif ($hb.Length -gt 65536) { $alive = $false }
                        } elseif ($c.Phase -eq 'body') {
                            if ($c.Chunked) {
                                if (Finish-Chunked $c $c.Buf[0..($n-1)]) { $c.Phase = 'done' }
                            } else {
                                $take = [Math]::Min($n, $c.BodyLen - [int]$c.BodyBuf.Length)
                                if ($take -gt 0) { $c.BodyBuf.Write($c.Buf, 0, $take) }
                                if ($c.BodyBuf.Length -ge $c.BodyLen) { $c.Phase = 'done' }
                            }
                        }
                    }
                    if ($c.Phase -eq 'done') {
                        $bodyArr = $c.BodyBuf.ToArray()
                        if ($c.Path -like '/events*') {
                            $tq = [regex]::Match($c.Path, '[?&]token=([^&]+)')
                            $tk = if ($tq.Success) { [Uri]::UnescapeDataString($tq.Groups[1].Value) } else { '' }
                            if (-not $script:Tokens.ContainsKey($tk)) {
                                Send-Json $c.Client @{ ok=$false; message='请先登录账户' } '401 Unauthorized'
                                [void]$conns.Remove($c); continue
                            }
                            $h = [Text.Encoding]::UTF8.GetBytes("HTTP/1.1 200 OK`r`nContent-Type: text/event-stream; charset=utf-8`r`nCache-Control: no-cache`r`nAccess-Control-Allow-Origin: *`r`nConnection: keep-alive`r`n`r`n")
                            try { $c.Client.GetStream().Write($h, 0, $h.Length); $c.Client.GetStream().Flush() } catch { $alive = $false }
                            if ($alive) {
                                [void]$script:SseClients.Add([pscustomobject]@{ Client=$c.Client; Stream=$c.Client.GetStream(); Last=[DateTime]::UtcNow; Token=$tk })
                                [void]$conns.Remove($c)
                                continue
                            }
                        } else {
                            Handle-Request $c.Client $c.Method $c.Path $c.Headers $bodyArr $c.Peer
                            [void]$conns.Remove($c)
                            continue
                        }
                    }
                } catch { $alive = $false; W "内部错误：$($_.Exception.Message)" }
                if (-not $alive -or ([DateTime]::UtcNow - $c.Last).TotalSeconds -gt 45) {
                    try { $c.Client.Close() } catch {}
                    [void]$conns.Remove($c)
                }
            }
            foreach ($s in $script:SseClients.ToArray()) {
                if (([DateTime]::UtcNow - $s.Last).TotalSeconds -gt 20) {
                    try {
                        $ping = [Text.Encoding]::UTF8.GetBytes(": ping`r`n`r`n")
                        $s.Stream.Write($ping, 0, $ping.Length); $s.Stream.Flush(); $s.Last = [DateTime]::UtcNow
                    } catch {
                        try { $s.Client.Close() } catch {}
                        [void]$script:SseClients.Remove($s)
                    }
                }
            }
            Start-Sleep -Milliseconds 10
        } catch {
            Start-Sleep -Milliseconds 100
        }
    }
} finally {
    foreach ($c in $conns.ToArray()) { try { $c.Client.Close() } catch {} }
    foreach ($s in $script:SseClients.ToArray()) { try { $s.Client.Close() } catch {} }
    try { if ($script:Listener) { $script:Listener.Stop() } } catch {}
    W '同学聊天室已停止（内存数据已清空，账户数据保留在 accounts.json）'
}

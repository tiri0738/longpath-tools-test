# LoIcacls.ps1
# icacls の長パス版。260文字を超えるパスでも ACL の表示・変更ができる。
# LongPathTools.ps1 と同じフォルダに置くこと（ACL の読み書きに利用します）。
# 使い方: .\LoIcacls.ps1 <パス> [オプション]
#   表示:     .\LoIcacls.ps1 <パス>
#   付与:     .\LoIcacls.ps1 <パス> /grant "DOMAIN\Group1:(OI)(CI)RX"
#   置換付与: /grant:r "user:F"    拒否: /deny "user:W"    削除: /remove user（:g=許可のみ / :d=拒否のみ）
#   所有者:   /setowner user       継承: /inheritance:e（有効） / :d（無効化してコピー） / :r（無効化して継承分を削除）
#   再帰:     /T                   エラー時も継続: /C       成功メッセージ抑制: /Q
# 権限コード: F / M / RX / R / W / D / N、または細目 (RD,WD,AD,REA,WEA,X,DC,RA,WA,DE,RC,WDAC,WO,S,GR,GW,GE,GA)
# 未対応: /save /restore /reset
# 注意：このファイルは UTF-8（BOM付き）で保存すること。PS 5.1 は BOMなしUTF-8を ANSI として読み込む。

param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Arguments
)

. (Join-Path $PSScriptRoot 'LongPathTools.ps1')

if (-not ('LoIcacls.Native' -as [type])) {
    Add-Type -Namespace LoIcacls -Name Native -MemberDefinition @'
        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        public static extern uint SetNamedSecurityInfoW(string pObjectName, int objectType, int securityInfo, IntPtr psidOwner, IntPtr psidGroup, IntPtr pDacl, IntPtr pSacl);
'@
}

$script:Fsr = [System.Security.AccessControl.FileSystemRights]
$script:SimpleRights = @{
    'F'  = $script:Fsr::FullControl
    'M'  = $script:Fsr::Modify
    'RX' = $script:Fsr::ReadAndExecute
    'R'  = $script:Fsr::Read
    'W'  = $script:Fsr::Write
    'D'  = $script:Fsr::Delete
    'N'  = [System.Security.AccessControl.FileSystemRights]0
}
$script:GranularRights = @{
    'DE' = $script:Fsr::Delete; 'RC' = $script:Fsr::ReadPermissions
    'WDAC' = $script:Fsr::ChangePermissions; 'WO' = $script:Fsr::TakeOwnership
    'S' = $script:Fsr::Synchronize
    'GA' = $script:Fsr::GenericAll; 'GR' = $script:Fsr::GenericRead
    'GW' = $script:Fsr::GenericWrite; 'GE' = $script:Fsr::GenericExecute
    'RD' = $script:Fsr::ReadData; 'WD' = $script:Fsr::WriteData; 'AD' = $script:Fsr::AppendData
    'REA' = $script:Fsr::ReadExtendedAttributes; 'WEA' = $script:Fsr::WriteExtendedAttributes
    'X' = $script:Fsr::ExecuteFile; 'DC' = $script:Fsr::DeleteSubdirectoriesAndFiles
    'RA' = $script:Fsr::ReadAttributes; 'WA' = $script:Fsr::WriteAttributes
}
# 表示用の代表組み合わせ（Synchronize ビットは表示判定から外す）
$script:SyncInt = [int]$script:Fsr::Synchronize
$script:ComboPerms = @(
    @(([int]$script:Fsr::FullControl    -band (-bnot $script:SyncInt)), 'F'),
    @(([int]$script:Fsr::Modify         -band (-bnot $script:SyncInt)), 'M'),
    @(([int]$script:Fsr::ReadAndExecute -band (-bnot $script:SyncInt)), 'RX'),
    @(([int]$script:Fsr::Read           -band (-bnot $script:SyncInt)), 'R'),
    @(([int]$script:Fsr::Write          -band (-bnot $script:SyncInt)), 'W'),
    @(([int]$script:Fsr::Delete         -band (-bnot $script:SyncInt)), 'D')
)

function Resolve-LoIdentity {
    param([string]$Identity)
    if ($Identity -match '^S-1-[\d-]+$') { return [System.Security.Principal.SecurityIdentifier]::new($Identity) }
    return ([System.Security.Principal.NTAccount]::new($Identity)).Translate([System.Security.Principal.SecurityIdentifier])
}

function Test-LoSidEquals {
    param($Rule, [string]$SidValue)
    try { $Rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value -eq $SidValue }
    catch { $false }
}

function Parse-LoPermSpec {
    # "(OI)(CI)RX" / "(OI)(CI)(RD,WD)" / "F" などを FileSystemRights と継承フラグに分解する
    param([string]$Spec)
    $inherit = [System.Security.AccessControl.InheritanceFlags]::None
    $prop = [System.Security.AccessControl.PropagationFlags]::None
    $rights = 0
    $rest = $Spec
    while ($rest -match '^\(([^)]*)\)(.*)$') {
        $content = $Matches[1]; $rest = $Matches[2]
        switch ($content) {
            'OI' { $inherit = $inherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit }
            'CI' { $inherit = $inherit -bor [System.Security.AccessControl.InheritanceFlags]::ContainerInherit }
            'IO' { $prop = $prop -bor [System.Security.AccessControl.PropagationFlags]::InheritOnly }
            'NP' { $prop = $prop -bor [System.Security.AccessControl.PropagationFlags]::NoPropagateInherit }
            default {
                foreach ($code in ($content -split ',')) {
                    $c = $code.Trim().ToUpper()
                    if ($script:GranularRights.ContainsKey($c)) { $rights = $rights -bor [int]$script:GranularRights[$c] }
                    elseif ($script:SimpleRights.ContainsKey($c)) { $rights = $rights -bor [int]$script:SimpleRights[$c] }
                    else { throw "不明な権限コードです: $c" }
                }
            }
        }
    }
    if ($rest) {
        $c = $rest.Trim().ToUpper()
        if ($script:SimpleRights.ContainsKey($c)) { $rights = $rights -bor [int]$script:SimpleRights[$c] }
        else { throw "不明な権限指定です: $rest" }
    }
    @{
        Rights      = [System.Security.AccessControl.FileSystemRights]$rights
        Inheritance = $inherit
        Propagation = $prop
    }
}

function Format-LoPerms {
    param([System.Security.AccessControl.FileSystemRights]$Rights, [bool]$IsDeny)
    $prefix = if ($IsDeny) { '(DENY)' } else { '' }
    $base = [int]$Rights -band (-bnot $script:SyncInt)
    foreach ($pair in $script:ComboPerms) {
        if ($base -eq $pair[0]) { return "$prefix($($pair[1]))" }
    }
    $codes = @()
    foreach ($k in @('GA', 'GR', 'GW', 'GE', 'DE', 'RC', 'WDAC', 'WO', 'RD', 'WD', 'AD', 'REA', 'WEA', 'X', 'DC', 'RA', 'WA')) {
        $v = [int]$script:GranularRights[$k]
        if ($v -ne 0 -and (([int]$Rights -band $v) -eq $v)) { $codes += $k }
    }
    if (([int]$Rights -band $script:SyncInt) -eq $script:SyncInt) { $codes += 'S' }
    if ($codes.Count -eq 0) { return "$prefix(N)" }
    return $prefix + '(' + ($codes -join ',') + ')'
}

function Format-LoAce {
    param($Rule, [bool]$IsDir)
    $s = $Rule.IdentityReference.Value + ':'
    if ($Rule.IsInherited) { $s += '(I)' }
    if ($IsDir) {
        if ($Rule.InheritanceFlags -band [System.Security.AccessControl.InheritanceFlags]::ObjectInherit) { $s += '(OI)' }
        if ($Rule.InheritanceFlags -band [System.Security.AccessControl.InheritanceFlags]::ContainerInherit) { $s += '(CI)' }
        if ($Rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) { $s += '(IO)' }
        if ($Rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::NoPropagateInherit) { $s += '(NP)' }
    }
    $s += Format-LoPerms $Rule.FileSystemRights ($Rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Deny)
    return $s
}

function Show-LoAcl {
    param([string]$Target)
    $acl = Get-LoAcl $Target
    $lp = ConvertTo-LoPath $Target
    $isDir = [IO.Directory]::Exists($lp)
    $plain = ConvertFrom-LoPath $lp
    $first = $true
    foreach ($rule in @($acl.Access)) {
        $line = Format-LoAce $rule $isDir
        if ($first) { Write-Host "$plain $line"; $first = $false }
        else { Write-Host "$(' ' * ($plain.Length + 1))$line" }
    }
    if ($first) { Write-Host $plain }
    Write-Host ''
}

function Set-LoOwner {
    param([string]$Target, [string]$Identity)
    $sid = Resolve-LoIdentity $Identity
    $lp = ConvertTo-LoPath $Target
    $bytes = New-Object 'byte[]' $sid.BinaryLength
    $sid.GetBinaryForm($bytes, 0)
    $pSid = [Runtime.InteropServices.Marshal]::AllocHGlobal($bytes.Length)
    try {
        [Runtime.InteropServices.Marshal]::Copy($bytes, 0, $pSid, $bytes.Length)
        # OWNER_SECURITY_INFORMATION = 0x1
        $rc = [LoIcacls.Native]::SetNamedSecurityInfoW($lp, 1, 0x1, $pSid, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero)
        if ($rc -ne 0) { throw [ComponentModel.Win32Exception]::new([int]$rc, "所有者の設定に失敗しました: $Target") }
    }
    finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($pSid) }
}

function Invoke-LoOp {
    param([string]$Target, $Op)
    $lp = ConvertTo-LoPath $Target
    $isDir = [IO.Directory]::Exists($lp)
    switch ($Op.Name) {
        { $_ -in 'grant', 'deny' } {
            $acl = Get-LoAcl $Target
            $type = if ($Op.Name -eq 'grant') { [System.Security.AccessControl.AccessControlType]::Allow }
                    else { [System.Security.AccessControl.AccessControlType]::Deny }
            foreach ($value in $Op.Values) {
                $idx = $value.IndexOf(':')
                if ($idx -lt 0) { throw "形式が違います（アカウント:権限 で指定）: $value" }
                $sid = Resolve-LoIdentity $value.Substring(0, $idx)
                $perm = Parse-LoPermSpec $value.Substring($idx + 1)
                if ($Op.Name -eq 'grant' -and $Op.Option -eq 'r') {
                    # 置換：既存の許可規則を先に消す
                    foreach ($rule in @($acl.Access)) {
                        if (-not $rule.IsInherited -and $rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Allow -and (Test-LoSidEquals $rule $sid.Value)) {
                            $acl.RemoveAccessRuleSpecific($rule)
                        }
                    }
                }
                if ([int]$perm.Rights -ne 0) {
                    $inherit = $perm.Inheritance; $prop = $perm.Propagation
                    if (-not $isDir) {
                        $inherit = [System.Security.AccessControl.InheritanceFlags]::None
                        $prop = [System.Security.AccessControl.PropagationFlags]::None
                    }
                    $newRule = [System.Security.AccessControl.FileSystemAccessRule]::new($sid, $perm.Rights, $inherit, $prop, $type)
                    $acl.AddAccessRule($newRule)
                }
            }
            Set-LoAcl -Path $Target -AclObject $acl
        }
        'remove' {
            $acl = Get-LoAcl $Target
            foreach ($value in $Op.Values) {
                $sid = Resolve-LoIdentity $value
                if (-not $Op.Option) {
                    $acl.PurgeAccessRules($sid)
                }
                else {
                    $wantType = if ($Op.Option -eq 'g') { [System.Security.AccessControl.AccessControlType]::Allow }
                                else { [System.Security.AccessControl.AccessControlType]::Deny }
                    foreach ($rule in @($acl.Access)) {
                        if (-not $rule.IsInherited -and $rule.AccessControlType -eq $wantType -and (Test-LoSidEquals $rule $sid.Value)) {
                            $acl.RemoveAccessRuleSpecific($rule)
                        }
                    }
                }
            }
            Set-LoAcl -Path $Target -AclObject $acl
        }
        'setowner' {
            if ($Op.Values.Count -eq 0) { throw '/setowner にはアカウントを指定してください' }
            Set-LoOwner $Target $Op.Values[0]
        }
        'inheritance' {
            $acl = Get-LoAcl $Target
            switch ($Op.Option) {
                'e' {
                    $acl.SetAccessRuleProtection($false, $false)
                    Set-LoAcl -Path $Target -AclObject $acl
                }
                { $_ -in 'd', 'r' } {
                    $newAcl = if ($isDir) { [System.Security.AccessControl.DirectorySecurity]::new() }
                              else { [System.Security.AccessControl.FileSecurity]::new() }
                    foreach ($rule in @($acl.Access)) {
                        if ($Op.Option -eq 'r' -and $rule.IsInherited) { continue }
                        $copy = [System.Security.AccessControl.FileSystemAccessRule]::new(
                            $rule.IdentityReference, $rule.FileSystemRights,
                            $rule.InheritanceFlags, $rule.PropagationFlags, $rule.AccessControlType)
                        $newAcl.AddAccessRule($copy)
                    }
                    $newAcl.SetAccessRuleProtection($true, $false)
                    Set-LoAcl -Path $Target -AclObject $newAcl
                }
                default { throw "/inheritance の指定が違います（e / d / r）: $($Op.Option)" }
            }
        }
    }
}

# ================= 引数解析と実行 =================
if (-not $Arguments -or $Arguments.Count -eq 0) {
    Write-Host '使い方: LoIcacls.ps1 <パス> [/grant "アカウント:権限"] [/deny ...] [/remove ...] [/setowner ...] [/inheritance:e|d|r] [/T] [/C] [/Q]'
    exit 1
}
$targetSpec = $Arguments[0]
$ops = New-Object 'System.Collections.ArrayList'
$recursive = $false; $continueOnError = $false; $quiet = $false
$i = 1
while ($i -lt $Arguments.Count) {
    $tok = $Arguments[$i]
    if ($tok -match '^/(grant|deny|remove|setowner|inheritance)(:(.+))?$') {
        $opName = $Matches[1].ToLower(); $opOption = $Matches[3]
        $vals = @()
        while (($i + 1) -lt $Arguments.Count -and $Arguments[$i + 1] -notmatch '^/') { $i++; $vals += $Arguments[$i] }
        [void]$ops.Add(@{ Name = $opName; Option = $opOption; Values = $vals })
    }
    elseif ($tok -ieq '/T') { $recursive = $true }
    elseif ($tok -ieq '/C') { $continueOnError = $true }
    elseif ($tok -ieq '/Q') { $quiet = $true }
    elseif ($tok -match '^/(save|restore|reset)') {
        Write-Host "未対応のオプションです: $tok"
        exit 1
    }
    else {
        Write-Host "不明な引数です: $tok"
        exit 1
    }
    $i++
}

$targets = @($targetSpec)
if (Test-LoWildcard $targetSpec) {
    $targets = @(Expand-LoWildcard $targetSpec)
    if ($targets.Count -eq 0) {
        Write-Host "パスが見つかりません: $targetSpec"
        exit 1
    }
}
if ($recursive) {
    $expanded = @()
    foreach ($t in $targets) {
        $expanded += $t
        if (Test-LoPath $t -PathType Container) {
            $expanded += @(Get-LoChildItem -Path $t -Recurse | ForEach-Object { ConvertFrom-LoPath $_.FullName })
        }
    }
    $targets = $expanded
}

$okCount = 0; $failCount = 0
foreach ($t in $targets) {
    try {
        if ($ops.Count -eq 0) {
            Show-LoAcl $t
        }
        else {
            foreach ($op in $ops) { Invoke-LoOp $t $op }
            if (-not $quiet) { Write-Host "processed file: $t" }
        }
        $okCount++
    }
    catch {
        $failCount++
        Write-Host "Failed processing $t : $($_.Exception.Message)"
        if (-not $continueOnError) { break }
    }
}
if (-not $quiet) { Write-Host "Successfully processed $okCount files; Failed processing $failCount files" }
if ($failCount -gt 0) { exit 1 } else { exit 0 }

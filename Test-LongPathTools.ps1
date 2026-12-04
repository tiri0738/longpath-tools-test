# Test-LongPathTools.ps1
# LongPathTools.ps1 の自己テスト（Windows PowerShell 5.1 専用）
# 使い方: LongPathTools.ps1 と同じフォルダに置き、PS 5.1 で実行するだけ。
# $env:TEMP 配下に一時フォルダを作り、260文字超の深い階層で各関数を検証し、
# 最後に自動で掃除します。本番フォルダには一切触りません。

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here 'LongPathTools.ps1')
. (Join-Path $here 'ConvertTo-LoCommand.ps1')

$script:results = @()
function Test-SidEquals {
    # ACEの IdentityReference は NTAccount（表示名）で返ることがあるため、SIDに変換して比較する
    param($Rule, [string]$Sid)
    try { $Rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value -eq $Sid }
    catch { $false }
}
function Assert-Test {
    param([string]$Name, [scriptblock]$Body)
    try {
        $ok = & $Body
        if ($ok) { $script:results += [pscustomobject]@{ Test = $Name; Result = 'PASS' } }
        else     { $script:results += [pscustomobject]@{ Test = $Name; Result = 'FAIL (returned false)' } }
    } catch {
        $script:results += [pscustomobject]@{ Test = $Name; Result = "FAIL (exception: $($_.Exception.Message))" }
    }
}

$base = Join-Path $env:TEMP ('LongPathTest_' + [guid]::NewGuid().ToString('N'))
# 1階層40文字 × 8階層 = パス長 300文字超を狙う
$seg = 'a' * 40
$deep = $base
1..8 | ForEach-Object { $deep = "$deep\$seg$_" }
$fileName = 'testfile.txt'
$deepFile = "$deep\$fileName"
Write-Host "Base : $base"
Write-Host "Deep : $deepFile (length $($deepFile.Length))"

try {
    Assert-Test 'ConvertTo-LoPath: 260超パスで例外なく変換できる' {
        $lp = ConvertTo-LoPath $deepFile
        $lp.StartsWith('\\?\') -and $lp.Length -gt 260
    }

    Assert-Test 'ConvertTo-LoPath: .. を含むパスが正規化される' {
        $lp = ConvertTo-LoPath "$deep\sub\..\$fileName"
        ($lp -notmatch '\.\.') -and $lp.EndsWith($fileName)
    }

    Assert-Test 'ConvertTo-LoPath: FileSystem以外（HKLM:）を拒否する' {
        try { ConvertTo-LoPath 'HKLM:\SOFTWARE' | Out-Null; $false }
        catch { $true }
    }

    Assert-Test 'New-LoItem + Test-LoPath: 深い階層を作成できる' {
        New-LoItem $deep | Out-Null
        Test-LoPath $deep
    }

    Assert-Test 'ファイル作成（.NET API）＋ Test-LoPath' {
        [IO.File]::WriteAllText((ConvertTo-LoPath $deepFile), 'hello long path')
        Test-LoPath $deepFile
    }

    Assert-Test 'Get-LoChildItem -Recurse: 深い階層のファイルを列挙できる' {
        $items = @(Get-LoChildItem $base -Recurse -File)
        $items.Count -ge 1 -and ($items | Where-Object { $_.Name -eq $fileName })
    }

    Assert-Test 'Get-LoChildItem: ファイルを直接指定するとそのファイルが返る' {
        $items = @(Get-LoChildItem $deepFile)
        $items.Count -eq 1 -and $items[0].Name -eq $fileName
    }

    Assert-Test 'Get-LoChildItem: ファイル直接指定で -Filter が効く（不一致は0件）' {
        $items = @(Get-LoChildItem $deepFile -Filter '*.xyz')
        $items.Count -eq 0
    }

    Assert-Test 'Get-LoChildItem -Depth 1: 2階層目のフォルダまで返る' {
        $items = @(Get-LoChildItem $base -Depth 1 -Directory)
        $items.Count -eq 2
    }

    Assert-Test 'Get-LoChildItem -Depth: ファイルのある階層まで指定しないと届かない' {
        $shallow = @(Get-LoChildItem $base -Depth 7 -File)
        $deepEnough = @(Get-LoChildItem $base -Depth 8 -File)
        $shallow.Count -eq 0 -and $deepEnough.Count -eq 1
    }

    $copyDest = "$base\copy\$seg-copy"
    Assert-Test 'Copy-LoItem: 深い階層へコピーできる' {
        Copy-LoItem $deepFile "$copyDest\$fileName"
        Test-LoPath "$copyDest\$fileName"
    }

    $moveDest = "$base\move\$seg-move"
    Assert-Test 'Move-LoItem: 同一ボリューム内で移動できる' {
        Move-LoItem "$copyDest\$fileName" "$moveDest\$fileName"
        (Test-LoPath "$moveDest\$fileName") -and -not (Test-LoPath "$copyDest\$fileName")
    }

    # ---- ワイルドカード テスト ----
    [IO.File]::WriteAllText((ConvertTo-LoPath "$deep\a1.log"), 'log1')
    [IO.File]::WriteAllText((ConvertTo-LoPath "$deep\a2.log"), 'log2')
    [IO.File]::WriteAllText((ConvertTo-LoPath "$deep\b1.txt"), 'txt')

    Assert-Test 'Get-LoChildItem: ワイルドカード（*.log）で一致分だけ返る' {
        $items = @(Get-LoChildItem "$deep\*.log")
        $items.Count -eq 2
    }

    Assert-Test 'Get-LoChildItem: ワイルドカード不一致は0件' {
        $items = @(Get-LoChildItem "$deep\*.xyz" -ErrorAction SilentlyContinue)
        $items.Count -eq 0
    }

    Assert-Test 'Get-LoChildItem: パス中間のワイルドカードが展開できる' {
        $parts = $deepFile -split '\\'
        $parts[[int]($parts.Count / 2)] = '*'
        $items = @(Get-LoChildItem ($parts -join '\'))
        $items.Count -eq 1 -and $items[0].Name -eq $fileName
    }

    Assert-Test 'Test-LoPath: ワイルドカード対応' {
        (Test-LoPath "$deep\*.log") -and -not (Test-LoPath "$deep\*.xyz")
    }

    Assert-Test 'Copy-LoItem: ワイルドカードで複数ファイルをコピーできる' {
        New-LoItem "$base\wildcopy" | Out-Null
        Copy-LoItem "$deep\*.log" "$base\wildcopy" | Out-Null
        (Test-LoPath "$base\wildcopy\a1.log") -and (Test-LoPath "$base\wildcopy\a2.log")
    }

    Assert-Test 'Remove-LoItem: ワイルドカードで複数ファイルを削除できる' {
        [IO.File]::WriteAllText((ConvertTo-LoPath "$deep\c1.tmp"), 'x')
        [IO.File]::WriteAllText((ConvertTo-LoPath "$deep\c2.tmp"), 'x')
        Remove-LoItem "$deep\*.tmp" -Force
        -not (Test-LoPath "$deep\c1.tmp") -and -not (Test-LoPath "$deep\c2.tmp") -and (Test-LoPath "$deep\a1.log")
    }

    # ---- 追加オプション テスト ----
    Assert-Test 'LiteralPath: 角括弧を含むファイル名をそのまま扱える' {
        [IO.File]::WriteAllText((ConvertTo-LoPath "$deep\data[1].txt"), 'x')
        $items = @(Get-LoChildItem -LiteralPath "$deep\data[1].txt")
        $items.Count -eq 1 -and $items[0].Name -eq 'data[1].txt' -and (Test-LoPath -LiteralPath "$deep\data[1].txt")
    }

    Assert-Test 'Get-LoChildItem -Include: 一致するものだけ返る' {
        $items = @(Get-LoChildItem $deep -File -Include '*.log')
        $items.Count -eq 2
    }

    Assert-Test 'Get-LoChildItem -Exclude: 一致するものが除外される' {
        $all = @(Get-LoChildItem $deep -File)
        $ex = @(Get-LoChildItem $deep -File -Exclude '*.log')
        $ex.Count -eq ($all.Count - 2)
    }

    Assert-Test 'Get-LoChildItem -Name: 名前（文字列）だけ返る' {
        $names = @(Get-LoChildItem $deep -Name)
        ($names -contains 'a1.log') -and ($names[0] -is [string])
    }

    Assert-Test 'Get-LoChildItem -Attributes: 属性で絞れる' {
        $b1 = ConvertTo-LoPath "$deep\b1.txt"
        [IO.File]::SetAttributes($b1, [IO.FileAttributes]::Hidden)
        try {
            $items = @(Get-LoChildItem $deep -File -Attributes Hidden)
            $items.Count -eq 1 -and $items[0].Name -eq 'b1.txt'
        }
        finally { [IO.File]::SetAttributes($b1, [IO.FileAttributes]::Normal) }
    }

    Assert-Test 'Get-LoItem: ファイル/フォルダ自体とワイルドカード' {
        ((Get-LoItem $deepFile).Name -eq $fileName) -and (@(Get-LoItem "$deep\*.log").Count -eq 2)
    }

    Assert-Test 'Test-LoPath -PathType: Leaf/Container を区別できる' {
        (Test-LoPath "$deep\a1.log" -PathType Leaf) -and
        -not (Test-LoPath "$deep\a1.log" -PathType Container) -and
        (Test-LoPath $deep -PathType Container)
    }

    Assert-Test 'Copy-LoItem -Recurse: フォルダを丸ごとコピーできる' {
        New-LoItem "$base\srcdir\sub" | Out-Null
        [IO.File]::WriteAllText((ConvertTo-LoPath "$base\srcdir\root.txt"), 'r')
        [IO.File]::WriteAllText((ConvertTo-LoPath "$base\srcdir\sub\nested.txt"), 'n')
        Copy-LoItem "$base\srcdir" "$base\dstdir" -Recurse | Out-Null
        (Test-LoPath "$base\dstdir\root.txt") -and (Test-LoPath "$base\dstdir\sub\nested.txt")
    }

    Assert-Test 'Copy-LoItem -Recurse -Exclude: 除外ファイルはコピーされない' {
        Copy-LoItem "$base\srcdir" "$base\dstdir2" -Recurse -Exclude 'nested.txt' | Out-Null
        (Test-LoPath "$base\dstdir2\root.txt") -and -not (Test-LoPath "$base\dstdir2\sub\nested.txt")
    }

    Assert-Test 'Move-LoItem -Force: 既存ファイルを上書きできる（-Forceなしでは失敗）' {
        New-LoItem "$base\mvtest" | Out-Null
        [IO.File]::WriteAllText((ConvertTo-LoPath "$base\mvtest\m1.txt"), 'AAA')
        [IO.File]::WriteAllText((ConvertTo-LoPath "$base\mvtest\m2.txt"), 'BBB')
        Move-LoItem "$base\mvtest\m1.txt" "$base\mvtest\m2.txt" -ErrorAction SilentlyContinue
        $before = [IO.File]::ReadAllText((ConvertTo-LoPath "$base\mvtest\m2.txt"))
        Move-LoItem "$base\mvtest\m1.txt" "$base\mvtest\m2.txt" -Force
        $after = [IO.File]::ReadAllText((ConvertTo-LoPath "$base\mvtest\m2.txt"))
        $before -eq 'BBB' -and $after -eq 'AAA' -and -not (Test-LoPath "$base\mvtest\m1.txt")
    }

    Assert-Test 'Rename-LoItem: 名前を変更できる' {
        $renamed = Rename-LoItem "$base\mvtest\m2.txt" 'renamed.txt' -PassThru
        $renamed.Name -eq 'renamed.txt' -and (Test-LoPath "$base\mvtest\renamed.txt") -and -not (Test-LoPath "$base\mvtest\m2.txt")
    }

    Assert-Test 'New-LoItem -ItemType File: ファイル作成と -Value、既存エラー' {
        New-LoItem "$base\newfile.txt" -ItemType File -Value 'hello' | Out-Null
        $ok1 = [IO.File]::ReadAllText((ConvertTo-LoPath "$base\newfile.txt")) -eq 'hello'
        New-LoItem "$base\newfile.txt" -ItemType File -Value 'overwrite?' -ErrorAction SilentlyContinue
        $ok2 = [IO.File]::ReadAllText((ConvertTo-LoPath "$base\newfile.txt")) -eq 'hello'
        New-LoItem "$base\newfile.txt" -ItemType File -Value 'forced' -Force | Out-Null
        $ok3 = [IO.File]::ReadAllText((ConvertTo-LoPath "$base\newfile.txt")) -eq 'forced'
        $ok1 -and $ok2 -and $ok3
    }

    Assert-Test 'Remove-LoItem -Recurse -Exclude: 除外ファイルだけ残る' {
        Remove-LoItem $deep -Recurse -Force -Exclude '*.log'
        (Test-LoPath "$deep\a1.log") -and (Test-LoPath "$deep\a2.log") -and
        -not (Test-LoPath "$deep\$fileName") -and -not (Test-LoPath "$deep\b1.txt")
    }

    # ---- ACL テスト ----
    Assert-Test 'Get-LoAcl: 深い階層のACL（SDDL・所有者）を取得できる' {
        $acl = Get-LoAcl $deep
        $acl -and $acl.Sddl -and $acl.Owner -and @($acl.Access).Count -ge 1
    }

    Assert-Test 'Grant-LoAccess: Everyone(S-1-1-0) に AppendData を付与できる' {
        Grant-LoAccess $deep -Identity 'S-1-1-0' -Rights AppendData
        $acl = Get-LoAcl $deep
        $rule = $acl.Access | Where-Object {
            (Test-SidEquals $_ 'S-1-1-0') -and -not $_.IsInherited -and
            ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::AppendData)
        }
        [bool]$rule
    }

    $deep2 = "$base\acl2\$seg-acl2"
    Assert-Test 'Set-LoAcl: 別フォルダへACLをコピーできる' {
        New-LoItem $deep2 | Out-Null
        Set-LoAcl $deep2 -AclObject (Get-LoAcl $deep)
        $acl2 = Get-LoAcl $deep2
        $rule = $acl2.Access | Where-Object {
            (Test-SidEquals $_ 'S-1-1-0') -and -not $_.IsInherited -and
            ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::AppendData)
        }
        [bool]$rule
    }

    Assert-Test 'Revoke-LoAccess: 付与した規則を削除できる' {
        Revoke-LoAccess $deep -Identity 'S-1-1-0'
        $acl = Get-LoAcl $deep
        $rule = $acl.Access | Where-Object {
            (Test-SidEquals $_ 'S-1-1-0') -and -not $_.IsInherited
        }
        -not [bool]$rule
    }

    # ---- LoIcacls テスト ----
    $loIcacls = Join-Path $here 'LoIcacls.ps1'
    Assert-Test 'LoIcacls /grant: 権限を付与できる（継承フラグ付き）' {
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $loIcacls $deep /grant 'S-1-1-0:(OI)(CI)RX' /Q 2>&1
        $code = $LASTEXITCODE
        $acl = Get-LoAcl $deep
        $rules = @($acl.Access | Where-Object { (Test-SidEquals $_ 'S-1-1-0') -and -not $_.IsInherited })
        $desc = ($rules | ForEach-Object { "$($_.FileSystemRights)/$($_.InheritanceFlags)/$($_.PropagationFlags)" }) -join ';'
        if ($code -ne 0) { throw "exit=$code out=[$($out -join '|')] rules=[$desc]" }
        $rule = $rules | Select-Object -First 1
        if (-not ([bool]$rule -and
            $rule.FileSystemRights -eq [System.Security.AccessControl.FileSystemRights]::ReadAndExecute -and
            ($rule.InheritanceFlags -band [System.Security.AccessControl.InheritanceFlags]::ContainerInherit) -ne 0)) {
            throw "assert failed rules=[$desc]"
        }
        $true
    }

    Assert-Test 'LoIcacls 表示: (RX) を含む icacls 形式で出る' {
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $loIcacls $deep
        $code = $LASTEXITCODE
        $text = $out -join "`n"
        $code -eq 0 -and $text -match '\(RX\)' -and $text -match 'Successfully processed 1 files'
    }

    Assert-Test 'LoIcacls /grant:r: 既存の付与が置き換わる' {
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $loIcacls $deep /grant:r 'S-1-1-0:R' /Q 2>&1
        $code = $LASTEXITCODE
        $acl = Get-LoAcl $deep
        $rules = @($acl.Access | Where-Object { (Test-SidEquals $_ 'S-1-1-0') -and -not $_.IsInherited })
        $desc = ($rules | ForEach-Object { "$($_.FileSystemRights)/$($_.InheritanceFlags)" }) -join ';'
        if ($code -ne 0) { throw "exit=$code out=[$($out -join '|')] rules=[$desc]" }
        $rule = $rules | Select-Object -First 1
        if (-not ([bool]$rule -and $rule.FileSystemRights -eq [System.Security.AccessControl.FileSystemRights]::Read)) {
            throw "assert failed rules=[$desc]"
        }
        $true
    }

    Assert-Test 'LoIcacls /deny と /remove' {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $loIcacls $deep /deny 'S-1-1-0:W' /Q | Out-Null
        if ($LASTEXITCODE -ne 0) { return $false }
        $acl = Get-LoAcl $deep
        $deny = $acl.Access | Where-Object { (Test-SidEquals $_ 'S-1-1-0') -and $_.AccessControlType -eq 'Deny' -and -not $_.IsInherited }
        if (-not $deny) { return $false }
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $loIcacls $deep /remove 'S-1-1-0' /Q | Out-Null
        if ($LASTEXITCODE -ne 0) { return $false }
        $acl2 = Get-LoAcl $deep
        $left = $acl2.Access | Where-Object { (Test-SidEquals $_ 'S-1-1-0') -and -not $_.IsInherited }
        -not [bool]$left
    }

    Assert-Test 'LoIcacls /inheritance:d と :e' {
        $idir = "$base\ictest"
        New-LoItem $idir | Out-Null
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $loIcacls $idir /inheritance:d /Q | Out-Null
        if ($LASTEXITCODE -ne 0) { return $false }
        $aclD = Get-LoAcl $idir
        if (-not $aclD.AreAccessRulesProtected) { return $false }
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $loIcacls $idir /inheritance:e /Q | Out-Null
        if ($LASTEXITCODE -ne 0) { return $false }
        $aclE = Get-LoAcl $idir
        -not $aclE.AreAccessRulesProtected
    }

    Assert-Test 'LoIcacls /T: 子フォルダ・ファイルにも適用される' {
        New-LoItem "$base\ictree\sub" | Out-Null
        [IO.File]::WriteAllText((ConvertTo-LoPath "$base\ictree\sub\f.txt"), 'x')
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $loIcacls "$base\ictree" /grant 'S-1-1-0:R' /T /Q | Out-Null
        if ($LASTEXITCODE -ne 0) { return $false }
        $aclF = Get-LoAcl "$base\ictree\sub\f.txt"
        $rule = $aclF.Access | Where-Object { (Test-SidEquals $_ 'S-1-1-0') -and -not $_.IsInherited }
        [bool]$rule
    }

    Assert-Test 'LoIcacls /setowner: 所有者を変更できる' {
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        $odir = "$base\icowner"
        New-LoItem $odir | Out-Null
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $loIcacls $odir /setowner $me /Q | Out-Null
        if ($LASTEXITCODE -ne 0) { return $false }
        (Get-LoAcl $odir).Owner -eq $me
    }

    Assert-Test 'Remove-LoItem -Recurse: 深い階層ごと削除できる' {
        Remove-LoItem $base -Recurse -Force
        -not (Test-LoPath $base)
    }

    # ---- ConvertTo-LoCommand テスト ----
    Assert-Test 'ConvertTo-LoCommand: 基本変換とパイプライン' {
        (ConvertTo-LoCommand 'Get-ChildItem C:\data -Recurse | Remove-Item -Force') -eq 'Get-LoChildItem C:\data -Recurse | Remove-LoItem -Force'
    }

    Assert-Test 'ConvertTo-LoCommand: 文字列の中は変換されない' {
        (ConvertTo-LoCommand 'Write-Host "Get-ChildItem"') -eq 'Write-Host "Get-ChildItem"'
    }

    Assert-Test 'ConvertTo-LoCommand: エイリアスは -IncludeAliases のときだけ変換される' {
        $plain = ConvertTo-LoCommand 'gci C:\data'
        $withAlias = ConvertTo-LoCommand 'gci C:\data' -IncludeAliases
        $plain -eq 'gci C:\data' -and $withAlias -eq 'Get-LoChildItem C:\data'
    }

    Assert-Test 'ConvertTo-LoCommand: Test-Path / Rename-Item / Get-Item の変換' {
        (ConvertTo-LoCommand 'if (Test-Path $p) { Rename-Item $p new.txt; Get-Item $p }') -eq 'if (Test-LoPath $p) { Rename-LoItem $p new.txt; Get-LoItem $p }'
    }

    Assert-Test 'ConvertTo-LoCommand: 対象外コマンドはそのまま' {
        (ConvertTo-LoCommand 'Get-Content file.txt | Select-Object -First 3') -eq 'Get-Content file.txt | Select-Object -First 3'
    }
}
finally {
    # テストが途中で失敗しても掃除する（\\?\ 付きで直接削除）
    try {
        $lpBase = ConvertTo-LoPath $base
        if ([IO.Directory]::Exists($lpBase)) { [IO.Directory]::Delete($lpBase, $true) }
    } catch { Write-Warning "Cleanup failed: $base ($($_.Exception.Message))" }
}

Write-Host ''
$script:results | Format-Table -AutoSize
$script:results | Where-Object { $_.Result -ne 'PASS' } | ForEach-Object { Write-Host "FAILED: $($_.Test) => $($_.Result)" }
$pass = @($script:results | Where-Object { $_.Result -eq 'PASS' }).Count
Write-Host "Result: $pass / $($script:results.Count) PASS"
if ($pass -ne $script:results.Count) { exit 1 }

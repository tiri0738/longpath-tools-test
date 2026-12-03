# Test-LongPathTools.ps1
# LongPathTools.ps1 の自己テスト（Windows PowerShell 5.1 専用）
# 使い方: LongPathTools.ps1 と同じフォルダに置き、PS 5.1 で実行するだけ。
# $env:TEMP 配下に一時フォルダを作り、260文字超の深い階層で各関数を検証し、
# 最後に自動で掃除します。本番フォルダには一切触りません。

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here 'LongPathTools.ps1')

$script:results = @()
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
    Assert-Test 'ConvertTo-LongPath: 260超パスで例外なく変換できる' {
        $lp = ConvertTo-LongPath $deepFile
        $lp.StartsWith('\\?\') -and $lp.Length -gt 260
    }

    Assert-Test 'ConvertTo-LongPath: .. を含むパスが正規化される' {
        $lp = ConvertTo-LongPath "$deep\sub\..\$fileName"
        ($lp -notmatch '\.\.') -and $lp.EndsWith($fileName)
    }

    Assert-Test 'ConvertTo-LongPath: FileSystem以外（HKLM:）を拒否する' {
        try { ConvertTo-LongPath 'HKLM:\SOFTWARE' | Out-Null; $false }
        catch { $true }
    }

    Assert-Test 'New-LongDirectory + Test-LongPath: 深い階層を作成できる' {
        New-LongDirectory $deep | Out-Null
        Test-LongPath $deep
    }

    Assert-Test 'ファイル作成（.NET API）＋ Test-LongPath' {
        [IO.File]::WriteAllText((ConvertTo-LongPath $deepFile), 'hello long path')
        Test-LongPath $deepFile
    }

    Assert-Test 'Get-LongChildItem -Recurse: 深い階層のファイルを列挙できる' {
        $items = @(Get-LongChildItem $base -Recurse -File)
        $items.Count -ge 1 -and ($items | Where-Object { $_.Name -eq $fileName })
    }

    Assert-Test 'Get-LongChildItem: ファイルを直接指定するとそのファイルが返る' {
        $items = @(Get-LongChildItem $deepFile)
        $items.Count -eq 1 -and $items[0].Name -eq $fileName
    }

    Assert-Test 'Get-LongChildItem: ファイル直接指定で -Filter が効く（不一致は0件）' {
        $items = @(Get-LongChildItem $deepFile -Filter '*.xyz')
        $items.Count -eq 0
    }

    $copyDest = "$base\copy\$seg-copy"
    Assert-Test 'Copy-LongItem: 深い階層へコピーできる' {
        Copy-LongItem $deepFile "$copyDest\$fileName"
        Test-LongPath "$copyDest\$fileName"
    }

    $moveDest = "$base\move\$seg-move"
    Assert-Test 'Move-LongItem: 同一ボリューム内で移動できる' {
        Move-LongItem "$copyDest\$fileName" "$moveDest\$fileName"
        (Test-LongPath "$moveDest\$fileName") -and -not (Test-LongPath "$copyDest\$fileName")
    }

    Assert-Test 'Remove-LongItem -Recurse: 深い階層ごと削除できる' {
        Remove-LongItem $base -Recurse -Force
        -not (Test-LongPath $base)
    }
}
finally {
    # テストが途中で失敗しても掃除する（\\?\ 付きで直接削除）
    try {
        $lpBase = ConvertTo-LongPath $base
        if ([IO.Directory]::Exists($lpBase)) { [IO.Directory]::Delete($lpBase, $true) }
    } catch { Write-Warning "Cleanup failed: $base ($($_.Exception.Message))" }
}

Write-Host ''
$script:results | Format-Table -AutoSize
$script:results | Where-Object { $_.Result -ne 'PASS' } | ForEach-Object { Write-Host "FAILED: $($_.Test) => $($_.Result)" }
$pass = @($script:results | Where-Object { $_.Result -eq 'PASS' }).Count
Write-Host "Result: $pass / $($script:results.Count) PASS"
if ($pass -ne $script:results.Count) { exit 1 }

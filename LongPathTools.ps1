# LongPathTools.ps1
# PowerShell 5.1 用：260文字(MAX_PATH)を超えるパスでも使えるファイル操作ラッパー
# 実装方針：\\?\ / \\?\UNC\ プレフィックス + .NET API
# レビュー反映：ChatGPT（単一走査・スタック走査・再解析ポイント回避・-File/-Directory両指定対応）
#              Gemini（AllDirectories廃止・フォルダ単位で例外を握って継続・相対パスはPSの現在位置基準・パイプライン対応）
#              Kimi（UNC含む全パスの正規化・ファイルパス指定時はそのファイル自体を返す）
# 第2ラウンド反映：Kimi（GetFullPath自体が長パスで例外→手動正規化にフォールバック／throw→Write-Error化）
#              ChatGPT（FileSystem以外のプロバイダーを拒否／列挙不完全なら再帰削除を中止）
#              Gemini（Path.Combine回避し手動結合／削除は1件失敗しても継続）
# 使い方： . .\LongPathTools.ps1  で読み込んでから各関数を使う

function Resolve-PathSegments {
    # [IO.Path]::GetFullPath が長パスで例外を投げる環境向けの手動正規化（'.' '..' の解消）
    param([Parameter(Mandatory)][string]$Path)
    $p = $Path -replace '/', '\'
    $root = $null; $rest = $null
    if ($p -match '^\\\\([^\\]+)\\([^\\]+)\\?(.*)$') { $root = "\\$($Matches[1])\$($Matches[2])"; $rest = $Matches[3] }
    elseif ($p -match '^([a-zA-Z]:)\\?(.*)$')        { $root = $Matches[1]; $rest = $Matches[2] }
    else { return $null }
    $segs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($s in ($rest -split '\\')) {
        if ($s -eq '' -or $s -eq '.') { continue }
        if ($s -eq '..') { if ($segs.Count -gt 0) { $segs.RemoveAt($segs.Count - 1) }; continue }
        $segs.Add($s)
    }
    if ($segs.Count -eq 0) { return $root }
    return $root + '\' + ($segs -join '\')
}

function ConvertTo-LongPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('FullName')]
        [string]$Path
    )
    process {
        if ([string]::IsNullOrWhiteSpace($Path)) { return }
        # すでに \\?\ 付きならそのまま
        if ($Path -match '^\\\\\?\\') { return $Path }
        # PSドライブ・相対パスを現在の場所で解決（FileSystemプロバイダー以外は対象外）
        $provider = $null; $drive = $null
        try {
            $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path, [ref]$provider, [ref]$drive)
        }
        catch { $resolved = $Path }
        if ($provider -and $provider.Name -ne 'FileSystem') { throw "FileSystem provider only: $Path" }
        # '.' '..' の正規化。GetFullPath は260文字超で PathTooLongException を投げるため、
        # 失敗したら手動正規化にフォールバックする（本関数の主用途が長パスなので必須）
        try   { $full = [IO.Path]::GetFullPath($resolved) }
        catch {
            $full = Resolve-PathSegments $resolved
            if (-not $full) { return }
        }
        if ($full -match '^\\\\') { return '\\?\UNC\' + $full.TrimStart('\') }
        return '\\?\' + $full
    }
}

function ConvertFrom-LongPath {
    # \\?\UNC\server\... -> \\server\... / \\?\C:\... -> C:\... （表示・受け渡し用）
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('FullName')]
        [string]$Path
    )
    process {
        if ($Path -match '^\\\\\?\\UNC\\') { return '\\' + $Path.Substring(8) }
        if ($Path -match '^\\\\\?\\')      { return $Path.Substring(4) }
        return $Path
    }
}

function Get-LongChildItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('FullName')]
        [string[]]$Path,
        [string]$Filter = '*',
        [switch]$Recurse,
        [switch]$File,
        [switch]$Directory
    )
    begin {
        # 両方指定したら両方出す（gciの直感に合わせる）
        $includeFiles = (-not $Directory) -or $File
        $includeDirs  = (-not $File) -or $Directory
    }
    process {
        foreach ($inputPath in $Path) {
            $root = ConvertTo-LongPath $inputPath
            if (-not $root) { continue }
            # ファイルを直接指定されたら、そのファイル自体を返す（gciと同じ挙動）
            if ([IO.File]::Exists($root)) {
                if ($includeFiles -and ([IO.Path]::GetFileName($root) -like $Filter)) { [IO.FileInfo]::new($root) }
                continue
            }
            if (-not [IO.Directory]::Exists($root)) {
                Write-Error "Directory not found: $inputPath" -Category ObjectNotFound -TargetObject $inputPath
                continue
            }
            # スタック方式の走査：フォルダ単位で例外を握るので、
            # アクセス拒否があっても列挙全体は止まらない
            $stack = New-Object 'System.Collections.Generic.Stack[string]'
            $stack.Push($root)
            while ($stack.Count -gt 0) {
                $current = $stack.Pop()
                try {
                    $dirInfo = [IO.DirectoryInfo]::new($current)
                    foreach ($item in $dirInfo.EnumerateFileSystemInfos('*')) {
                        $matched = $item.Name -like $Filter
                        if ($item -is [IO.DirectoryInfo]) {
                            if ($Recurse) {
                                # ジャンクション/シンボリックリンクは無限ループ防止のため潜らない
                                if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
                                    $stack.Push($item.FullName)
                                }
                            }
                            if ($includeDirs -and $matched) { $item }
                        }
                        else {
                            if ($includeFiles -and $matched) { $item }
                        }
                    }
                }
                catch {
                    Write-Warning "列挙スキップ: $(ConvertFrom-LongPath $current) ($($_.Exception.Message))"
                    continue
                }
            }
        }
    }
}

function Copy-LongItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('FullName')]
        [string]$Path,
        [Parameter(Mandatory)]
        [string]$Destination,
        [switch]$Force
    )
    process {
        $src = ConvertTo-LongPath $Path
        $dst = ConvertTo-LongPath $Destination
        if (-not [IO.File]::Exists($src)) {
            Write-Error "Source file not found: $Path" -Category ObjectNotFound -TargetObject $Path
            return
        }
        # コピー先が既存フォルダならファイル名を付ける（Copy-Item風）
        # \\?\ 付きパスでは Path.Combine が不安定なことがあるため手動で結合する
        if ([IO.Directory]::Exists($dst)) {
            $dst = $dst.TrimEnd('\') + '\' + [IO.Path]::GetFileName($src.TrimEnd('\'))
        }
        # コピー先の親フォルダが無ければ作る（GetDirectoryName は長パスで例外になり得るため手動で切り出す）
        $parent = $dst.Substring(0, $dst.LastIndexOf('\'))
        if ($parent -and -not [IO.Directory]::Exists($parent)) { [IO.Directory]::CreateDirectory($parent) | Out-Null }
        if ([IO.File]::Exists($dst) -and -not $Force) {
            Write-Error "Destination already exists: $Destination" -Category ResourceExists -TargetObject $Destination
            return
        }
        [IO.File]::Copy($src, $dst, [bool]$Force)
        [IO.FileInfo]::new($dst)
    }
}

function Move-LongItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('FullName')]
        [string]$Path,
        [Parameter(Mandatory)]
        [string]$Destination
    )
    process {
        $src = ConvertTo-LongPath $Path
        $dst = ConvertTo-LongPath $Destination
        if ([IO.Directory]::Exists($dst)) {
            $dst = $dst.TrimEnd('\') + '\' + [IO.Path]::GetFileName($src.TrimEnd('\'))
        }
        # 移動先の親フォルダが無ければ作る（手動で切り出す理由は Copy-LongItem と同じ）
        $parent = $dst.Substring(0, $dst.LastIndexOf('\'))
        if ($parent -and -not [IO.Directory]::Exists($parent)) { [IO.Directory]::CreateDirectory($parent) | Out-Null }
        # 注意：File.Move / Directory.Move は同一ボリューム内のみ。ドライブをまたぐ移動は Copy→Remove で代替すること
        if ([IO.File]::Exists($src))           { [IO.File]::Move($src, $dst) }
        elseif ([IO.Directory]::Exists($src))  { [IO.Directory]::Move($src, $dst) }
        else { Write-Error "Path not found: $Path" -Category ObjectNotFound -TargetObject $Path }
    }
}

function Remove-LongItem {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('FullName')]
        [string]$Path,
        [switch]$Recurse,
        [switch]$Force
    )
    process {
        if ($Force) { $ConfirmPreference = 'None' }
        $lp = ConvertTo-LongPath $Path
        if (-not $lp) { return }
        if ([IO.File]::Exists($lp)) {
            if ($PSCmdlet.ShouldProcess($Path, 'Remove File')) {
                # 読み取り専用だと Delete が失敗するので属性を外す
                [IO.File]::SetAttributes($lp, [IO.FileAttributes]::Normal)
                [IO.File]::Delete($lp)
            }
        }
        elseif ([IO.Directory]::Exists($lp)) {
            if ($PSCmdlet.ShouldProcess($Path, 'Remove Directory')) {
                if ($Recurse) {
                    # 列挙が不完全（アクセス拒否等）なら、消し残し事故を防ぐため削除自体を中止する
                    $enumWarnings = @(); $enumErrors = @()
                    $items = @(Get-LongChildItem -Path $lp -Recurse -WarningVariable enumWarnings -ErrorVariable enumErrors)
                    if ($enumWarnings.Count -gt 0 -or $enumErrors.Count -gt 0) {
                        Write-Error "列挙が不完全なため削除を中止しました: $Path" -Category IncompleteParse -TargetObject $Path
                        return
                    }
                    # 深い順（区切り文字数→文字数）に並べ、1件の失敗で全体が止まらないよう個別に例外を握る
                    $depthKey = { '{0:D6}|{1:D8}' -f ($_.FullName -split '\\').Count, $_.FullName.Length }
                    foreach ($it in ($items | Sort-Object $depthKey -Descending)) {
                        try { [IO.File]::SetAttributes($it.FullName, [IO.FileAttributes]::Normal) } catch {}
                    }
                    foreach ($it in ($items | Where-Object { $_ -is [IO.FileInfo] } | Sort-Object $depthKey -Descending)) {
                        try { [IO.File]::Delete($it.FullName) } catch { Write-Warning "削除失敗: $($it.FullName) ($($_.Exception.Message))" }
                    }
                    foreach ($it in ($items | Where-Object { $_ -is [IO.DirectoryInfo] } | Sort-Object $depthKey -Descending)) {
                        try { [IO.Directory]::Delete($it.FullName, $false) } catch { Write-Warning "削除失敗: $($it.FullName) ($($_.Exception.Message))" }
                    }
                }
                try { [IO.Directory]::Delete($lp, $false) }
                catch { Write-Error "削除に失敗しました（空でないフォルダには -Recurse が必要です）: $Path" -TargetObject $Path }
            }
        }
        else {
            Write-Error "Path not found: $Path" -Category ObjectNotFound -TargetObject $Path
        }
    }
}

function New-LongDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('FullName')]
        [string]$Path
    )
    process {
        $lp = ConvertTo-LongPath $Path
        [IO.DirectoryInfo]::new([IO.Directory]::CreateDirectory($lp).FullName)
    }
}

function Test-LongPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('FullName')]
        [string]$Path
    )
    process {
        $lp = ConvertTo-LongPath $Path
        if (-not $lp) { return $false }
        # 注意：アクセス拒否の場合も false になる（.NETの仕様）
        [IO.File]::Exists($lp) -or [IO.Directory]::Exists($lp)
    }
}

# 使用例：
#   Get-LongChildItem '\\server\share\deep\folder' -Recurse -File | Where-Object Length -gt 100MB
#   Get-LongChildItem '\\server\share\temp' -Recurse -File -Filter '*.tmp' | Remove-LongItem -WhatIf
#   Get-LongChildItem '\\server\share\folder' -Recurse -File | Copy-LongItem -Destination 'D:\backup'
# 注意：戻り値の FullName は \\?\UNC\... 形式。標準コマンドレットへ渡すと失敗することがあるので、
#       表示や受け渡しには ConvertFrom-LongPath でプレフィックスを外すこと。
# 注意：-Filter は .NET Framework のワイルドカード仕様で *.htm が *.html にも一致することがある。
#       厳密に絞りたい場合は Where-Object { $_.Name -like '...' } を併用すること。

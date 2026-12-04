# LongPathTools.ps1
# PowerShell 5.1 用：260文字(MAX_PATH)を超えるパスでも使えるファイル操作ラッパー
# コマンド名は標準コマンドレットに Lo- を付けた形（Get-ChildItem -> Get-LoChildItem 等）
# 実装方針：\\?\ / \\?\UNC\ プレフィックス + .NET API（ACLは Win32 API を直接使用）
# レビュー反映：ChatGPT / Gemini / Kimi の2ラウンドレビュー + GitHub Actions(PS 5.1)実機テスト
# 注意：このファイルは UTF-8（BOM付き）で保存すること。PS 5.1 は BOMなしUTF-8を ANSI として読み込む。
# 使い方： . .\LongPathTools.ps1  で読み込んでから各関数を使う

# --- ACL操作用 Win32 API（GetNamedSecurityInfo / SetNamedSecurityInfo） ---
if (-not ('LoAcl.Native' -as [type])) {
    Add-Type -Namespace LoAcl -Name Native -MemberDefinition @'
        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        public static extern uint GetNamedSecurityInfoW(string pObjectName, int objectType, int securityInfo, out IntPtr ppsidOwner, out IntPtr ppsidGroup, out IntPtr ppDacl, out IntPtr ppSacl, out IntPtr ppSecurityDescriptor);
        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        public static extern uint SetNamedSecurityInfoW(string pObjectName, int objectType, int securityInfo, IntPtr psidOwner, IntPtr psidGroup, IntPtr pDacl, IntPtr pSacl);
        [DllImport("advapi32.dll")]
        public static extern uint GetSecurityDescriptorLength(IntPtr pSecurityDescriptor);
        [DllImport("advapi32.dll", SetLastError = true)]
        public static extern bool GetSecurityDescriptorDacl(IntPtr pSecurityDescriptor, out bool lpbDaclPresent, out IntPtr pDacl, out bool lpbDaclDefaulted);
        [DllImport("kernel32.dll")]
        public static extern IntPtr LocalFree(IntPtr hMem);
'@
}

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

function ConvertTo-LoPath {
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

function ConvertFrom-LoPath {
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

function Test-LoWildcard {
    # パスにワイルドカード文字（* ? [）が含まれているか
    # \\?\ プレフィックス自体に '?' が含まれるため、先に外してから判定する
    param([Parameter(Mandatory)][string]$Path)
    $p = $Path
    if ($p -match '^\\\\\?\\UNC\\') { $p = $p.Substring(8) }
    elseif ($p -match '^\\\\\?\\') { $p = $p.Substring(4) }
    $p -match '[*?[]'
}

function Expand-LoWildcard {
    # ワイルドカードを含むパスを、実在するパス（通常形式の文字列）に展開する。
    # セグメント単位で -like 照合するので、PowerShell のワイルドカード仕様に一致する。
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    process {
        # \\?\ 付きで渡されても展開できるよう、まず通常形式に戻す
        $plain = ConvertFrom-LoPath $Path
        # ワイルドカードを含まない先行セグメント（リテラルな基底）を切り出す
        $segments = $plain -split '\\'
        $baseSegs = @(); $restSegs = @(); $hit = $false
        foreach ($s in $segments) {
            if (-not $hit -and $s -notmatch '[*?[]') { $baseSegs += $s }
            else { $hit = $true; $restSegs += $s }
        }
        $base = $baseSegs -join '\'
        if ($base -eq '') { $base = '.' }
        if ($base -match '^[a-zA-Z]:$') { $base += '\' }
        $baseLp = ConvertTo-LoPath $base
        if (-not $baseLp) { return }
        $current = @($baseLp)
        foreach ($seg in $restSegs) {
            $next = @()
            foreach ($cur in $current) {
                if (-not [IO.Directory]::Exists($cur)) { continue }
                try {
                    foreach ($item in [IO.DirectoryInfo]::new($cur).EnumerateFileSystemInfos('*')) {
                        if ($item.Name -like $seg) { $next += $item.FullName }
                    }
                }
                catch { Write-Warning "列挙スキップ: $(ConvertFrom-LoPath $cur) ($($_.Exception.Message))" }
            }
            $current = $next
            if ($current.Count -eq 0) { break }
        }
        foreach ($p in $current) { ConvertFrom-LoPath $p }
    }
}

function Get-LoChildItem {
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, ParameterSetName = 'Path')]
        [Alias('FullName')]
        [string[]]$Path,
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName, ParameterSetName = 'LiteralPath')]
        [Alias('PSPath')]
        [string[]]$LiteralPath,
        [string]$Filter = '*',
        [string[]]$Include,
        [string[]]$Exclude,
        [switch]$Recurse,
        [switch]$File,
        [switch]$Directory,
        [switch]$Name,
        [IO.FileAttributes]$Attributes,
        [ValidateRange(0, 2147483647)]
        [int]$Depth
    )
    begin {
        # 両方指定したら両方出す（gciの直感に合わせる）
        $includeFiles = (-not $Directory) -or $File
        $includeDirs  = (-not $File) -or $Directory
        # 潜る深さ：-Depth 指定時はその値、-Recurse のみなら無制限、どちらも無ければ直下のみ
        $maxDepth = 0
        if ($PSBoundParameters.ContainsKey('Depth')) { $maxDepth = $Depth }
        elseif ($Recurse) { $maxDepth = [int]::MaxValue }
        $hasAttributes = $PSBoundParameters.ContainsKey('Attributes')
    }
    process {
        $isLiteral = $PSCmdlet.ParameterSetName -eq 'LiteralPath'
        $inputPaths = if ($isLiteral) { $LiteralPath } else { $Path }
        foreach ($inputPath in $inputPaths) {
            # ワイルドカード指定は実在パスに展開してから処理する（-LiteralPath では展開しない）
            $targets = @($inputPath)
            if (-not $isLiteral -and (Test-LoWildcard $inputPath)) {
                $targets = @(Expand-LoWildcard $inputPath)
                if ($targets.Count -eq 0) {
                    Write-Error "Path not found: $inputPath" -Category ObjectNotFound -TargetObject $inputPath
                    continue
                }
            }
            foreach ($targetPath in $targets) {
            $root = ConvertTo-LoPath $targetPath
            if (-not $root) { continue }
            # ファイルを直接指定されたら、そのファイル自体を返す（gciと同じ挙動）
            if ([IO.File]::Exists($root)) {
                $fileItem = [IO.FileInfo]::new($root)
                $matched = $includeFiles -and ($fileItem.Name -like $Filter)
                if ($Include) { $matched = $matched -and [bool]($Include | Where-Object { $fileItem.Name -like $_ }) }
                if ($Exclude) { $matched = $matched -and -not ($Exclude | Where-Object { $fileItem.Name -like $_ }) }
                if ($hasAttributes) { $matched = $matched -and (($fileItem.Attributes -band $Attributes) -eq $Attributes) }
                if ($matched) { if ($Name) { $fileItem.Name } else { $fileItem } }
                continue
            }
            if (-not [IO.Directory]::Exists($root)) {
                Write-Error "Directory not found: $targetPath" -Category ObjectNotFound -TargetObject $targetPath
                continue
            }
            # スタック方式の走査：フォルダ単位で例外を握るので、
            # アクセス拒否があっても列挙全体は止まらない
            $stack = New-Object 'System.Collections.Generic.Stack[object]'
            $stack.Push([pscustomobject]@{ Path = $root; Depth = 0 })
            while ($stack.Count -gt 0) {
                $node = $stack.Pop()
                $current = $node.Path
                try {
                    $dirInfo = [IO.DirectoryInfo]::new($current)
                    foreach ($item in $dirInfo.EnumerateFileSystemInfos('*')) {
                        $matched = $item.Name -like $Filter
                        if ($Include) { $matched = $matched -and [bool]($Include | Where-Object { $item.Name -like $_ }) }
                        if ($Exclude) { $matched = $matched -and -not ($Exclude | Where-Object { $item.Name -like $_ }) }
                        if ($hasAttributes) { $matched = $matched -and (($item.Attributes -band $Attributes) -eq $Attributes) }
                        if ($item -is [IO.DirectoryInfo]) {
                            if (($node.Depth + 1) -le $maxDepth) {
                                # ジャンクション/シンボリックリンクは無限ループ防止のため潜らない
                                if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
                                    $stack.Push([pscustomobject]@{ Path = $item.FullName; Depth = $node.Depth + 1 })
                                }
                            }
                            if ($includeDirs -and $matched) {
                                if ($Name) { $item.FullName.Substring($root.Length).TrimStart('\') } else { $item }
                            }
                        }
                        else {
                            if ($includeFiles -and $matched) {
                                if ($Name) { $item.FullName.Substring($root.Length).TrimStart('\') } else { $item }
                            }
                        }
                    }
                }
                catch {
                    Write-Warning "列挙スキップ: $(ConvertFrom-LoPath $current) ($($_.Exception.Message))"
                    continue
                }
            }
            }
        }
    }
}

function Copy-LoItem {
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, ParameterSetName = 'Path')]
        [Alias('FullName')]
        [string]$Path,
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName, ParameterSetName = 'LiteralPath')]
        [Alias('PSPath')]
        [string]$LiteralPath,
        [Parameter(Mandatory, Position = 1)]
        [string]$Destination,
        [switch]$Recurse,
        [string[]]$Exclude,
        [switch]$Force
    )
    process {
        $isLiteral = $PSCmdlet.ParameterSetName -eq 'LiteralPath'
        $srcPath = if ($isLiteral) { $LiteralPath } else { $Path }
        # ワイルドカード指定は実在パスに展開し、一致したものすべてをコピーする
        $targets = @($srcPath)
        if (-not $isLiteral -and (Test-LoWildcard $srcPath)) {
            $targets = @(Expand-LoWildcard $srcPath)
            if ($targets.Count -eq 0) {
                Write-Error "Path not found: $srcPath" -Category ObjectNotFound -TargetObject $srcPath
                return
            }
        }
        foreach ($onePath in $targets) {
        if ($Exclude -and ($Exclude | Where-Object { [IO.Path]::GetFileName($onePath.TrimEnd('\')) -like $_ })) { continue }
        $src = ConvertTo-LoPath $onePath
        $dst = ConvertTo-LoPath $Destination
        if ([IO.File]::Exists($src)) {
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
                continue
            }
            [IO.File]::Copy($src, $dst, [bool]$Force)
            [IO.FileInfo]::new($dst)
        }
        elseif ([IO.Directory]::Exists($src)) {
            # フォルダコピー：コピー先が既存フォルダなら配下に同名フォルダを作る（Copy-Item風）
            # -Recurse なしでは空フォルダだけ作る（Copy-Item と同じ）
            $target = $dst
            if ([IO.Directory]::Exists($dst)) {
                $target = $dst.TrimEnd('\') + '\' + [IO.Path]::GetFileName($src.TrimEnd('\'))
            }
            [IO.Directory]::CreateDirectory($target) | Out-Null
            if ($Recurse) {
                $excludedDirs = @()
                foreach ($it in @(Get-LoChildItem -Path $src -Recurse)) {
                    $underExcluded = $false
                    foreach ($ed in $excludedDirs) { if ($it.FullName.StartsWith($ed + '\')) { $underExcluded = $true; break } }
                    if ($underExcluded) { continue }
                    if ($Exclude -and ($Exclude | Where-Object { $it.Name -like $_ })) {
                        if ($it -is [IO.DirectoryInfo]) { $excludedDirs += $it.FullName }
                        continue
                    }
                    $rel = $it.FullName.Substring($src.Length).TrimStart('\')
                    $destPath = $target.TrimEnd('\') + '\' + $rel
                    if ($it -is [IO.DirectoryInfo]) {
                        [IO.Directory]::CreateDirectory($destPath) | Out-Null
                    }
                    else {
                        $par = $destPath.Substring(0, $destPath.LastIndexOf('\'))
                        if ($par -and -not [IO.Directory]::Exists($par)) { [IO.Directory]::CreateDirectory($par) | Out-Null }
                        if ([IO.File]::Exists($destPath) -and -not $Force) {
                            Write-Error "Destination already exists: $destPath" -Category ResourceExists -TargetObject $destPath
                            continue
                        }
                        [IO.File]::Copy($it.FullName, $destPath, [bool]$Force)
                    }
                }
            }
            [IO.DirectoryInfo]::new($target)
        }
        else {
            Write-Error "Path not found: $onePath" -Category ObjectNotFound -TargetObject $onePath
        }
        }
    }
}

function Get-LoVolumeRoot {
    # 長パス形式からボリューム識別子（ドライブ文字 or UNC共有）を返す
    param([Parameter(Mandatory)][string]$LongPath)
    if ($LongPath -match '^\\\\\?\\UNC\\([^\\]+\\[^\\]+)') { return $Matches[1] }
    if ($LongPath -match '^\\\\\?\\([a-zA-Z]:)') { return $Matches[1] }
    return ''
}

function Move-LoItem {
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, ParameterSetName = 'Path')]
        [Alias('FullName')]
        [string]$Path,
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName, ParameterSetName = 'LiteralPath')]
        [Alias('PSPath')]
        [string]$LiteralPath,
        [Parameter(Mandatory, Position = 1)]
        [string]$Destination,
        [switch]$Force
    )
    process {
        $isLiteral = $PSCmdlet.ParameterSetName -eq 'LiteralPath'
        $srcPath = if ($isLiteral) { $LiteralPath } else { $Path }
        # ワイルドカード指定は実在パスに展開し、一致したものすべてを移動する
        $targets = @($srcPath)
        if (-not $isLiteral -and (Test-LoWildcard $srcPath)) {
            $targets = @(Expand-LoWildcard $srcPath)
            if ($targets.Count -eq 0) {
                Write-Error "Path not found: $srcPath" -Category ObjectNotFound -TargetObject $srcPath
                return
            }
        }
        foreach ($onePath in $targets) {
        $src = ConvertTo-LoPath $onePath
        $dst = ConvertTo-LoPath $Destination
        if (-not ([IO.File]::Exists($src) -or [IO.Directory]::Exists($src))) {
            Write-Error "Path not found: $onePath" -Category ObjectNotFound -TargetObject $onePath
            continue
        }
        if ([IO.Directory]::Exists($dst)) {
            $dst = $dst.TrimEnd('\') + '\' + [IO.Path]::GetFileName($src.TrimEnd('\'))
        }
        # 移動先の親フォルダが無ければ作る（手動で切り出す理由は Copy-LoItem と同じ）
        $parent = $dst.Substring(0, $dst.LastIndexOf('\'))
        if ($parent -and -not [IO.Directory]::Exists($parent)) { [IO.Directory]::CreateDirectory($parent) | Out-Null }
        if ((Get-LoVolumeRoot $src) -ne (Get-LoVolumeRoot $dst)) {
            # ドライブ（共有）をまたぐ移動は Move API が使えないため、コピー→削除で代替する
            Copy-LoItem -Path $onePath -Destination $Destination -Recurse -Force:$Force | Out-Null
            if ($?) { Remove-LoItem -Path $onePath -Recurse -Force }
            continue
        }
        # 同一ボリューム内：既存ファイルへの上書きは -Force のときだけ（先に消してから Move）
        if ([IO.File]::Exists($dst) -and [IO.File]::Exists($src)) {
            if ($Force) { [IO.File]::Delete($dst) }
            else {
                Write-Error "Destination already exists: $Destination" -Category ResourceExists -TargetObject $Destination
                continue
            }
        }
        try {
            if ([IO.File]::Exists($src))           { [IO.File]::Move($src, $dst) }
            elseif ([IO.Directory]::Exists($src))  { [IO.Directory]::Move($src, $dst) }
        }
        catch {
            Write-Error "移動に失敗しました: $onePath -> $Destination ($($_.Exception.Message))" -TargetObject $onePath
        }
        }
    }
}

function Remove-LoItem {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium', DefaultParameterSetName = 'Path')]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, ParameterSetName = 'Path')]
        [Alias('FullName')]
        [string]$Path,
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName, ParameterSetName = 'LiteralPath')]
        [Alias('PSPath')]
        [string]$LiteralPath,
        [switch]$Recurse,
        [string[]]$Exclude,
        [switch]$Force
    )
    process {
        if ($Force) { $ConfirmPreference = 'None' }
        $isLiteral = $PSCmdlet.ParameterSetName -eq 'LiteralPath'
        $srcPath = if ($isLiteral) { $LiteralPath } else { $Path }
        # ワイルドカード指定は実在パスに展開し、一致したものすべてを削除する
        $targets = @($srcPath)
        if (-not $isLiteral -and (Test-LoWildcard $srcPath)) {
            $targets = @(Expand-LoWildcard $srcPath)
            if ($targets.Count -eq 0) {
                Write-Error "Path not found: $srcPath" -Category ObjectNotFound -TargetObject $srcPath
                return
            }
        }
        foreach ($onePath in $targets) {
        if ($Exclude -and ($Exclude | Where-Object { [IO.Path]::GetFileName($onePath.TrimEnd('\')) -like $_ })) { continue }
        $lp = ConvertTo-LoPath $onePath
        if (-not $lp) { continue }
        if ([IO.File]::Exists($lp)) {
            if ($PSCmdlet.ShouldProcess($onePath, 'Remove File')) {
                # 読み取り専用だと Delete が失敗するので属性を外す
                [IO.File]::SetAttributes($lp, [IO.FileAttributes]::Normal)
                [IO.File]::Delete($lp)
            }
        }
        elseif ([IO.Directory]::Exists($lp)) {
            if ($PSCmdlet.ShouldProcess($onePath, 'Remove Directory')) {
                if ($Recurse) {
                    # 列挙が不完全（アクセス拒否等）なら、消し残し事故を防ぐため削除自体を中止する
                    $enumWarnings = @(); $enumErrors = @()
                    $items = @(Get-LoChildItem -Path $lp -Recurse -WarningVariable enumWarnings -ErrorVariable enumErrors)
                    if ($enumWarnings.Count -gt 0 -or $enumErrors.Count -gt 0) {
                        Write-Error "列挙が不完全なため削除を中止しました: $onePath" -Category InvalidData -TargetObject $onePath
                        continue
                    }
                    if ($Exclude) {
                        # 除外に一致する項目と、その配下は削除対象から外す
                        $excludedDirs = @(); $kept = @()
                        foreach ($it in $items) {
                            $underExcluded = $false
                            foreach ($ed in $excludedDirs) { if ($it.FullName.StartsWith($ed + '\')) { $underExcluded = $true; break } }
                            if ($underExcluded) { continue }
                            if ($Exclude | Where-Object { $it.Name -like $_ }) {
                                if ($it -is [IO.DirectoryInfo]) { $excludedDirs += $it.FullName }
                                continue
                            }
                            $kept += $it
                        }
                        $items = $kept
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
                catch {
                    if ($Exclude) { Write-Warning "除外対象が残っているためフォルダを削除しませんでした: $onePath" }
                    else { Write-Error "削除に失敗しました（空でないフォルダには -Recurse が必要です）: $onePath" -TargetObject $onePath }
                }
            }
        }
        else {
            Write-Error "Path not found: $onePath" -Category ObjectNotFound -TargetObject $onePath
        }
        }
    }
}

function New-LoItem {
    # New-Item の長パス版。既定はフォルダ作成、-ItemType File でファイル作成も可能。
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, ParameterSetName = 'Path')]
        [Alias('FullName')]
        [string]$Path,
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName, ParameterSetName = 'LiteralPath')]
        [Alias('PSPath')]
        [string]$LiteralPath,
        [ValidateSet('Directory', 'File')]
        [string]$ItemType = 'Directory',
        [string]$Value,
        [switch]$Force
    )
    process {
        $p = if ($PSCmdlet.ParameterSetName -eq 'LiteralPath') { $LiteralPath } else { $Path }
        $lp = ConvertTo-LoPath $p
        if (-not $lp) { return }
        if ($ItemType -eq 'Directory') {
            [IO.DirectoryInfo]::new([IO.Directory]::CreateDirectory($lp).FullName)
        }
        else {
            $parent = $lp.Substring(0, $lp.LastIndexOf('\'))
            if ($parent -and -not [IO.Directory]::Exists($parent)) { [IO.Directory]::CreateDirectory($parent) | Out-Null }
            if ([IO.File]::Exists($lp) -and -not $Force) {
                Write-Error "File already exists: $p" -Category ResourceExists -TargetObject $p
                return
            }
            if ($PSBoundParameters.ContainsKey('Value')) {
                [IO.File]::WriteAllText($lp, $Value)
            }
            else {
                $fs = [IO.File]::Create($lp); $fs.Close()
            }
            [IO.FileInfo]::new($lp)
        }
    }
}

function Test-LoPath {
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, ParameterSetName = 'Path')]
        [Alias('FullName')]
        [string]$Path,
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName, ParameterSetName = 'LiteralPath')]
        [Alias('PSPath')]
        [string]$LiteralPath,
        [ValidateSet('Any', 'Leaf', 'Container')]
        [string]$PathType = 'Any'
    )
    process {
        $isLiteral = $PSCmdlet.ParameterSetName -eq 'LiteralPath'
        $p = if ($isLiteral) { $LiteralPath } else { $Path }
        # 注意：アクセス拒否の場合も false になる（.NETの仕様）
        $checkOne = {
            param([string]$lp)
            switch ($PathType) {
                'Leaf'      { [IO.File]::Exists($lp) }
                'Container' { [IO.Directory]::Exists($lp) }
                default     { [IO.File]::Exists($lp) -or [IO.Directory]::Exists($lp) }
            }
        }
        if (-not $isLiteral -and (Test-LoWildcard $p)) {
            foreach ($m in @(Expand-LoWildcard $p)) {
                if (& $checkOne (ConvertTo-LoPath $m)) { return $true }
            }
            return $false
        }
        $lp = ConvertTo-LoPath $p
        if (-not $lp) { return $false }
        & $checkOne $lp
    }
}

function Get-LoItem {
    # Get-Item の長パス版。ファイル/フォルダ自体の情報を返す。
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, ParameterSetName = 'Path')]
        [Alias('FullName')]
        [string[]]$Path,
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName, ParameterSetName = 'LiteralPath')]
        [Alias('PSPath')]
        [string[]]$LiteralPath
    )
    process {
        $isLiteral = $PSCmdlet.ParameterSetName -eq 'LiteralPath'
        $inputs = if ($isLiteral) { $LiteralPath } else { $Path }
        foreach ($inputPath in $inputs) {
            $targets = @($inputPath)
            if (-not $isLiteral -and (Test-LoWildcard $inputPath)) {
                $targets = @(Expand-LoWildcard $inputPath)
                if ($targets.Count -eq 0) {
                    Write-Error "Path not found: $inputPath" -Category ObjectNotFound -TargetObject $inputPath
                    continue
                }
            }
            foreach ($t in $targets) {
                $lp = ConvertTo-LoPath $t
                if (-not $lp) { continue }
                if ([IO.File]::Exists($lp))           { [IO.FileInfo]::new($lp) }
                elseif ([IO.Directory]::Exists($lp))  { [IO.DirectoryInfo]::new($lp) }
                else { Write-Error "Path not found: $t" -Category ObjectNotFound -TargetObject $t }
            }
        }
    }
}

function Rename-LoItem {
    # Rename-Item の長パス版。-NewName には名前だけを指定する（パス区切り文字は不可）。
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, ParameterSetName = 'Path')]
        [Alias('FullName')]
        [string]$Path,
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName, ParameterSetName = 'LiteralPath')]
        [Alias('PSPath')]
        [string]$LiteralPath,
        [Parameter(Mandatory, Position = 1)]
        [string]$NewName,
        [switch]$Force,
        [switch]$PassThru
    )
    process {
        $p = if ($PSCmdlet.ParameterSetName -eq 'LiteralPath') { $LiteralPath } else { $Path }
        if ($NewName -match '[\\/:]') {
            Write-Error "NewName には名前だけを指定してください: $NewName" -Category InvalidArgument -TargetObject $NewName
            return
        }
        $lp = ConvertTo-LoPath $p
        if (-not $lp) { return }
        $isFile = [IO.File]::Exists($lp); $isDir = [IO.Directory]::Exists($lp)
        if (-not ($isFile -or $isDir)) {
            Write-Error "Path not found: $p" -Category ObjectNotFound -TargetObject $p
            return
        }
        $parent = $lp.Substring(0, $lp.LastIndexOf('\'))
        $newLp = $parent + '\' + $NewName
        if ([IO.File]::Exists($newLp) -or [IO.Directory]::Exists($newLp)) {
            if ($Force -and $isFile -and [IO.File]::Exists($newLp)) { [IO.File]::Delete($newLp) }
            else {
                Write-Error "Destination already exists: $NewName" -Category ResourceExists -TargetObject $NewName
                return
            }
        }
        if ($isFile) { [IO.File]::Move($lp, $newLp) } else { [IO.Directory]::Move($lp, $newLp) }
        if ($PassThru) {
            if ($isFile) { [IO.FileInfo]::new($newLp) } else { [IO.DirectoryInfo]::new($newLp) }
        }
    }
}

# ================= ACL（アクセス権）操作 =================
# .NET Framework の Get-Acl/Set-Acl 相当APIは長パスで失敗するため、
# \\?\ パスをそのまま受け付ける Win32 API で読み書きする。

function Get-LoAcl {
    # Get-Acl の長パス版。戻り値は FileSecurity / DirectorySecurity（Get-Acl と同じ型）
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('FullName')]
        [string]$Path
    )
    process {
        $lp = ConvertTo-LoPath $Path
        if (-not $lp) { return }
        $pOwner = [IntPtr]::Zero; $pGroup = [IntPtr]::Zero; $pDacl = [IntPtr]::Zero; $pSacl = [IntPtr]::Zero; $pSd = [IntPtr]::Zero
        # OWNER(0x1) | GROUP(0x2) | DACL(0x4)
        $rc = [LoAcl.Native]::GetNamedSecurityInfoW($lp, 1, 0x7, [ref]$pOwner, [ref]$pGroup, [ref]$pDacl, [ref]$pSacl, [ref]$pSd)
        if ($rc -ne 0) { throw [ComponentModel.Win32Exception]::new([int]$rc, "GetNamedSecurityInfo failed: $Path") }
        try {
            $len = [LoAcl.Native]::GetSecurityDescriptorLength($pSd)
            $bytes = New-Object 'byte[]' $len
            [Runtime.InteropServices.Marshal]::Copy($pSd, $bytes, 0, $len)
            $acl = if ([IO.Directory]::Exists($lp)) { [System.Security.AccessControl.DirectorySecurity]::new() }
                   else { [System.Security.AccessControl.FileSecurity]::new() }
            $acl.SetSecurityDescriptorBinaryForm($bytes)
            return $acl
        }
        finally { [LoAcl.Native]::LocalFree($pSd) | Out-Null }
    }
}

function Set-LoAcl {
    # Set-Acl の長パス版。Get-LoAcl で取得・編集したオブジェクト（または SDDL）を書き戻す。DACLのみ対象。
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string]$Path,
        [Parameter(Mandatory, Position = 1, ParameterSetName = 'Object')]
        [System.Security.AccessControl.FileSystemSecurity]$AclObject,
        [Parameter(Mandatory, Position = 1, ParameterSetName = 'Sddl')]
        [string]$Sddl
    )
    process {
        $lp = ConvertTo-LoPath $Path
        if (-not $lp) { return }
        if ($PSCmdlet.ParameterSetName -eq 'Sddl') {
            $obj = if ([IO.Directory]::Exists($lp)) { [System.Security.AccessControl.DirectorySecurity]::new() }
                   else { [System.Security.AccessControl.FileSecurity]::new() }
            $obj.SetSecurityDescriptorSddlForm($Sddl)
            $AclObject = $obj
        }
        $bytes = $AclObject.GetSecurityDescriptorBinaryForm()
        $pMem = [Runtime.InteropServices.Marshal]::AllocHGlobal($bytes.Length)
        try {
            [Runtime.InteropServices.Marshal]::Copy($bytes, 0, $pMem, $bytes.Length)
            $present = $false; $pDacl = [IntPtr]::Zero; $defaulted = $false
            if (-not [LoAcl.Native]::GetSecurityDescriptorDacl($pMem, [ref]$present, [ref]$pDacl, [ref]$defaulted)) {
                throw [ComponentModel.Win32Exception]::new([Runtime.InteropServices.Marshal]::GetLastWin32Error(), 'GetSecurityDescriptorDacl failed')
            }
            # DACL(0x4) + 継承保護状態（PROTECTED=0x80000000 / UNPROTECTED=0x20000000）
            $info = 0x4
            if ($AclObject.AreAccessRulesProtected) { $info = $info -bor 0x80000000 } else { $info = $info -bor 0x20000000 }
            $rc = [LoAcl.Native]::SetNamedSecurityInfoW($lp, 1, $info, [IntPtr]::Zero, [IntPtr]::Zero, $pDacl, [IntPtr]::Zero)
            if ($rc -ne 0) { throw [ComponentModel.Win32Exception]::new([int]$rc, "SetNamedSecurityInfo failed: $Path") }
        }
        finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($pMem) }
    }
}

function Grant-LoAccess {
    # 指定アカウントに権限を付与（または拒否）する。フォルダは既定で子へ継承する。
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,
        [Parameter(Mandatory)]
        [string]$Identity,
        [Parameter(Mandatory)]
        [System.Security.AccessControl.FileSystemRights]$Rights,
        [ValidateSet('Allow', 'Deny')]
        [string]$AccessType = 'Allow',
        [switch]$NoInherit
    )
    process {
        $acl = Get-LoAcl $Path
        $id = if ($Identity -match '^S-1-') { [System.Security.Principal.SecurityIdentifier]::new($Identity) }
              else { [System.Security.Principal.NTAccount]::new($Identity) }
        $lp = ConvertTo-LoPath $Path
        $inherit = [System.Security.AccessControl.InheritanceFlags]::None
        if ([IO.Directory]::Exists($lp) -and -not $NoInherit) {
            $inherit = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
        }
        $rule = [System.Security.AccessControl.FileSystemAccessRule]::new($id, $Rights, $inherit, [System.Security.AccessControl.PropagationFlags]::None, $AccessType)
        $acl.AddAccessRule($rule)
        Set-LoAcl -Path $Path -AclObject $acl
    }
}

function Revoke-LoAccess {
    # 指定アカウントの（継承でない）アクセス規則をすべて削除する。
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,
        [Parameter(Mandatory)]
        [string]$Identity
    )
    process {
        $acl = Get-LoAcl $Path
        $id = if ($Identity -match '^S-1-') { [System.Security.Principal.SecurityIdentifier]::new($Identity) }
              else { [System.Security.Principal.NTAccount]::new($Identity) }
        $acl.PurgeAccessRules($id)
        Set-LoAcl -Path $Path -AclObject $acl
    }
}

# 使用例：
#   Get-LoChildItem '\\server\share\deep\folder' -Recurse -File | Where-Object Length -gt 100MB
#   Get-LoChildItem '\\server\share\temp' -Recurse -File -Filter '*.tmp' | Remove-LoItem -WhatIf
#   Get-LoChildItem '\\server\share\*\*.log' -File        # -Path のワイルドカード（中間セグメントも可）
#   Get-LoChildItem '\\server\share\deep' -Depth 2        # 2階層下まで（-Recurse と併用も可）
#   Remove-LoItem '\\server\share\temp\*.tmp' -Force      # ワイルドカードで一括削除
#   Copy-LoItem '\\server\share\deep\folder' 'D:\backup' -Recurse   # フォルダ丸ごとコピー
#   Get-LoItem '\\server\share\deep\file[1].txt' -LiteralPath       # 特殊文字を含む名前は -LiteralPath
#   Rename-LoItem '\\server\share\deep\old.txt' 'new.txt'           # 名前変更
#   Get-LoAcl '\\server\share\deep\folder' | Format-List Owner, Sddl
#   Grant-LoAccess '\\server\share\deep\folder' -Identity 'DOMAIN\Group1' -Rights ReadAndExecute
#   Revoke-LoAccess '\\server\share\deep\folder' -Identity 'DOMAIN\Group1'
# 注意：戻り値の FullName は \\?\UNC\... 形式。標準コマンドレットへ渡すと失敗することがあるので、
#       表示や受け渡しには ConvertFrom-LoPath でプレフィックスを外すこと。
# 注意：-Filter は .NET Framework のワイルドカード仕様で *.htm が *.html にも一致することがある。
#       厳密に絞りたい場合は Where-Object { $_.Name -like '...' } を併用すること。

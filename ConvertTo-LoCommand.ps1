# ConvertTo-LoCommand.ps1
# PowerShell 5.1 用：標準コマンドレットで書いたコマンドラインを LongPathTools の Lo- 版に変換する。
# 使い方： . .\ConvertTo-LoCommand.ps1  で読み込んでから使う
#   ConvertTo-LoCommand 'Get-ChildItem C:\data -Recurse | Remove-Item -Force'
#   → Get-LoChildItem C:\data -Recurse | Remove-LoItem -Force
# 変換は構文解析（AST）で行うため、文字列の中やコメントの中のコマンド名は変換しません。
# 注意：このファイルは UTF-8（BOM付き）で保存すること。PS 5.1 は BOMなしUTF-8を ANSI として読み込む。

function ConvertTo-LoCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline)]
        [string]$Command,
        # gci / rm などのエイリアスも変換対象にする
        [switch]$IncludeAliases
    )
    begin {
        $map = @{
            'Get-ChildItem' = 'Get-LoChildItem'
            'Copy-Item'     = 'Copy-LoItem'
            'Move-Item'     = 'Move-LoItem'
            'Remove-Item'   = 'Remove-LoItem'
            'New-Item'      = 'New-LoItem'
            'Get-Item'      = 'Get-LoItem'
            'Rename-Item'   = 'Rename-LoItem'
            'Test-Path'     = 'Test-LoPath'
            'Get-Acl'       = 'Get-LoAcl'
            'Set-Acl'       = 'Set-LoAcl'
        }
        if ($IncludeAliases) {
            $map['gci']   = 'Get-LoChildItem'
            $map['dir']   = 'Get-LoChildItem'
            $map['ls']    = 'Get-LoChildItem'
            $map['cp']    = 'Copy-LoItem'
            $map['copy']  = 'Copy-LoItem'
            $map['cpi']   = 'Copy-LoItem'
            $map['mv']    = 'Move-LoItem'
            $map['move']  = 'Move-LoItem'
            $map['mi']    = 'Move-LoItem'
            'rm,del,erase,ri,rmdir,rd' -split ',' | ForEach-Object { $map[$_] = 'Remove-LoItem' }
            $map['ni']    = 'New-LoItem'
            $map['gi']    = 'Get-LoItem'
            $map['ren']   = 'Rename-LoItem'
            $map['tp']    = 'Test-LoPath'
        }
    }
    process {
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($Command, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors -and $parseErrors.Count -gt 0) {
            Write-Error "構文エラー: $($parseErrors[0].Message)"
            return
        }
        $commandAsts = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)
        $result = $Command
        # 後ろのコマンドから置換すると、前のほうの文字位置（オフセット）がずれない
        foreach ($cmdAst in ($commandAsts | Sort-Object { $_.Extent.StartOffset } -Descending)) {
            $name = $cmdAst.GetCommandName()
            if (-not $name) { continue }
            # モジュール修飾名（Microsoft.PowerShell.Management\Get-ChildItem）は末尾だけ見る
            $shortName = ($name -split '\\')[-1]
            if ($map.ContainsKey($shortName)) {
                $extent = $cmdAst.CommandElements[0].Extent
                $result = $result.Substring(0, $extent.StartOffset) + $map[$shortName] + $result.Substring($extent.EndOffset)
            }
        }
        $result
    }
}

# 使用例：
#   ConvertTo-LoCommand 'Get-ChildItem \\server\share -Recurse -File | Copy-Item -Destination D:\backup'
#   → Get-LoChildItem \\server\share -Recurse -File | Copy-LoItem -Destination D:\backup
#   ConvertTo-LoCommand 'gci . -Recurse' -IncludeAliases
#   → Get-LoChildItem . -Recurse
#   変換結果をそのまま実行したい場合： ConvertTo-LoCommand '...' | Invoke-Expression

# 以字节级方式做精确文本替换，保持原文件的行尾符风格（CRLF/LF）与 UTF-8 BOM
# 用法: patch-file.ps1 -Path <file> -Old <old> -New <new>
param(
  [Parameter(Mandatory=$true)][string]$Path,
  [Parameter(Mandatory=$true)][string]$Old,
  [Parameter(Mandatory=$true)][string]$New
)
$ErrorActionPreference = 'Stop'

$bytes = [System.IO.File]::ReadAllBytes($Path)
$hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
$start = 0
if ($hasBom) { $start = 3 }
$text = [System.Text.Encoding]::UTF8.GetString($bytes, $start, $bytes.Length - $start)

# 探测该文件主要使用的换行符
$crlfCount = ([regex]::Matches($text, "`r`n")).Count
$lfCount = ([regex]::Matches($text, "(?<!`r)`n")).Count
$eol = if ($crlfCount -ge $lfCount) { "`r`n" } else { "`n" }

$oldNorm = $Old -replace "`r`n", "`n"
$newNorm = $New -replace "`r`n", "`n"

if (-not $text.Contains($oldNorm)) {
  # 尝试按原行尾匹配
  $oldRaw = $Old -replace "`n", $eol
  if (-not $text.Contains($oldRaw)) { throw "在 $Path 中找不到待替换文本: $Old" }
  $newRaw = $New -replace "`n", $eol
  $text = $text.Replace($oldRaw, $newRaw)
} else {
  $text = $text.Replace($oldNorm, ($newNorm -replace "`n", $eol))
}

$enc = New-Object System.Text.UTF8Encoding($hasBom)
[System.IO.File]::WriteAllText($Path, $text, $enc)
Write-Output ("已修改 {0}  (行尾={1}, BOM={2})" -f $Path, $(if($eol -eq "`r`n"){'CRLF'}else{'LF'}), $hasBom)

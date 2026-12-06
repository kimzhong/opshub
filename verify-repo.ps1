<#
.SYNOPSIS
    OpsHub 仓库全面验证脚本（Windows / PowerShell 5.1 兼容）。

.DESCRIPTION
    对仓库做 14 项静态与构建验证，输出统一格式的结果表：
      T1  Go 编译 / vet / gofmt
      T2  Kustomize overlay 构建
      T3  YAML 解析（含多文档）
      T4  JSON 解析
      T5  PowerShell 5.1 AST 解析
      T6  Bash 语法检查
      T7  Node.js 语法检查
      T8  Python 语法检查
      T9  Terraform 变量静态检查
      T10 明文凭据扫描（工作区 + 新主干的每个提交）
      T11 旧历史残留（其它 refs 中仍可达的明文）
      T12 脚本编码（ps1 带 BOM / sh 不带 BOM）
      T13 指标链路一致性（NetworkPolicy 放行 / ServiceMonitor / adapter 规则）
      T14 SLO 告警规则一致性（规则引用的指标/job 必须与应用源码对得上）

    退出码：0 = 全部通过（可含 WARN）；1 = 存在 FAIL。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\verify-repo.ps1
#>

[CmdletBinding()]
param(
    # 跳过耗时项（Go 构建需要拉取依赖）
    [switch]$SkipGo
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$results = New-Object System.Collections.ArrayList

function Add-Result {
    param([string]$Id, [string]$Name, [string]$Status, [string]$Detail)
    [void]$results.Add([pscustomobject]@{ Id = $Id; Name = $Name; Status = $Status; Detail = $Detail })
}

function Resolve-Tool {
    param([string]$Name, [string[]]$Fallbacks = @())
    $c = Get-Command $Name -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    foreach ($f in $Fallbacks) { if (Test-Path $f) { return $f } }
    return $null
}

$gitExe    = Resolve-Tool 'git'    @('C:\Program Files\Git\cmd\git.exe')
$pythonExe = Resolve-Tool 'python' @('C:\Python313\python.exe','C:\Python312\python.exe')
# bash 优先用 Git Bash：Windows 上的 `bash` 通常解析到 WSL 启动器，读不了 Windows 路径
$bashExe   = $null
foreach ($b in @('C:\Program Files\Git\bin\bash.exe','C:\Program Files (x86)\Git\bin\bash.exe')) {
    if (Test-Path $b) { $bashExe = $b; break }
}
if (-not $bashExe) { $bashExe = Resolve-Tool 'bash' }
$nodeExe   = Resolve-Tool 'node'
$goExe     = Resolve-Tool 'go'
$kubectlExe= Resolve-Tool 'kubectl'

Write-Host ''
Write-Host ('============================================================') -ForegroundColor Cyan
Write-Host (' OpsHub 仓库验证  |  ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) -ForegroundColor Cyan
Write-Host (' 仓库根目录: ' + $RepoRoot) -ForegroundColor Cyan
Write-Host '============================================================' -ForegroundColor Cyan

# 收集受管文件（排除 .git / node_modules / 运行时目录）
$allFiles = Get-ChildItem -Recurse -File $RepoRoot | Where-Object {
    $_.FullName -notmatch '\\\.git\\' -and
    $_.FullName -notmatch '\\node_modules\\' -and
    $_.FullName -notmatch '\\\.dsh\\' -and
    $_.FullName -notmatch '\\\.memsearch\\'
}
$rel = { param($f) $f.FullName.Substring($RepoRoot.Length + 1).Replace('\','/') }

# ── T1 Go ─────────────────────────────────────────────────────────────
if ($SkipGo) {
    Add-Result 'T1' 'Go 构建/vet/gofmt' 'SKIP' '指定 -SkipGo'
} elseif (-not $goExe) {
    Add-Result 'T1' 'Go 构建/vet/gofmt' 'SKIP' '未找到 go'
} else {
    $appDir = Join-Path $RepoRoot 'devops-design\03-implementation\app\checkout-api'
    $env:GOPROXY = 'https://goproxy.cn'; $env:GOSUMDB = 'sum.golang.google.cn'
    $env:GOPRIVATE = ''; $env:GONOSUMDB = ''
    $fails = @()
    Push-Location $appDir
    try {
        $o = & $goExe build ./... 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { $fails += 'build: ' + ((($o.Trim() -split "`n") | Select-Object -First 3) -join ' / ') }
        $o = & $goExe vet ./... 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { $fails += 'vet: ' + ((($o.Trim() -split "`n") | Select-Object -First 3) -join ' / ') }
        # gofmt 是独立可执行文件，位于 go.exe 同目录
        # 注意：core.autocrlf=true 会把 Windows 工作区转成 CRLF，gofmt 会把整份文件判为"未格式化"。
        # 这里先把 .go 归一化成 LF 的临时副本再检查，结论只反映仓库里真正提交的内容。
        $gofmtExe = Join-Path (Split-Path -Parent $goExe) 'gofmt.exe'
        if (Test-Path $gofmtExe) {
            $tmpGo = Join-Path ([System.IO.Path]::GetTempPath()) ('opshub-gofmt-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Force -Path $tmpGo | Out-Null
            $lfEnc = New-Object System.Text.UTF8Encoding($false)
            Get-ChildItem -Recurse -File -Filter *.go $appDir | ForEach-Object {
                $dest = Join-Path $tmpGo ($_.FullName.Substring($appDir.Length).TrimStart('\').Replace('\','__'))
                $txt = [System.IO.File]::ReadAllText($_.FullName).Replace("`r`n","`n").Replace("`r","`n")
                [System.IO.File]::WriteAllText($dest, $txt, $lfEnc)
            }
            $o = & $gofmtExe -l $tmpGo 2>&1 | Out-String
            $unf = @($o -split "`n" | Where-Object { $_.Trim() })
            if ($unf.Count -gt 0) { $fails += ('gofmt 未格式化: ' + (($unf | ForEach-Object { Split-Path -Leaf $_ }) -join ', ')) }
        } else { $fails += 'gofmt.exe 未找到' }
    } finally { Pop-Location }
    if ($fails.Count -eq 0) { Add-Result 'T1' 'Go 构建/vet/gofmt' 'PASS' 'build OK / vet OK / gofmt 0 个' }
    else { Add-Result 'T1' 'Go 构建/vet/gofmt' 'FAIL' ($fails -join ' | ') }
}

# ── T2 Kustomize ─────────────────────────────────────────────────────
if (-not $kubectlExe) {
    Add-Result 'T2' 'Kustomize overlay 构建' 'SKIP' '未找到 kubectl'
} else {
    $ovls = @(
        'devops-design/03-implementation/app/checkout-api/deploy/overlays/staging',
        'devops-design/03-implementation/app/checkout-api/deploy/overlays/prod',
        'devops-design/03-implementation/app/checkout-api/deploy/monitoring'
    )
    $fails = @()
    $built = @()
    foreach ($o in $ovls) {
        $ovlName = $o.Split('/')[-1]
        $full = Join-Path $RepoRoot ($o -replace '/','\')
        if (-not (Test-Path $full)) { $fails += "$ovlName : 目录不存在"; continue }
        $out = & $kubectlExe kustomize $full 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            $first = ($out.Trim() -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
            $fails += ($ovlName + ': ' + $first.Trim())
            continue
        }
        $built += $ovlName
        # 渲染断言 1：ConfigMap 名不能带 kustomize 哈希后缀。
        # Deployment 通过 envFrom.configMapRef 引用 checkout-api-config，
        # 生成器一旦追加哈希，引用的名字就对不上，容器会直接启动失败。
        if ($out -match 'name:[ \t]*checkout-api-config-[0-9a-z]{5,}') {
            $fails += ($ovlName + ': ConfigMap 带哈希后缀，envFrom.configMapRef 会失效')
        }
        # 渲染断言 2：HPA 的 minReplicas 必须与 Deployment 的 replicas 一致。
        # Deployment.spec.replicas 在 HPA 存在时会被忽略，实际副本数由 HPA 决定。
        $depReplicas = $null
        $hpaMin = $null
        # 注意：Windows 上 kubectl 输出的 YAML 是 CRLF，行尾锚点前必须允许 \r
        foreach ($doc in ($out -split '(?m)^---[ \t]*\r?$')) {
            if ($doc -match '(?m)^kind:[ \t]*Deployment[ \t]*\r?$') {
                if ($doc -match '(?m)^[ \t]*replicas:[ \t]*(\d+)') { $depReplicas = [int]$Matches[1] }
            }
            elseif ($doc -match '(?m)^kind:[ \t]*HorizontalPodAutoscaler[ \t]*\r?$') {
                if ($doc -match '(?m)^[ \t]*minReplicas:[ \t]*(\d+)') { $hpaMin = [int]$Matches[1] }
            }
        }
        if ($null -ne $depReplicas -and $null -ne $hpaMin -and $depReplicas -ne $hpaMin) {
            $fails += ($ovlName + ": HPA minReplicas=$hpaMin 与 Deployment replicas=$depReplicas 不一致")
        }
    }
    if ($fails.Count -eq 0) { Add-Result 'T2' 'Kustomize overlay 构建' 'PASS' ("{0}/{1} kustomize 构建成功 + 渲染断言通过" -f $built.Count, $ovls.Count) }
    else { Add-Result 'T2' 'Kustomize overlay 构建' 'FAIL' ($fails -join ' | ') }
}

# ── T3 YAML ──────────────────────────────────────────────────────────
if (-not $pythonExe) {
    Add-Result 'T3' 'YAML 解析' 'SKIP' '未找到 python'
} else {
    $yamlFiles = $allFiles | Where-Object { $_.Extension -in @('.yaml','.yml') }
    $py = @'
import sys, yaml
bad = []
nonk8s = []
for p in sys.argv[1:]:
    try:
        with open(p, encoding='utf-8') as f:
            docs = [d for d in yaml.safe_load_all(f) if d is not None]
        for d in docs:
            if isinstance(d, dict) and 'kind' in d and 'apiVersion' not in d:
                bad.append(p + ' : kind 存在但缺 apiVersion')
    except Exception as e:
        bad.append(p + ' : ' + str(e).split('\n')[0][:120])
for b in bad: print('ERR|' + b)
print('TOTAL|' + str(len(sys.argv)-1))
'@
    $tmp = Join-Path $env:TEMP 'opshub-yamlcheck.py'
    [System.IO.File]::WriteAllText($tmp, $py, (New-Object System.Text.UTF8Encoding($false)))
    $out = & $pythonExe $tmp @($yamlFiles.FullName) 2>&1 | Out-String
    $errs = @(($out -split "`n") | Where-Object { $_ -like 'ERR|*' })
    if ($errs.Count -eq 0) {
        Add-Result 'T3' 'YAML 解析' 'PASS' ("$($yamlFiles.Count)/$($yamlFiles.Count) 文件解析通过")
    } else {
        Add-Result 'T3' 'YAML 解析' 'FAIL' ("$($errs.Count) 个文件失败: " + (($errs | Select-Object -First 3) -join ' ; '))
    }
}

# ── T4 JSON ──────────────────────────────────────────────────────────
if (-not $pythonExe) {
    Add-Result 'T4' 'JSON 解析' 'SKIP' '未找到 python'
} else {
    $jsonFiles = $allFiles | Where-Object { $_.Extension -eq '.json' }
    $py = @'
import sys, json
bad = []
for p in sys.argv[1:]:
    try:
        with open(p, encoding='utf-8-sig') as f:
            json.load(f)
    except Exception as e:
        bad.append(p + ' : ' + str(e)[:120])
for b in bad: print('ERR|' + b)
print('TOTAL|' + str(len(sys.argv)-1))
'@
    $tmp = Join-Path $env:TEMP 'opshub-jsoncheck.py'
    [System.IO.File]::WriteAllText($tmp, $py, (New-Object System.Text.UTF8Encoding($false)))
    $out = & $pythonExe $tmp @($jsonFiles.FullName) 2>&1 | Out-String
    $errs = @(($out -split "`n") | Where-Object { $_ -like 'ERR|*' })
    if ($errs.Count -eq 0) { Add-Result 'T4' 'JSON 解析' 'PASS' "$($jsonFiles.Count)/$($jsonFiles.Count) 文件解析通过" }
    else { Add-Result 'T4' 'JSON 解析' 'FAIL' ("$($errs.Count) 个文件失败: " + (($errs | Select-Object -First 3) -join ' ; ')) }
}

# ── T5 PowerShell 5.1 AST ───────────────────────────────────────────
$psFiles = $allFiles | Where-Object { $_.Extension -eq '.ps1' }
$psErrs = @()
foreach ($f in $psFiles) {
    $errs = $null; $toks = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$toks, [ref]$errs)
    if ($errs -and $errs.Count -gt 0) {
        $psErrs += ((& $rel $f) + ' : L' + $errs[0].Extent.StartLineNumber + ' ' + $errs[0].Message)
    }
}
if ($psErrs.Count -eq 0) { Add-Result 'T5' 'PowerShell 5.1 AST 解析' 'PASS' "$($psFiles.Count)/$($psFiles.Count) 脚本 0 error" }
else { Add-Result 'T5' 'PowerShell 5.1 AST 解析' 'FAIL' ("$($psErrs.Count) 个脚本有错: " + (($psErrs | Select-Object -First 3) -join ' ; ')) }

# ── T6 Bash 语法 ─────────────────────────────────────────────────────
$shFiles = $allFiles | Where-Object { $_.Extension -eq '.sh' }
if (-not $bashExe) {
    Add-Result 'T6' 'Bash 语法检查' 'SKIP' '未找到 bash'
} else {
    $shErrs = @()
    foreach ($f in $shFiles) {
        $out = & $bashExe -n $f.FullName 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { $shErrs += ((& $rel $f) + ' : ' + (($out.Trim() -split "`n")[0])) }
    }
    if ($shErrs.Count -eq 0) { Add-Result 'T6' 'Bash 语法检查' 'PASS' "$($shFiles.Count)/$($shFiles.Count) 脚本语法通过" }
    else { Add-Result 'T6' 'Bash 语法检查' 'FAIL' ("$($shErrs.Count) 个脚本有错: " + (($shErrs | Select-Object -First 3) -join ' ; ')) }
}

# ── T7 Node 语法 ─────────────────────────────────────────────────────
$jsFiles = $allFiles | Where-Object { $_.Extension -in @('.js','.mjs','.cjs') }
if (-not $nodeExe) {
    Add-Result 'T7' 'Node.js 语法检查' 'SKIP' '未找到 node'
} else {
    $jsErrs = @()
    foreach ($f in $jsFiles) {
        $out = & $nodeExe --check $f.FullName 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { $jsErrs += ((& $rel $f) + ' : ' + (($out.Trim() -split "`n")[0])) }
    }
    if ($jsErrs.Count -eq 0) { Add-Result 'T7' 'Node.js 语法检查' 'PASS' "$($jsFiles.Count)/$($jsFiles.Count) 文件语法通过" }
    else { Add-Result 'T7' 'Node.js 语法检查' 'FAIL' ("$($jsErrs.Count) 个文件有错: " + (($jsErrs | Select-Object -First 3) -join ' ; ')) }
}

# ── T8 Python 语法 ───────────────────────────────────────────────────
$pyFiles = $allFiles | Where-Object { $_.Extension -eq '.py' }
if (-not $pythonExe) {
    Add-Result 'T8' 'Python 语法检查' 'SKIP' '未找到 python'
} else {
    $pyErrs = @()
    foreach ($f in $pyFiles) {
        $out = & $pythonExe -m py_compile $f.FullName 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { $pyErrs += ((& $rel $f) + ' : ' + (($out.Trim() -split "`n")[0])) }
    }
    if ($pyErrs.Count -eq 0) { Add-Result 'T8' 'Python 语法检查' 'PASS' "$($pyFiles.Count)/$($pyFiles.Count) 文件语法通过" }
    else { Add-Result 'T8' 'Python 语法检查' 'FAIL' ("$($pyErrs.Count) 个文件有错: " + (($pyErrs | Select-Object -First 3) -join ' ; ')) }
}

# ── T9 Terraform 变量静态检查 ────────────────────────────────────────
$tfDir = Join-Path $RepoRoot 'devops-design\03-implementation\iac\terraform'
$tfFiles = @(Get-ChildItem -File -Filter *.tf $tfDir -ErrorAction SilentlyContinue)
if ($tfFiles.Count -eq 0) {
    Add-Result 'T9' 'Terraform 变量静态检查' 'SKIP' '未找到 .tf 文件'
} else {
    $decl = @{}; $refs = @{}
    foreach ($f in $tfFiles) {
        $t = Get-Content $f.FullName -Raw
        foreach ($m in [regex]::Matches($t, '(?m)^\s*variable\s+"([^"]+)"')) {
            $n = $m.Groups[1].Value
            if ($decl.ContainsKey($n)) { $decl[$n] += 1 } else { $decl[$n] = 1 }
        }
        foreach ($m in [regex]::Matches($t, '\bvar\.([A-Za-z0-9_]+)')) {
            $n = $m.Groups[1].Value
            if ($refs.ContainsKey($n)) { $refs[$n] += 1 } else { $refs[$n] = 1 }
        }
    }
    $dups = @($decl.Keys | Where-Object { $decl[$_] -gt 1 })
    $missing = @($refs.Keys | Where-Object { -not $decl.ContainsKey($_) })
    $unused = @($decl.Keys | Where-Object { -not $refs.ContainsKey($_) })
    if ($dups.Count -eq 0 -and $missing.Count -eq 0) {
        $u = if ($unused.Count) { "；未使用变量 $($unused.Count) 个（提示级）" } else { '' }
        Add-Result 'T9' 'Terraform 变量静态检查' 'PASS' "0 重复声明 / 0 未声明引用$u"
    } else {
        Add-Result 'T9' 'Terraform 变量静态检查' 'FAIL' ("重复: $($dups -join ',')；未声明引用: $($missing -join ',')")
    }
}

# ── T10/T11 凭据扫描 ─────────────────────────────────────────────────
# 注意：密钥字符串必须拆开拼接，否则本脚本自身会被扫描器命中
$secrets = @(
    ('wG0YYYIbL' + 'XX31dVf'),
    ('99T57nvHHj' + 'xhj-Tg'),
    ('admin12'    + '3'),
    ('changeme-'  + 'please'),
    ('grafana-client-' + 'secret-change-me'),
    ('Harbor12'   + '345'),
    ('pagerduty-integration-' + 'key-change-me'),
    ('minio12'    + '3')
)
$credPat = ($secrets -join '|')

if (-not $gitExe) {
    Add-Result 'T10' '明文凭据扫描（工作区+新主干）' 'SKIP' '未找到 git'
    Add-Result 'T11' '旧历史残留（待推送/待清理）' 'SKIP' '未找到 git'
} else {
    # 工作区
    $wsHits = @(Select-String -Path $allFiles.FullName -Pattern $credPat -ErrorAction SilentlyContinue)
    # 新主干 master 的每个提交
    $mainCommits = @(& $gitExe -C $RepoRoot rev-list master 2>$null)
    $trunkHits = @()
    foreach ($c in $mainCommits) {
        $g = & $gitExe -C $RepoRoot grep -I -l -E $credPat $c 2>$null
        if ($g) { $trunkHits += ($c.Substring(0,7) + ': ' + (($g | ForEach-Object { ($_ -split ':',2)[1] }) -join ', ')) }
    }
    if ($wsHits.Count -eq 0 -and $trunkHits.Count -eq 0) {
        Add-Result 'T10' '明文凭据扫描（工作区+新主干）' 'PASS' ("工作区 0 处；master $($mainCommits.Count) 个提交 0 命中")
    } else {
        $d = @()
        if ($wsHits.Count -gt 0) { $d += ("工作区 " + $wsHits.Count + " 处: " + (($wsHits | Select-Object -First 3 | ForEach-Object { $_.Path.Substring($RepoRoot.Length + 1) + ':' + $_.LineNumber }) -join ', ')) }
        if ($trunkHits.Count -gt 0) { $d += ("主干 " + $trunkHits.Count + " 个提交: " + (($trunkHits | Select-Object -First 2) -join ' ; ')) }
        Add-Result 'T10' '明文凭据扫描（工作区+新主干）' 'FAIL' ($d -join ' | ')
    }

    # 其它 refs（旧远端跟踪分支 + 本地备份）仍可达的旧历史
    $refs = @(& $gitExe -C $RepoRoot for-each-ref --format='%(refname)' refs/heads refs/remotes refs/tags 2>$null)
    $legacy = @{}
    $seen = @{}
    foreach ($ref in $refs) {
        if ($ref -eq 'refs/heads/master') { continue }
        foreach ($c in @(& $gitExe -C $RepoRoot rev-list $ref 2>$null)) {
            if ($seen.ContainsKey($c)) { continue }
            $seen[$c] = $true
            $g = & $gitExe -C $RepoRoot grep -I -l -E $credPat $c 2>$null
            if ($g) {
                if (-not $legacy.ContainsKey($ref)) { $legacy[$ref] = 0 }
                $legacy[$ref]++
            }
        }
    }
    if ($legacy.Count -eq 0) {
        Add-Result 'T11' '旧历史残留（待推送/待清理）' 'PASS' '其它 refs 中 0 个提交仍含明文'
    } else {
        $desc = (($legacy.GetEnumerator() | Sort-Object Name | ForEach-Object { $_.Key + ' -> ' + $_.Value + ' 个提交' }) -join '; ')
        Add-Result 'T11' '旧历史残留（待推送/待清理）' 'WARN' ("$desc（本地重写后旧 ref 仍可达，需推送新历史并删除备份 ref）")
    }
}

# ── T12 脚本编码检查 ─────────────────────────────────────────────────
# PowerShell 5.1 读取无 BOM 的 UTF-8 脚本时按 ANSI 代码页解码：
#   含中文的 .ps1 会解析失败（中文 Windows）或输出乱码（西文 Windows）。
# 修复方式是存为 UTF-8 **with BOM**。
# 反之 .sh 绝不能带 BOM —— BOM 会破坏 shebang，导致脚本无法执行。
$psBomBad = @()
foreach ($f in ($allFiles | Where-Object { $_.Extension -eq '.ps1' })) {
    $b = [System.IO.File]::ReadAllBytes($f.FullName)
    $hasBom = ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
    $nonAscii = $false
    for ($i = 0; $i -lt $b.Length; $i++) { if ($b[$i] -gt 127) { $nonAscii = $true; break } }
    if ($nonAscii -and -not $hasBom) { $psBomBad += ((& $rel $f)) }
}
$shBomBad = @()
$shCrlf = @()
foreach ($f in ($allFiles | Where-Object { $_.Extension -eq '.sh' })) {
    $b = [System.IO.File]::ReadAllBytes($f.FullName)
    $hasBom = ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
    if ($hasBom) { $shBomBad += ((& $rel $f)); continue }
    for ($i = 0; $i -lt $b.Length - 1; $i++) {
        if ($b[$i] -eq 13 -and $b[$i+1] -eq 10) { $shCrlf += ((& $rel $f)); break }
    }
}
if ($psBomBad.Count -eq 0 -and $shBomBad.Count -eq 0) {
    if ($shCrlf.Count -eq 0) {
        Add-Result 'T12' '脚本编码（ps1 带 BOM / sh 不带 BOM）' 'PASS' '全部符合约定'
    } else {
        Add-Result 'T12' '脚本编码（ps1 带 BOM / sh 不带 BOM）' 'WARN' ("工作区 $($shCrlf.Count) 个 .sh 为 CRLF（core.autocrlf=true 且无 .gitattributes）；仓库存储层为 LF，在 WSL 直接执行 ./x.sh 会报 bad interpreter。建议加 .gitattributes: * text=auto eol=lf")
    }
} else {
    $d = @()
    if ($psBomBad.Count -gt 0) { $d += ("缺 BOM 的中文 .ps1 " + $psBomBad.Count + " 个: " + (($psBomBad | Select-Object -First 5) -join ', ')) }
    if ($shBomBad.Count -gt 0) { $d += ("带 BOM 的 .sh " + $shBomBad.Count + " 个: " + (($shBomBad | Select-Object -First 5) -join ', ')) }
    Add-Result 'T12' '脚本编码（ps1 带 BOM / sh 不带 BOM）' 'FAIL' ($d -join ' | ')
}

# ── T13 指标链路一致性 ───────────────────────────────────────────────
# 业务指标的采集链路横跨应用侧 / 采集侧 / 消费侧三份文件，
# 任何一端对不上都会静默失效（ArgoCD 仍显示 Synced/Healthy，指标却是断的）。
# 见 tools/verify/check-metric-chain.py 的说明。
if (-not $pythonExe) {
    Add-Result 'T13' '指标链路一致性' 'SKIP' '未找到 python'
} else {
    $checker = Join-Path $RepoRoot 'tools\verify\check-metric-chain.py'
    if (-not (Test-Path $checker)) {
        Add-Result 'T13' '指标链路一致性' 'FAIL' '缺少 tools/verify/check-metric-chain.py'
    } else {
        $o = & $pythonExe $checker $RepoRoot 2>&1 | Out-String
        $rc = $LASTEXITCODE
        $lines = @($o -split "`n" | Where-Object { $_.Trim() })
        $bad = @($lines | Where-Object { $_ -like 'FAIL|*' })
        $skip = @($lines | Where-Object { $_ -like 'SKIP|*' })
        $sum = ($lines | Where-Object { $_ -like 'SUMMARY|*' } | Select-Object -First 1)
        if ($rc -eq 0) {
            if ($skip.Count -gt 0) {
                Add-Result 'T13' '指标链路一致性' 'SKIP' (($skip -join ' | ') -replace '^SKIP\|','')
            } else {
                Add-Result 'T13' '指标链路一致性' 'PASS' ("NetworkPolicy 放行语义 + ServiceMonitor + adapter 规则一致（" + ($sum -replace '^SUMMARY\|','') + "）")
            }
        } else {
            Add-Result 'T13' '指标链路一致性' 'FAIL' (($bad -join ' | ') -replace '^FAIL\|','')
        }
    }
}

# ── T14 SLO 告警规则一致性 ───────────────────────────────────────────
# 告警规则和「应用真实暴露的指标」分属不同文件，没有任何机制保证一致，
# 结果就是规则全是死规则（P0-9）。见 tools/verify/check-slo-rules.py 的说明。
if (-not $pythonExe) {
    Add-Result 'T14' 'SLO 告警规则一致性' 'SKIP' '未找到 python'
} else {
    $sloChecker = Join-Path $RepoRoot 'tools\verify\check-slo-rules.py'
    if (-not (Test-Path $sloChecker)) {
        Add-Result 'T14' 'SLO 告警规则一致性' 'FAIL' '缺少 tools/verify/check-slo-rules.py'
    } else {
        $o2 = & $pythonExe $sloChecker $RepoRoot 2>&1 | Out-String
        $rc2 = $LASTEXITCODE
        $lines2 = @($o2 -split "`n" | Where-Object { $_.Trim() })
        $bad2 = @($lines2 | Where-Object { $_ -like 'FAIL|*' })
        $skip2 = @($lines2 | Where-Object { $_ -like 'SKIP|*' })
        $sum2 = ($lines2 | Where-Object { $_ -like 'SUMMARY|*' } | Select-Object -First 1)
        if ($rc2 -eq 0) {
            if ($skip2.Count -gt 0) {
                Add-Result 'T14' 'SLO 告警规则一致性' 'SKIP' (($skip2 -join ' | ') -replace '^SKIP\|','')
            } else {
                Add-Result 'T14' 'SLO 告警规则一致性' 'PASS' ("规则引用的指标/job 与应用源码一致（" + ($sum2 -replace '^SUMMARY\|','') + "）")
            }
        } else {
            Add-Result 'T14' 'SLO 告警规则一致性' 'FAIL' (($bad2 -join ' | ') -replace '^FAIL\|','')
        }
    }
}

# ── 结果表 ───────────────────────────────────────────────────────────
Write-Host ''
Write-Host '------------------------------------------------------------' -ForegroundColor Cyan
Write-Host ' 验证结果' -ForegroundColor Cyan
Write-Host '------------------------------------------------------------' -ForegroundColor Cyan
Write-Host (' {0,-4} {1,-32} {2,-6} {3}' -f 'ID','检查项','结果','详情') -ForegroundColor Cyan
foreach ($r in $results) {
    $color = switch ($r.Status) { 'PASS' { 'Green' } 'FAIL' { 'Red' } 'WARN' { 'Yellow' } 'SKIP' { 'DarkGray' } default { 'Gray' } }
    $d = $r.Detail; if ($d.Length -gt 150) { $d = $d.Substring(0,150) + '...' }
    Write-Host (' {0,-4} {1,-32} {2,-6} {3}' -f $r.Id, $r.Name, $r.Status, $d) -ForegroundColor $color
}
$nFail = @($results | Where-Object { $_.Status -eq 'FAIL' }).Count
$nPass = @($results | Where-Object { $_.Status -eq 'PASS' }).Count
$nSkip = @($results | Where-Object { $_.Status -eq 'SKIP' }).Count
Write-Host '------------------------------------------------------------' -ForegroundColor Cyan
Write-Host (" 通过 $nPass / 失败 $nFail / 跳过 $nSkip （共 $($results.Count) 项）") -ForegroundColor $(if($nFail -eq 0){'Green'}else{'Red'})
Write-Host '------------------------------------------------------------' -ForegroundColor Cyan
Write-Host ''

if ($nFail -gt 0) { exit 1 } else { exit 0 }

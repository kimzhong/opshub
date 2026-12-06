# 采集端到端测试截图（凭据仅从集群 Secret 读取到进程环境变量，不落盘、不打印）
$ErrorActionPreference = 'Stop'
$ctx = 'kind-ops-mgmt'
$repo = 'C:\Users\kim\Documents\GitHub\opshub'

function Get-SecretValue([string]$ns, [string]$name, [string]$key) {
  $b64 = kubectl --context $ctx -n $ns get secret $name -o "jsonpath={.data.$key}"
  if (-not $b64) { return $null }
  return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64.Trim()))
}

$env:GRAFANA_PASSWORD = Get-SecretValue 'monitoring' 'prometheus-grafana' 'admin-password'
$env:GRAFANA_USER     = Get-SecretValue 'monitoring' 'prometheus-grafana' 'admin-user'
$env:ARGOCD_PASSWORD  = Get-SecretValue 'argocd' 'argocd-initial-admin-secret' 'password'
$env:CHROME_PATH      = 'C:\Program Files\Google\Chrome\Application\chrome.exe'

Write-Output ("Grafana 用户: {0} / 密码长度 {1}" -f $env:GRAFANA_USER, $env:GRAFANA_PASSWORD.Length)
Write-Output ("ArgoCD 密码长度: {0}" -f $env:ARGOCD_PASSWORD.Length)
Write-Output ''

Set-Location (Join-Path $repo 'tools\e2e')
node capture-screenshots.mjs @args

# 清理进程环境里的明文凭据
$env:GRAFANA_PASSWORD = $null
$env:ARGOCD_PASSWORD  = $null

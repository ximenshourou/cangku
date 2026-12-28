# 数字小铺库存监控（GitHub Actions 版）
# 由 GitHub Actions 每 10 分钟调度；Webhook 地址从环境变量 WEBHOOK_URL 读取
# 时区：监控时段与时间戳均按北京时间计算

$ErrorActionPreference = 'Stop'

$hookUrl   = $env:WEBHOOK_URL
$stateFile = Join-Path $PSScriptRoot 'stock_state.json'
$prodFile  = Join-Path $PSScriptRoot 'products.json'

$bjZone = [System.TimeZoneInfo]::FindSystemTimeZoneById('Asia/Shanghai')
$nowBj  = [System.TimeZoneInfo]::ConvertTime([DateTime]::UtcNow, $bjZone)
$now    = $nowBj.ToString('yyyy-MM-dd HH:mm')
$testMode = ($env:TEST_MODE -eq 'true')

function Write-Log([string]$msg) { Write-Host "$(Get-Date -Format 'HH:mm:ss')  $msg" }

# 显示名清理：去掉 ChatGPT 前缀；US 短信验证 → US  yan证
function Format-DisplayName([string]$n) {
    $n = $n -replace '(?i)^chatgpt\s+', ''
    if ($n -match '^US\s*短信验证$') { $n = 'US  yan证' }
    return $n
}

# 监控时段限制（products.json 的 monitor_start / monitor_end，北京时间；留空 = 全天监控）
$cfg = $null
try { $cfg = Get-Content $prodFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
$mStart = [string]$cfg.monitor_start
$mEnd   = [string]$cfg.monitor_end
if (-not $testMode -and $mStart -and $mEnd) {
    try {
        $sTs = [TimeSpan]::Parse($mStart)
        $eTs = [TimeSpan]::Parse($mEnd)
        if ($nowBj.TimeOfDay -lt $sTs -or $nowBj.TimeOfDay -ge $eTs) {
            Write-Log "非监控时段（$mStart - $mEnd 北京时间），本轮跳过"
            exit 0
        }
    } catch { Write-Log "监控时段配置无效（$mStart / $mEnd），按全天监控处理" }
}

$products = @()
try { $products = @($cfg.products | ForEach-Object { [pscustomobject]@{ slug = $_.slug; name = $_.name } }) } catch {}
if (-not $products) { Write-Log 'products.json 无商品，退出'; exit 0 }

function Send-Feishu([string]$markdown) {
    $body = @{ msg_type = 'interactive'; card = @{ elements = @(@{ tag = 'markdown'; content = $markdown }) } } | ConvertTo-Json -Depth 6
    try {
        $r = Invoke-RestMethod -Uri $hookUrl -Method Post -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 20
        if ($r.StatusCode -eq 0) { Write-Log '飞书通知已发送' }
        else { Write-Log "飞书发送失败: $($r.StatusCode) $($r.Msg)" }
    } catch { Write-Log "飞书发送异常: $($_.Exception.Message)" }
}

# 企微群机器人推送（文本消息 + @所有人）；未配置 WECOM_WEBHOOK 时静默跳过
function Send-Wecom([string]$markdown) {
    if (-not $env:WECOM_WEBHOOK) { return }
    $plain = $markdown -replace '<at[^>]*></at>\s*', '' -replace '\*\*', '' -replace '\[([^\]]*)\]\(([^)]*)\)', '$2' -replace '━━+', '----------'
    $plain = "【库存监控提醒】`n`n" + $plain
    $body = @{ msgtype = 'text'; text = @{ content = $plain; mentioned_list = @('@all') } } | ConvertTo-Json -Depth 5
    try {
        $r = Invoke-RestMethod -Uri $env:WECOM_WEBHOOK -Method Post -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 20
        if ($r.errcode -eq 0) { Write-Log '企微通知已发送' }
        else { Write-Log "企微发送失败: $($r.errcode) $($r.errmsg)" }
    } catch { Write-Log "企微发送异常: $($_.Exception.Message)" }
}

# 读取上次状态
$state = @{}
if (Test-Path $stateFile) {
    try { (Get-Content $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $state[$_.Name] = $_.Value } } catch {}
}

# 频率控制：GitHub cron 固定每 10 分钟触发，实际间隔跟随 products.json 的 interval_minutes
$interval = 10
try { $interval = [int]$cfg.interval_minutes } catch {}
if ($interval -lt 1) { $interval = 1 }
$lastRunStr = ''
try { $lastRunStr = [string]$state['_last_run'].time } catch {}

# 每日心跳：每天 9 点后第一轮发一次状态汇报，证明云端存活
$lastHb = ''
# 每天固定三个时间点汇报库存：09:00 / 12:00 / 18:00（北京时间）
try { $lastHb = [string]$state['_heartbeat'].time } catch {}
$isHbDue = $false
if (-not $testMode) {
    foreach ($slot in @('09:00', '12:00', '18:00')) {
        try {
            $slotTs = [datetime]::ParseExact("$($nowBj.ToString('yyyy-MM-dd')) $slot", 'yyyy-MM-dd HH:mm', $null)
            $lastTs = if ($lastHb) { [datetime]::ParseExact($lastHb, 'yyyy-MM-dd HH:mm', $null) } else { [datetime]::MinValue }
            if ($nowBj -ge $slotTs -and $lastTs -lt $slotTs) { $isHbDue = $true }
        } catch {}
    }
}

if (-not $testMode -and -not $isHbDue -and $lastRunStr) {
    try {
        $lastRun = [DateTime]::ParseExact($lastRunStr, 'yyyy-MM-dd HH:mm', $null)
        $elapsed = ($nowBj - $lastRun).TotalMinutes
        if ($elapsed -lt ($interval - 0.5)) {
            Write-Log ("距上次检查 {0:N1} 分钟，未到 {1} 分钟间隔，跳过" -f $elapsed, $interval)
            exit 0
        }
    } catch {}
}

$notifications = @()
$newState = @{}
$statusLines = @()
$firstStatus = $true
$soldNow = @()

foreach ($p in $products) {
    $origName = $p.name
    $p.name = Format-DisplayName $p.name
    $data = $null
    for ($i = 0; $i -lt 2 -and -not $data; $i++) {   # 失败重试一次
        try { $data = Invoke-RestMethod -Uri "https://shuzixs.cn/api/v1/public/products/$($p.slug)" -Headers @{ Accept = 'application/json' } -TimeoutSec 20 } catch { Start-Sleep -Seconds 3 }
    }

    if (-not $data) {
        $newState[$p.slug] = @{ status = 'error'; time = $now }
        if (-not $firstStatus) { $statusLines += '' }
        $firstStatus = $false
        $statusLines += $p.name
        $statusLines += '- ⚠️ 查询失败'
        if ($state[$p.slug].status -ne 'error') {
            $notifications += "<at id=all></at>`n`n**⚠️ 库存检查失败**`n`n**$($p.name)** 连续两次请求失败，本轮未能检查。`n`n- 时间：$now`n- [商品页面](https://shuzixs.cn/products/$($p.slug))"
        }
        continue
    }

    if ($data -and -not $data.data) {
        # 接口正常返回但没有商品数据 = 商品已下架
        $newState[$p.slug] = @{ status = 'offline'; time = $now }
        if (-not $firstStatus) { $statusLines += '' }
        $firstStatus = $false
        $statusLines += $p.name
        $statusLines += '- ⛔ 已下架'
        if ($state[$p.slug].status -ne 'offline') {
            $notifications += "<at id=all></at>`n`n**⛔ 商品下架**`n`n**$($p.name)** 已从网站下架，接口已查不到该商品。`n`n- 时间：$now`n- [商品页面](https://shuzixs.cn/products/$($p.slug))"
        }
        continue
    }

    # 空壳检测：接口有商品但规格名全为空 = 商品已被清空，视为下架
    $nameOk = $false
    foreach ($s in @($data.data.skus)) {
        $n = $s.spec_values.'zh-CN'
        if (-not $n) { $n = ($s.spec_values.PSObject.Properties | Select-Object -First 1).Value }
        if ($n) { $nameOk = $true; break }
    }
    if (-not $nameOk) {
        $newState[$p.slug] = @{ status = 'offline'; time = $now }
        if (-not $firstStatus) { $statusLines += '' }
        $firstStatus = $false
        $statusLines += $p.name
        $statusLines += '- ⛔ 已下架'
        if ($state[$p.slug].status -ne 'offline') {
            $notifications += "<at id=all></at>`n`n**⛔ 商品下架**`n`n**$($p.name)** 商品内容已被清空（空壳），视为下架。`n`n- 时间：$now`n- [商品页面](https://shuzixs.cn/products/$($p.slug))"
        }
        continue
    }

    $soldOut = [bool]$data.data.is_sold_out
    $skuMap = @{}
    foreach ($s in @($data.data.skus)) {
        $skuName = $s.spec_values.'zh-CN'
        if (-not $skuName) { $skuName = ($s.spec_values.PSObject.Properties | Select-Object -First 1).Value }
        if ($skuName -like 'Codex*') { $skuName = 'Codex 接ma' }
        $skuName = $skuName -replace ("^" + ($origName -replace '\s+', '\s*') + "\s*"), ''
        $skuMap[$skuName] = [bool]$s.is_sold_out
    }
    if (-not $skuMap.Count) { $skuMap['全部规格'] = $soldOut }

    $soldCount = @($skuMap.Values | Where-Object { $_ }).Count
    $prodStatus = if ($soldCount -eq $skuMap.Count) { 'sold_out' } elseif ($soldCount -gt 0) { 'partial' } else { 'in_stock' }
    $newState[$p.slug] = @{ status = $prodStatus; skus = $skuMap; time = $now }

    # 生成该商品的状态展示行（测试/心跳消息用）
    if (-not $firstStatus) { $statusLines += '' }
    $firstStatus = $false
    $statusLines += $p.name
    foreach ($k in $skuMap.Keys) {
        $ic = if ($skuMap[$k]) { '❌' } else { '✅' }
        $statusLines += "- ${k}：$ic"
        if ($skuMap[$k]) { $soldNow += [pscustomobject]@{ text = "$($p.name)"; sku = $k; slug = $p.slug } }
    }

    $prevSkus = @{}
    if ($state[$p.slug] -and $state[$p.slug].skus) {
        $state[$p.slug].skus.PSObject.Properties | ForEach-Object { $prevSkus[$_.Name] = [bool]$_.Value }
    }

    if ($state[$p.slug].status -eq 'error') {
        $notifications += "<at id=all></at>`n`n**✅ 检查恢复：$($p.name)**`n`n上一轮检查失败，本轮已恢复正常检查，当前状态：$(if ($prodStatus -eq 'in_stock') { '有货' } else { '存在无货规格' })。`n`n- 时间：$now"
    }
    if ($state[$p.slug].status -eq 'offline') {
        $notifications += "<at id=all></at>`n`n**🔄 商品重新上架：$($p.name)**`n`n该商品已重新上架，恢复监控，当前状态：$(if ($prodStatus -eq 'in_stock') { '有货' } else { '存在无货规格' })。`n`n- 时间：$now"
    }

    $justBack    = @($skuMap.Keys | Where-Object { -not $skuMap[$_] -and $prevSkus.ContainsKey($_) -and $prevSkus[$_] })
    $hasBaseline = $prevSkus.Count -gt 0   # 首轮只建基线

    # 每轮扫描到无货的规格都提醒，一款规格一条独立消息（带商品链接）
    if ($hasBaseline) {
        foreach ($s in @($skuMap.Keys | Where-Object { $skuMap[$_] })) {
            $notifications += "<at id=all></at>`n`n**📢 补货通知（无货提醒）**`n`n❌ $($p.name)`n规格：$s`n🔗 https://shuzixs.cn/products/$($p.slug)`n`n时间：$now`n━━━━━━━━━━━━"
        }
    }
    if ($hasBaseline -and $justBack) {
        $lines = ($justBack | ForEach-Object { "- ✅ $_ 有货" }) -join "`n"
        $notifications += "<at id=all></at>`n`n**✅ 恢复有货：$($p.name)**`n`n以下规格恢复可购买：`n`n$lines`n`n- 时间：$now`n- [前往商品页面](https://shuzixs.cn/products/$($p.slug))"
    }
}

foreach ($n in $notifications) { Send-Feishu $n; Send-Wecom $n }

if ($testMode -or $isHbDue) {
    foreach ($s in $soldNow) {
        Send-Feishu "<at id=all></at>`n`n**📢 补货通知（无货提醒）**`n`n❌ $($s.text)`n规格：$($s.sku)`n🔗 https://shuzixs.cn/products/$($s.slug)`n`n时间：$now`n━━━━━━━━━━━━"
    }
}
if ($testMode) {
    $msg = "<at id=all></at>`n`n**🧪 云端测试**（GitHub Actions 直发，说明云端链路正常）`n`n" + ($statusLines -join "`n") + "`n`n- 时间：$now"
    Send-Feishu $msg
    Send-Wecom $msg
}
if ($isHbDue) {
    $msg = "<at id=all></at>`n`n**📊 库存汇报**（云端监控正常运行）`n`n" + ($statusLines -join "`n") + "`n`n- 时间：$now"
    Send-Feishu $msg
    Send-Wecom $msg
    $newState['_heartbeat'] = @{ time = $now }
}

$newState['_last_run'] = @{ time = $now }
$newState | ConvertTo-Json -Depth 4 | Set-Content -Path $stateFile -Encoding utf8NoBOM

$statusText = ($products | ForEach-Object { "$($_.name)=$($newState[$_.slug].status)" }) -join ', '
Write-Log "检查完成：$statusText；通知 $($notifications.Count) 条"

<#
.SYNOPSIS
    检测 ZeroHook 语言包与主脚本之间的漂移（drift）。

.DESCRIPTION
    上游每次发版都会改动大量 UI 文案。本脚本把"哪些译文失效了、哪些新文案还没翻"
    变成两份清单，避免靠肉眼在 4 万行脚本里找。只读，不修改任何文件。

    三个转义陷阱（不处理会产生大量假阳性）：
      - XAML 里 & 写成 &amp;
      - 符号写成 XML 实体，如 ↻ 写成 &#x21BB;、▾ 写成 &#x25BE;
      - 长句在脚本里被换行拆开
    因此匹配前会把脚本做一次 HTML 实体解码，并允许 key 内部换行当任意空白。

.PARAMETER ScriptPath
    主脚本路径。默认 <仓库根>\ZeroHook.ps1

.PARAMETER PackPath
    语言包路径。默认 <仓库根>\languages\zh-CN.json

.PARAMETER DiffFrom
    git 修订号。指定后只统计该修订到 HEAD 之间新增行里的文案，
    用于跟版时快速定位本次新增了什么。例如 -DiffFrom v1.3.8

.PARAMETER BaselineScript
    旧版本脚本文件路径，用于区分"本次新增"与"历史遗留"（不走 git 时用）。

.PARAMETER OutFile
    JSON 报告输出路径。默认 <仓库根>\i18n-drift-report.json

.PARAMETER MinLength
    新增文案候选的最短长度。默认 8。

.PARAMETER FailOnStale
    存在失效 key 时以退出码 1 结束，便于接入 CI。

.EXAMPLE
    .\check-i18n-drift.ps1 -DiffFrom v1.3.8

.EXAMPLE
    .\check-i18n-drift.ps1 -FailOnStale
#>
[CmdletBinding()]
param(
    [string]$ScriptPath,
    [string]$PackPath,
    [string]$DiffFrom,
    [string]$BaselineScript,
    [string]$OutFile,
    [int]$MinLength = 8,
    [switch]$FailOnStale
)

$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
if (-not $root) { $root = (Get-Location).Path }
if (-not $ScriptPath) { $ScriptPath = Join-Path $root 'ZeroHook.ps1' }
if (-not $PackPath)   { $PackPath   = Join-Path $root 'languages\zh-CN.json' }
if (-not $OutFile)    { $OutFile    = Join-Path $root 'i18n-drift-report.json' }

foreach ($p in @($ScriptPath, $PackPath)) {
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "找不到文件: $p" }
}
if ($BaselineScript -and -not (Test-Path -LiteralPath $BaselineScript -PathType Leaf)) {
    throw "找不到基线脚本: $BaselineScript"
}

$utf8 = New-Object System.Text.UTF8Encoding($false)

# ---------------------------------------------------------------- 读取输入
$scriptRaw = [System.IO.File]::ReadAllText($ScriptPath, $utf8)
$packText  = [System.IO.File]::ReadAllText($PackPath, $utf8)

try {
    $pack = $packText | ConvertFrom-Json
} catch {
    throw "语言包 JSON 解析失败（常见原因：同名 key 仅大小写不同）: $($_.Exception.Message)"
}

# HTML/XML 实体解码：&amp; &#x21BB; &#39; 等还原成原字符，用于匹配
function ConvertTo-DecodedText {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $t = $Text
    $t = [regex]::Replace($t, '&#x([0-9A-Fa-f]{1,6});', {
        param($m)
        $code = [Convert]::ToInt32($m.Groups[1].Value, 16)
        if ($code -gt 0 -and $code -le 0x10FFFF) { return [char]::ConvertFromUtf32($code) }
        return $m.Value
    })
    $t = [regex]::Replace($t, '&#([0-9]{1,7});', {
        param($m)
        $code = [Convert]::ToInt32($m.Groups[1].Value, 10)
        if ($code -gt 0 -and $code -le 0x10FFFF) { return [char]::ConvertFromUtf32($code) }
        return $m.Value
    })
    $t = $t.Replace('&quot;', '"').Replace('&apos;', "'").Replace('&lt;', '<').Replace('&gt;', '>')
    $t = $t.Replace('&amp;', '&')   # 放最后，避免二次解码
    return $t
}

$scriptText = ConvertTo-DecodedText -Text $scriptRaw

$baselineText = ''
if ($BaselineScript) {
    $baselineText = ConvertTo-DecodedText -Text ([System.IO.File]::ReadAllText($BaselineScript, $utf8))
}

$stringKeys = @()
if ($pack.strings) { $stringKeys = @($pack.strings.PSObject.Properties.Name) }
$phraseList = @()
if ($pack.phrases) { $phraseList = @($pack.phrases) }
$patternList = @()
if ($pack.patterns) { $patternList = @($pack.patterns) }

$lineCount = ($scriptRaw -split "`n").Count

Write-Host ''
Write-Host '=== ZeroHook-i18N 语言包漂移检测 ===' -ForegroundColor Cyan
Write-Host ("脚本    : {0}  ({1:N0} 行)" -f $ScriptPath, $lineCount)
Write-Host ("语言包  : {0}  ({1} strings / {2} phrases / {3} patterns)" -f $PackPath, $stringKeys.Count, $phraseList.Count, $patternList.Count)
if ($DiffFrom)       { Write-Host ("统计范围: 仅 {0}..HEAD 的新增行" -f $DiffFrom) }
if ($BaselineScript) { Write-Host ("基线    : {0}" -f $BaselineScript) }
Write-Host ''

# ---------------------------------------------------- 1) 失效 key
function Get-TextMatchState {
    param([string]$Haystack, [string]$Needle)
    if ([string]::IsNullOrEmpty($Needle)) { return 'exact' }

    # 生成待试变体：原文 + 逐层剥掉包裹的 [ ] / ( ) / " " / 冒号
    $variants = New-Object System.Collections.Generic.List[string]
    $variants.Add($Needle)
    $v = $Needle.Trim()
    if ($v -ne $Needle) { $variants.Add($v) }
    for ($i = 0; $i -lt 4; $i++) {
        if ($v.Length -lt 2) { break }
        $a = $v[0]; $b = $v[$v.Length - 1]
        $pair = (($a -eq '[' -and $b -eq ']') -or ($a -eq '(' -and $b -eq ')') -or
                 ($a -eq '"' -and $b -eq '"') -or ($a -eq "'" -and $b -eq "'"))
        if (-not $pair) { break }
        $v = $v.Substring(1, $v.Length - 2).Trim()
        if ($v.Length -gt 0) { $variants.Add($v) } else { break }
    }

    foreach ($cand in $variants) {
        if ([string]::IsNullOrEmpty($cand)) { continue }
        if ($Haystack.IndexOf($cand) -ge 0) { return 'exact' }
        # key 在脚本里可能被换行拆开，把换行当任意空白再试
        if ($cand -match "`n" -or $cand -match "`r") {
            $pattern = [regex]::Escape($cand) -replace '(\\\r)?\\\n', '\s+'
            try { if ([regex]::IsMatch($Haystack, $pattern)) { return 'exact' } } catch { }
        }
        # 脚本里可能仍保留实体写法，做一次反向编码再比
        $encoded = $cand.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;')
        if ($encoded -ne $cand -and $Haystack.IndexOf($encoded) -ge 0) { return 'exact' }
    }

    # 拼接型：key 里的 (...) / [...] 在运行时由变量填进去，脚本只有骨架
    # 例："Running (Manual)" 来自 "Running ($mode)"；"[AUTOMATIC]" 由 .ToUpper() 生成
    # 骨架是长片段，用大小写不敏感匹配，误判风险低
    foreach ($cand in $variants) {
        if ([string]::IsNullOrEmpty($cand)) { continue }
        $skeleton = [regex]::Replace($cand, '\((?:[^()]*)\)', '')
        $skeleton = [regex]::Replace($skeleton, '\[[^\[\]]*\]', '')
        $skeleton = ($skeleton -replace '\s+', ' ').Trim()
        if ($skeleton -eq $cand) { continue }
        if ($skeleton.Length -lt 4) { continue }
        if ($Haystack.IndexOf($skeleton, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return 'stitched' }
    }

    return 'missing'
}

# 兼容旧调用名
function Test-TextPresent {
    param([string]$Haystack, [string]$Needle)
    return ((Get-TextMatchState -Haystack $Haystack -Needle $Needle) -ne 'missing')
}

$staleStrings = New-Object System.Collections.Generic.List[string]
$stitchedStrings = New-Object System.Collections.Generic.List[string]
foreach ($k in $stringKeys) {
    $state = Get-TextMatchState -Haystack $scriptText -Needle $k
    if ($state -eq 'missing') { $staleStrings.Add($k) }
    elseif ($state -eq 'stitched') { $stitchedStrings.Add($k) }
}

$stalePhrases = New-Object System.Collections.Generic.List[string]
foreach ($p in $phraseList) {
    if ($p.en -and (Get-TextMatchState -Haystack $scriptText -Needle $p.en) -eq 'missing') { $stalePhrases.Add($p.en) }
}

Write-Host '[1] 失效 key（上游改了措辞，译文不再命中）' -ForegroundColor Yellow
Write-Host ("    strings 失效   : {0} / {1}" -f $staleStrings.Count, $stringKeys.Count)
Write-Host ("    strings 拼接型 : {0}（运行时由变量填充，静态不可判，不算失效）" -f $stitchedStrings.Count)
Write-Host ("    phrases 失效   : {0} / {1}" -f $stalePhrases.Count, $phraseList.Count)
if ($staleStrings.Count -gt 0) {
    Write-Host '    --- strings 明细 ---' -ForegroundColor DarkGray
    foreach ($s in $staleStrings) {
        $short = $s
        if ($short.Length -gt 110) { $short = $short.Substring(0, 110) + '...' }
        Write-Host ("      x {0}" -f $short)
    }
}
if ($stalePhrases.Count -gt 0) {
    Write-Host '    --- phrases 明细 ---' -ForegroundColor DarkGray
    foreach ($s in $stalePhrases) { Write-Host ("      x {0}" -f $s) }
}
Write-Host ''

# ---------------------------------------------------- 2) 未翻译文案
$attrPattern = '(?:Content|Text|ToolTip|Header|Title)="([^"{][^"]{2,})"'
$litPattern  = '"([^"$`\\{}\r\n]{' + $MinLength + ',})"'

function Get-CandidateSet {
    param([string]$Text)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    if ([string]::IsNullOrEmpty($Text)) { return $set }
    foreach ($m in [regex]::Matches($Text, $attrPattern)) { $null = $set.Add($m.Groups[1].Value) }
    foreach ($m in [regex]::Matches($Text, $litPattern))  { $null = $set.Add($m.Groups[1].Value) }
    return $set
}

# 候选来源：默认全脚本；给了 -DiffFrom 就只扫新增行
$candidateSource = $scriptText
if ($DiffFrom) {
    try {
        $diffLines = & git -C $root diff "$DiffFrom..HEAD" -- ZeroHook.ps1 2>$null
        if ($LASTEXITCODE -ne 0) { throw "git diff 失败" }
        $added = @($diffLines | Where-Object { $_ -match '^\+' -and $_ -notmatch '^\+\+\+' } | ForEach-Object { $_.Substring(1) })
        $candidateSource = ConvertTo-DecodedText -Text ($added -join "`n")
        Write-Host ("    （diff 新增行 {0} 行）" -f $added.Count) -ForegroundColor DarkGray
    } catch {
        Write-Warning ("-DiffFrom 失败，回退为全脚本扫描: {0}" -f $_.Exception.Message)
        $DiffFrom = $null
    }
}

$candidates = Get-CandidateSet -Text $candidateSource
$baselineSet = Get-CandidateSet -Text $baselineText

$knownKeys = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($k in $stringKeys) { $null = $knownKeys.Add($k) }
foreach ($p in $phraseList) { if ($p.en) { $null = $knownKeys.Add($p.en) } }

# 排除规则：路径、GUID、文件名、代码片段、正则
$rxPath     = '^(?:[A-Za-z]:\\|\\\\|%|HKCU|HKLM|HKCR|http|https|ftp|www\.|SOFTWARE\\|SYSTEM\\|Microsoft\\Windows)'
$rxGuid     = '^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-'
$rxFile     = '\.(exe|sys|dll|json|log|ps1|psm1|js|pdf|txt|xml|manifest|ico|etl|csv|bat|cmd)$'
$rxWildcard = '\*'
$rxCode     = '(\$|\.ToString\(|\.ToLower|\.Trim|\.Replace\(|-replace\s|\+=|;|\{|\}|\(\)|\[\])'
$rxRegexy   = '(\^|\\d|\\s|\(\?|\[[a-z]-[a-z]\])'
$rxPunct    = '^[^A-Za-z0-9]'

# 专有名词 / 技术标识：本身就该保留英文，不算"未翻译"
$rxFont     = '^(Segoe UI|Consolas|Cascadia|Tahoma|Arial|Calibri|Verdana)'
$rxFormat   = '(yyyy|MM-dd|HH:mm|%[sd])'
$rxConst    = '^[A-Z0-9_]{6,}$'
$rxMonthYr  = '^(January|February|March|April|May|June|July|August|September|October|November|December)\s+\d{4}$'
$rxThresh   = '(>=|<=|\bus\b|\bms\b|\bMB\b|\bGB\b)'
$rxProse    = '\b(the|and|of|to|is|are|for|with|that|this|you|your|if|when|it|all|any|not|can|will|from|into|only|was|were|has|have|does|did|but|or|be|must|should|may|need|needs|use|uses|using|by|on|in|at|as)\b'

$newCandidates = New-Object System.Collections.Generic.List[string]
$oldCandidates = New-Object System.Collections.Generic.List[string]
$properNouns   = New-Object System.Collections.Generic.List[string]

foreach ($c in $candidates) {
    $v = $c.Trim()
    if ($v.Length -lt 4) { continue }
    if ($v -notmatch '[A-Za-z]') { continue }
    if ($v -match $rxPath) { continue }
    if ($v -match $rxGuid) { continue }
    if ($v -match $rxFile) { continue }
    if ($v -match $rxWildcard) { continue }
    if ($v -match $rxCode) { continue }
    if ($v -match $rxRegexy) { continue }
    if ($v -match $rxPunct) { continue }

    $words = @($v -split '\s+' | Where-Object { $_ -ne '' })
    # 界面文案至少两个词；单块词需足够长且不像标识符
    if ($words.Count -lt 2) {
        if ($v.Length -lt 14) { continue }
        if ($v -cmatch '^[A-Z][a-z]+[A-Z]') { continue }   # CamelCase 标识符
    }

    if ($knownKeys.Contains($v)) { continue }

    # 专有名词判定：字体/格式串/常量/年月；短词组的阈值标签；或短词组且不含任何英文虚词
    # 以冒号结尾的是 UI 标签（如 "Ignored language files:"），即使无虚词也要翻
    $isProper = $false
    if ($v -match ':$') {
        $isProper = $false
    } elseif ($v -match $rxFont -or $v -match $rxFormat -or $v -match $rxConst -or $v -match $rxMonthYr) {
        $isProper = $true
    } elseif ($v -match $rxThresh -and $words.Count -le 6) {
        $isProper = $true
    } elseif ($v -notmatch $rxProse -and $words.Count -le 4) {
        $isProper = $true
    }

    if ($baselineText -and $baselineSet.Contains($v)) {
        $oldCandidates.Add($v)
    } elseif ($isProper) {
        $properNouns.Add($v)
    } else {
        $newCandidates.Add($v)
    }
}

Write-Host '[2] 未翻译的 UI 文案' -ForegroundColor Yellow
if ($baselineText) {
    Write-Host ("    本次新增 : {0}" -f $newCandidates.Count)
    Write-Host ("    历史遗留 : {0}" -f $oldCandidates.Count)
    Write-Host ("    专有名词 : {0}（品牌/驱动/字体/格式串，保留英文属正常）" -f $properNouns.Count)
} else {
    Write-Host ("    候选 : {0}" -f $newCandidates.Count)
    Write-Host ("    专有名词 : {0}（已排除，保留英文属正常）" -f $properNouns.Count)
}
$shown = @($newCandidates | Sort-Object)
if ($shown.Count -gt 0) {
    Write-Host '    --- 明细 ---' -ForegroundColor DarkGray
    foreach ($s in $shown) {
        $t = $s
        if ($t.Length -gt 110) { $t = $t.Substring(0, 110) + '...' }
        Write-Host ("      - {0}" -f $t)
    }
}
$properShown = @($properNouns | Sort-Object)
if ($properShown.Count -gt 0) {
    Write-Host '    --- 专有名词/技术标识（保留英文属正常，确认一下即可） ---' -ForegroundColor DarkGray
    foreach ($s in $properShown) {
        $t = $s
        if ($t.Length -gt 110) { $t = $t.Substring(0, 110) + '...' }
        Write-Host ("      . {0}" -f $t)
    }
}
Write-Host ''

# ---------------------------------------------------- 3) 结构问题
$caseConflicts = New-Object System.Collections.Generic.List[string]
$seen = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($k in $stringKeys) {
    if ($seen.ContainsKey($k)) { $caseConflicts.Add(("{0}  <->  {1}" -f $seen[$k], $k)) }
    else { $seen[$k] = $k }
}

$badPatterns = New-Object System.Collections.Generic.List[string]
foreach ($p in $patternList) {
    if (-not $p.find) { continue }
    try { $null = [regex]::new($p.find) } catch { $badPatterns.Add($p.find) }
}

# 译文未翻：值里没有中日韩字符，且原文像英文散文（含虚词），排除纯专有名词
$cjkPattern   = '[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]'
$prosePattern = '\b(the|and|of|to|is|are|for|with|that|this|you|your|if|when|it|all|any|not|can|will|from|into|only)\b'
$untranslated = New-Object System.Collections.Generic.List[string]
foreach ($p in $pack.strings.PSObject.Properties) {
    $v = [string]$p.Value
    if ([string]::IsNullOrWhiteSpace($v)) { $untranslated.Add(("[空值] {0}" -f $p.Name)); continue }
    if ($v -match $cjkPattern) { continue }
    if ($p.Name -notmatch $prosePattern) { continue }
    $untranslated.Add(("{0}  =>  {1}" -f $p.Name, $v))
}

Write-Host '[3] 结构检查' -ForegroundColor Yellow
Write-Host ("    大小写冲突 key        : {0}" -f $caseConflicts.Count)
Write-Host ("    patterns 语法错误     : {0}" -f $badPatterns.Count)
Write-Host ("    译文疑似未翻（全英文）: {0}" -f $untranslated.Count)
foreach ($s in $caseConflicts) { Write-Host ("      ! {0}" -f $s) -ForegroundColor Red }
foreach ($s in $badPatterns)   { Write-Host ("      ! {0}" -f $s) -ForegroundColor Red }
foreach ($s in $untranslated) {
    $t = $s
    if ($t.Length -gt 110) { $t = $t.Substring(0, 110) + '...' }
    Write-Host ("      ? {0}" -f $t) -ForegroundColor DarkYellow
}
Write-Host ''

# ---------------------------------------------------- 报告
$report = [ordered]@{
    generated_at    = (Get-Date).ToString('s')
    script_path     = $ScriptPath
    pack_path       = $PackPath
    diff_from       = $DiffFrom
    baseline_script = $BaselineScript
    script_lines    = $lineCount
    counts          = [ordered]@{
        strings        = $stringKeys.Count
        phrases        = $phraseList.Count
        patterns       = $patternList.Count
        stale_strings  = $staleStrings.Count
        stitched_strings = $stitchedStrings.Count
        stale_phrases  = $stalePhrases.Count
        new_candidates = $newCandidates.Count
        old_candidates = $oldCandidates.Count
        proper_nouns   = $properNouns.Count
        case_conflicts = $caseConflicts.Count
        bad_patterns   = $badPatterns.Count
        untranslated   = $untranslated.Count
    }
    stale_strings   = $staleStrings.ToArray()
    stitched_strings = $stitchedStrings.ToArray()
    stale_phrases   = $stalePhrases.ToArray()
    new_candidates  = @($newCandidates | Sort-Object)
    old_candidates  = @($oldCandidates | Sort-Object)
    proper_nouns    = @($properNouns | Sort-Object)
    case_conflicts  = $caseConflicts.ToArray()
    bad_patterns    = $badPatterns.ToArray()
    untranslated    = $untranslated.ToArray()
    note            = 'patterns 匹配的是运行时拼接的文本，静态只能验证正则语法，命中率需启动程序目视确认。'
}

try {
    [System.IO.File]::WriteAllText($OutFile, ($report | ConvertTo-Json -Depth 6), $utf8)
    Write-Host ("报告已写入: {0}" -f $OutFile) -ForegroundColor Green
} catch {
    Write-Warning ("报告写入失败: {0}" -f $_.Exception.Message)
}

if ($FailOnStale -and ($staleStrings.Count -gt 0 -or $stalePhrases.Count -gt 0)) {
    Write-Host '存在失效 key，按 -FailOnStale 以退出码 1 结束。' -ForegroundColor Red
    exit 1
}
exit 0

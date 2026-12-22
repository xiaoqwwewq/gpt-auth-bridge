param(
    [switch]$NoStart,
    [switch]$SkipPlaywright
)

$ErrorActionPreference = 'Stop'
try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $OutputEncoding = [Console]::OutputEncoding
} catch {
}

$projectRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
Set-Location -LiteralPath $projectRoot

function Write-Step([string]$message) {
    Write-Host ''
    Write-Host "== $message ==" -ForegroundColor Cyan
}

function Write-WarningLine([string]$message) {
    Write-Host "警告：$message" -ForegroundColor Yellow
}

function Stop-Install([string]$message) {
    Write-Host "错误：$message" -ForegroundColor Red
    exit 1
}

function Invoke-PythonVersionProbe([string]$file, [string[]]$arguments) {
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $file @arguments 2>$null
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousPreference
    }
    if ($exitCode -eq 0 -and $output) {
        return ($output | Select-Object -Last 1).ToString().Trim()
    }
    return $null
}

function Find-BasePython {
    $py = Get-Command py.exe -ErrorAction SilentlyContinue
    if ($py) {
        foreach ($version in @('3.13', '3.12', '3.11', '3.10', '3')) {
            $value = Invoke-PythonVersionProbe -file $py.Source -arguments @("-$version", '-c', "import sys; print('%d.%d.%d' % sys.version_info[:3])")
            if ($value) {
                return [pscustomobject]@{ File = $py.Source; Args = @("-$version"); Version = $value }
            }
        }
    }
    foreach ($name in @('python.exe', 'python3.exe')) {
        $command = Get-Command $name -ErrorAction SilentlyContinue
        if (-not $command) { continue }
        $value = Invoke-PythonVersionProbe -file $command.Source -arguments @('-c', "import sys; print('%d.%d.%d' % sys.version_info[:3])")
        if ($value) {
            return [pscustomobject]@{ File = $command.Source; Args = @(); Version = $value }
        }
    }
    return $null
}

Write-Step '检查项目目录'
if (-not (Test-Path -LiteralPath (Join-Path $projectRoot 'package.json'))) {
    Stop-Install "未找到 package.json，请在 gpt-auth-bridge 根目录运行 install.bat。"
}
if (-not (Test-Path -LiteralPath (Join-Path $projectRoot 'requirements.txt'))) {
    Stop-Install "未找到 requirements.txt，项目文件不完整。"
}

Write-Step '检查 Node.js'
$nodeCommand = Get-Command node.exe -ErrorAction SilentlyContinue
if (-not $nodeCommand) { $nodeCommand = Get-Command node -ErrorAction SilentlyContinue }
if (-not $nodeCommand) {
    Stop-Install '未找到 Node.js。请先安装 Node.js 22.19.0 或更高版本（https://nodejs.org/），然后重新运行 install.bat。'
}
$nodePath = $nodeCommand.Source
if (-not $nodePath) { $nodePath = $nodeCommand.Path }
$nodeVersionText = (& $nodePath -v 2>$null)
if ($LASTEXITCODE -ne 0 -or -not $nodeVersionText) {
    Stop-Install '无法执行 node.exe，请重新安装 Node.js。'
}
$nodeVersion = $null
try {
    $nodeVersion = [version](($nodeVersionText -join '').Trim().TrimStart('v'))
} catch {
}
if (-not $nodeVersion -or $nodeVersion -lt [version]'22.19.0') {
    Stop-Install "Node.js 版本过低（当前 $nodeVersionText），需要 22.19.0 或更高版本。"
}
Write-Host "Node.js $nodeVersionText"
$npmCommand = Get-Command npm.cmd -ErrorAction SilentlyContinue
if (-not $npmCommand) { $npmCommand = Get-Command npm.ps1 -ErrorAction SilentlyContinue }
if (-not $npmCommand) {
    Stop-Install '未找到 npm，请重新安装 Node.js。'
}

Write-Step '安装 Node 依赖（npm ci）'
& $npmCommand.Source ci --no-audit --no-fund
if ($LASTEXITCODE -ne 0) {
    Stop-Install 'npm ci 失败。请检查网络/代理后重试。'
}

Write-Step '检查 Python'
$basePython = Find-BasePython
if (-not $basePython) {
    Stop-Install '未找到可用的 Python。请安装 Python 3.13（或 3.10-3.13）并勾选 Add Python to PATH，然后重新运行 install.bat。'
}
$pythonParts = $basePython.Version.Split('.')
$pythonMajor = [int]$pythonParts[0]
$pythonMinor = [int]$pythonParts[1]
if ($pythonMajor -lt 3 -or ($pythonMajor -eq 3 -and $pythonMinor -lt 10)) {
    Stop-Install "Python 版本过低（当前 $($basePython.Version)），需要 Python 3.10 或更高版本。"
}
Write-Host "Python $($basePython.Version)"

$venvDir = Join-Path $projectRoot '.venv'
$venvPython = Join-Path $venvDir 'Scripts\python.exe'
if (Test-Path -LiteralPath $venvDir) {
    Write-Step '清理旧 .venv'
    Write-Host '复制目录后旧虚拟环境的路径可能已经失效，将重建 .venv。'
    try {
        Remove-Item -LiteralPath $venvDir -Recurse -Force -ErrorAction Stop
    } catch {
        Stop-Install '无法删除旧 .venv。可能桥服务仍在运行，请先运行原目录的 stop.bat 后重试。'
    }
}

Write-Step '创建 Python 虚拟环境'
$venvArgs = @($basePython.Args) + @('-m', 'venv', $venvDir)
& $basePython.File @venvArgs
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $venvPython)) {
    Stop-Install '创建 .venv 失败。请确认 Python 安装完整，且目录可写。'
}

Write-Step '安装 Python 依赖'
& $venvPython -m pip install --disable-pip-version-check -r (Join-Path $projectRoot 'requirements.txt')
if ($LASTEXITCODE -ne 0) {
    Stop-Install 'Python 依赖安装失败。请检查网络/代理后重试。'
}

if (-not $SkipPlaywright) {
    Write-Step '安装 Playwright Chromium'
    Write-Host '首次下载可能需要几分钟。'
    & $venvPython -m playwright install chromium
    if ($LASTEXITCODE -ne 0) {
        Stop-Install 'Playwright Chromium 安装失败。请检查网络后重试。'
    }
} else {
    Write-WarningLine '已跳过 Playwright Chromium 安装；若本机没有 Chrome，协议登录将无法使用。'
}

Write-Step '验证运行依赖'
& $venvPython (Join-Path $projectRoot 'login-service\scripts\check_runtime.py')
if ($LASTEXITCODE -ne 0) {
    Stop-Install '运行依赖自检失败。请检查 Chrome / Playwright Chromium 安装，然后重试。'
}

$envFile = Join-Path $projectRoot '.env'
if (-not (Test-Path -LiteralPath $envFile)) {
    $exampleFile = Join-Path $projectRoot 'config.example.env'
    if (Test-Path -LiteralPath $exampleFile) {
        Copy-Item -LiteralPath $exampleFile -Destination $envFile
        Write-Host '已根据 config.example.env 创建 .env。'
    } else {
        Write-WarningLine '未找到 config.example.env，请手动创建 .env。'
    }
} else {
    Write-Host '保留现有 .env。'
}
Write-WarningLine '请检查 .env 里的 OPENAI_PROXY_URL、PORT、TASK_CONCURRENCY。复制到新目录或新电脑后，旧代理地址可能不可用。'

if ($NoStart) {
    Write-Host ''
    Write-Host '安装完成。双击 start.bat 即可启动；也可运行 install.bat 自动安装并启动。' -ForegroundColor Green
    exit 0
}

Write-Step '启动 gpt-auth-bridge'
& (Join-Path $projectRoot 'start.bat') -NoPause
if ($LASTEXITCODE -ne 0) {
    Stop-Install '服务启动失败。若 4173 端口被旧项目占用，请先关闭旧项目，或修改新目录 .env 的 PORT 后重试。'
}
Write-Host ''
Write-Host '安装并启动完成。' -ForegroundColor Green
exit 0

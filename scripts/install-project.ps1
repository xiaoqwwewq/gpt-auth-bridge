param(
    [switch]$NoStart,
    [switch]$SkipPlaywright
)

$ErrorActionPreference = 'Stop'
try {
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
} catch {
}
try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $OutputEncoding = [Console]::OutputEncoding
} catch {
}

$projectRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
Set-Location -LiteralPath $projectRoot

$offlineDir = Join-Path $projectRoot 'offline-deps'
$wheelsDir = Join-Path $offlineDir 'wheels'
$offlineNodeModulesDir = Join-Path $offlineDir 'node_modules'
$offlineNpmCacheDir = Join-Path $offlineDir 'npm-cache'

$nodeZipName = 'node-v24.14.1-win-x64.zip'
$nodeZipUrl = 'https://nodejs.org/dist/v24.14.1/node-v24.14.1-win-x64.zip'
$pythonInstallerName = 'python-3.13.1-amd64.exe'
$pythonInstallerUrl = 'https://www.python.org/ftp/python/3.13.1/python-3.13.1-amd64.exe'
$chromiumZipName = 'chromium-1254.zip'
$chromiumZipUrl = 'https://cdn.playwright.dev/builds/cft/158.0.8127.18/win64/chrome-win64.zip'
$chromiumRevision = 'chromium-1254'
$nodeMinimumVersion = [version]'22.19.0'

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

function Initialize-OfflineDirectory {
    New-Item -ItemType Directory -Path $offlineDir -Force | Out-Null
    New-Item -ItemType Directory -Path $wheelsDir -Force | Out-Null
}

function Download-File([string]$url, [string]$target, [string]$label) {
    $parent = Split-Path -Parent $target
    if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $partial = "$target.part"
    Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
    Write-Host "未找到本地 $label，联网下载：$url"
    $previousProgress = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $url -OutFile $partial -UseBasicParsing
        if (-not (Test-Path -LiteralPath $partial) -or (Get-Item -LiteralPath $partial).Length -le 0) {
            throw '下载结果为空'
        }
        Move-Item -LiteralPath $partial -Destination $target -Force
        return (Test-Path -LiteralPath $target)
    } catch {
        Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
        Write-WarningLine "下载 $label 失败：$($_.Exception.Message)"
        return $false
    } finally {
        $ProgressPreference = $previousProgress
    }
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

function Find-SystemPython {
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

function Test-PythonVersionSupported([string]$version) {
    try {
        $parts = $version.Split('.')
        $major = [int]$parts[0]
        $minor = [int]$parts[1]
    } catch {
        return $false
    }
    return ($major -gt 3) -or ($major -eq 3 -and $minor -ge 10)
}

function Install-PythonRuntime {
    $installerPath = Join-Path $offlineDir $pythonInstallerName
    $downloaded = $false
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        if (-not (Test-Path -LiteralPath $installerPath)) {
            if (-not (Download-File -url $pythonInstallerUrl -target $installerPath -label 'Python 安装程序')) {
                continue
            }
            $downloaded = $attempt -gt 1
        } else {
            Write-Host "使用本地 Python 安装程序：$installerPath"
        }
        Write-Host '正在静默安装 Python 3.13（当前用户，不修改 PATH）...'
        $installArgs = @(
            '/quiet',
            'InstallAllUsers=0',
            'Include_launcher=0',
            'Include_pip=1',
            'Include_test=0',
            'Include_doc=0',
            'PrependPath=0',
            'Shortcuts=0'
        )
        $process = Start-Process -FilePath $installerPath -ArgumentList $installArgs -Wait -PassThru
        if ($process.ExitCode -eq 0 -or $process.ExitCode -eq 3010) {
            $candidates = @(
                (Join-Path $env:LOCALAPPDATA 'Programs\Python\Python313\python.exe'),
                (Join-Path $env:LOCALAPPDATA 'Programs\Python\Python313-32\python.exe')
            )
            foreach ($candidate in $candidates) {
                if (-not (Test-Path -LiteralPath $candidate)) { continue }
                $value = Invoke-PythonVersionProbe -file $candidate -arguments @('-c', "import sys; print('%d.%d.%d' % sys.version_info[:3])")
                if ($value -and (Test-PythonVersionSupported $value)) {
                    return [pscustomobject]@{ File = $candidate; Args = @(); Version = $value }
                }
            }
            $pythonDir = Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'Programs\Python') -Directory -Filter 'Python313*' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($pythonDir) {
                $candidate = Join-Path $pythonDir.FullName 'python.exe'
                if (Test-Path -LiteralPath $candidate) {
                    $value = Invoke-PythonVersionProbe -file $candidate -arguments @('-c', "import sys; print('%d.%d.%d' % sys.version_info[:3])")
                    if ($value -and (Test-PythonVersionSupported $value)) {
                        return [pscustomobject]@{ File = $candidate; Args = @(); Version = $value }
                    }
                }
            }
            Write-WarningLine 'Python 安装程序返回成功，但未找到 Python 3.13 的 python.exe。'
        } else {
            Write-WarningLine "Python 安装程序退出码：$($process.ExitCode)"
        }
        if (-not $downloaded -and (Test-Path -LiteralPath $installerPath)) {
            Write-WarningLine '本地 Python 安装程序未成功，将联网重新下载后再试。'
            Remove-Item -LiteralPath $installerPath -Force -ErrorAction SilentlyContinue
        }
    }
    return $null
}

function Get-NodeInfo([string]$file) {
    if (-not $file -or -not (Test-Path -LiteralPath $file)) { return $null }
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = & $file -v 2>$null
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousPreference
    }
    if ($exitCode -ne 0 -or -not $raw) { return $null }
    $text = ($raw | Select-Object -Last 1).ToString().Trim()
    try {
        $parsed = [version]($text.TrimStart('v'))
    } catch {
        return $null
    }
    return [pscustomobject]@{ File = $file; Version = $text; Parsed = $parsed }
}

function Expand-NodeRuntime([string]$zipPath) {
    if (-not (Test-Path -LiteralPath $zipPath)) { return $null }
    $target = Join-Path $offlineDir 'runtime\node'
    try {
        if (Test-Path -LiteralPath $target) {
            Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction Stop
        }
        New-Item -ItemType Directory -Path $target -Force | Out-Null
        Write-Host "解压本地 Node 运行时：$zipPath"
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $target)
        $nodeExe = Get-ChildItem -LiteralPath $target -Recurse -Filter 'node.exe' -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $nodeExe) {
            throw '压缩包内没有 node.exe'
        }
        $info = Get-NodeInfo $nodeExe.FullName
        if (-not $info -or $info.Parsed -lt $nodeMinimumVersion) {
            throw '压缩包内的 Node.js 版本不满足 22.19.0+'
        }
        return $info
    } catch {
        Write-WarningLine "解压 Node 运行时失败：$($_.Exception.Message)"
        return $null
    }
}

function Test-NodeModules([string]$root) {
    $nodeModules = Join-Path $root 'node_modules'
    foreach ($name in @('express', 'fetch-cookie', 'markdown-it', 'proxy-chain', 'tough-cookie', 'undici')) {
        if (-not (Test-Path -LiteralPath (Join-Path $nodeModules "$name\package.json"))) { return $false }
    }
    $installedLock = Join-Path $nodeModules '.package-lock.json'
    $declaredLock = Join-Path $root 'package-lock.json'
    if (-not (Test-Path -LiteralPath $installedLock)) { return $false }
    if ((Test-Path -LiteralPath $declaredLock) -and ((Get-Item -LiteralPath $declaredLock).LastWriteTimeUtc -gt (Get-Item -LiteralPath $installedLock).LastWriteTimeUtc.AddSeconds(5))) {
        return $false
    }
    return $true
}

function Install-NodeModules([string]$nodePath, [string]$npmPath) {
    if (Test-NodeModules $projectRoot) {
        Write-Host '复用项目现有的 node_modules（已存在且完整）。'
        return
    }

    $projectNodeModules = Join-Path $projectRoot 'node_modules'
    if (Test-Path -LiteralPath $offlineNodeModulesDir) {
        Write-Host '发现 offline-deps\node_modules，优先复制离线 Node 依赖。'
        try {
            if (Test-Path -LiteralPath $projectNodeModules) {
                Remove-Item -LiteralPath $projectNodeModules -Recurse -Force -ErrorAction Stop
            }
            Copy-Item -LiteralPath $offlineNodeModulesDir -Destination $projectNodeModules -Recurse -Force
            if (Test-NodeModules $projectRoot) {
                Write-Host '离线 node_modules 校验通过。'
                return
            }
            Write-WarningLine '离线 node_modules 校验失败，将尝试其他方式。'
        } catch {
            Write-WarningLine "复制离线 node_modules 失败：$($_.Exception.Message)"
        }
    }

    if (Test-Path -LiteralPath $offlineNpmCacheDir) {
        Write-Host '发现 offline-deps\npm-cache，尝试离线 npm ci。'
        & $npmPath ci --offline --cache $offlineNpmCacheDir --no-audit --no-fund
        if ($LASTEXITCODE -eq 0 -and (Test-NodeModules $projectRoot)) {
            Write-Host '离线 npm 安装成功。'
            return
        }
        Write-WarningLine '离线 npm 安装失败，继续尝试联网 npm ci。'
    }

    Write-Host '未找到可用的本地 Node 依赖，联网执行 npm ci...'
    & $npmPath ci --no-audit --no-fund
    if ($LASTEXITCODE -ne 0) {
        Stop-Install 'npm ci 失败。请检查网络，或在 offline-deps\node_modules 放入完整的 node_modules 后重试。'
    }
    if (-not (Test-NodeModules $projectRoot)) {
        Write-WarningLine 'npm ci 已执行，但 node_modules 校验未通过；将继续尝试运行。'
    }
}

function Test-SystemChrome {
    $candidates = @(
        $env:PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH,
        $env:CHROME_PATH,
        (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Google\Chrome\Application\chrome.exe'),
        (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe')
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath ([Environment]::ExpandEnvironmentVariables($candidate)))) {
            return $true
        }
    }
    try {
        $found = & where.exe chrome 2>$null
        if ($LASTEXITCODE -eq 0 -and $found) {
            foreach ($line in $found) {
                $text = [string]$line
                if ($text.ToLowerInvariant().EndsWith('chrome.exe') -and (Test-Path -LiteralPath $text)) {
                    return $true
                }
            }
        }
    } catch {
    }
    return $false
}

function Get-PlaywrightChromiumDirectory {
    $base = $env:PLAYWRIGHT_BROWSERS_PATH
    if (-not $base) {
        $base = Join-Path $env:LOCALAPPDATA 'ms-playwright'
    }
    return (Join-Path $base $chromiumRevision)
}

function Expand-ChromiumArchive([string]$zipPath) {
    if (-not (Test-Path -LiteralPath $zipPath)) { return $false }
    $chromiumDir = Get-PlaywrightChromiumDirectory
    $chromeExe = Join-Path $chromiumDir 'chrome-win64\chrome.exe'
    try {
        if (Test-Path -LiteralPath $chromiumDir) {
            Remove-Item -LiteralPath $chromiumDir -Recurse -Force -ErrorAction Stop
        }
        New-Item -ItemType Directory -Path $chromiumDir -Force | Out-Null
        Write-Host "解压本地 Chromium：$zipPath"
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $chromiumDir)
        if (-not (Test-Path -LiteralPath $chromeExe)) {
            throw '压缩包内未找到 chrome-win64\chrome.exe'
        }
        New-Item -ItemType File -Path (Join-Path $chromiumDir 'INSTALLATION_COMPLETE') -Force | Out-Null
        New-Item -ItemType File -Path (Join-Path $chromiumDir 'DEPENDENCIES_VALIDATED') -Force | Out-Null
        return $true
    } catch {
        Write-WarningLine "解压 Chromium 失败：$($_.Exception.Message)"
        return $false
    }
}

Write-Step '检查项目目录'
if (-not (Test-Path -LiteralPath (Join-Path $projectRoot 'package.json'))) {
    Stop-Install '未找到 package.json，请在 gpt-auth-bridge 根目录运行 install.bat。'
}
if (-not (Test-Path -LiteralPath (Join-Path $projectRoot 'requirements.txt'))) {
    Stop-Install '未找到 requirements.txt，项目文件不完整。'
}
Initialize-OfflineDirectory

Write-Step '检查 Node.js'
$nodeInfo = $null
$systemNode = Get-Command node.exe -ErrorAction SilentlyContinue
if ($systemNode) {
    $candidate = Get-NodeInfo $systemNode.Source
    if ($candidate -and $candidate.Parsed -ge $nodeMinimumVersion) {
        $nodeInfo = $candidate
        Write-Host "使用系统 Node.js $($candidate.Version)"
    } elseif ($candidate) {
        Write-WarningLine "系统 Node.js 版本过低（$($candidate.Version)），尝试使用 offline-deps 中的 Node 运行时。"
    }
}

if (-not $nodeInfo) {
    $existingNode = Join-Path $offlineDir 'runtime\node'
    if (Test-Path -LiteralPath $existingNode) {
        $extracted = Get-ChildItem -LiteralPath $existingNode -Recurse -Filter 'node.exe' -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($extracted) {
            $candidate = Get-NodeInfo $extracted.FullName
            if ($candidate -and $candidate.Parsed -ge $nodeMinimumVersion) { $nodeInfo = $candidate }
        }
    }
}

if (-not $nodeInfo) {
    $nodeZipPath = Join-Path $offlineDir $nodeZipName
    if (Test-Path -LiteralPath $nodeZipPath) {
        Write-Host "发现本地 Node 运行时压缩包：$nodeZipPath"
        $nodeInfo = Expand-NodeRuntime $nodeZipPath
        if (-not $nodeInfo) {
            Write-WarningLine '本地 Node 压缩包不可用，将联网重新下载。'
            Remove-Item -LiteralPath $nodeZipPath -Force -ErrorAction SilentlyContinue
        }
    }
}

if (-not $nodeInfo) {
    $nodeZipPath = Join-Path $offlineDir $nodeZipName
    if (Download-File -url $nodeZipUrl -target $nodeZipPath -label 'Node.js 运行时') {
        $nodeInfo = Expand-NodeRuntime $nodeZipPath
    }
}

if (-not $nodeInfo) {
    Stop-Install '未找到可用的 Node.js 22.19.0+，离线下载与联网下载均失败。请检查网络或手动放置 offline-deps\node-v24.14.1-win-x64.zip。'
}
$nodePath = $nodeInfo.File
$nodeDir = Split-Path -Parent $nodePath
$env:PATH = "$nodeDir;$env:PATH"
$npmPath = Join-Path $nodeDir 'npm.cmd'
if (-not (Test-Path -LiteralPath $npmPath)) {
    $npmCommand = Get-Command npm.cmd -ErrorAction SilentlyContinue
    if (-not $npmCommand) { Stop-Install '未找到 npm.cmd。' }
    $npmPath = $npmCommand.Source
}
Write-Host "Node.js $($nodeInfo.Version)"

Write-Step '安装 Node 依赖'
Install-NodeModules -nodePath $nodePath -npmPath $npmPath

Write-Step '检查 Python'
$basePython = Find-SystemPython
if (-not $basePython -or -not (Test-PythonVersionSupported $basePython.Version)) {
    Write-Host '未找到可用的系统 Python，使用离线 Python 安装程序或联网下载。'
    $basePython = Install-PythonRuntime
}
if (-not $basePython -or -not (Test-PythonVersionSupported $basePython.Version)) {
    Stop-Install '未找到可用的 Python 3.10+。请安装 Python，或在 offline-deps 放入 python-3.13.1-amd64.exe 后重试。'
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
$offlineWheelFiles = @()
foreach ($directory in @($wheelsDir, $offlineDir)) {
    if (Test-Path -LiteralPath $directory) {
        $offlineWheelFiles += @(Get-ChildItem -LiteralPath $directory -Filter '*.whl' -File -ErrorAction SilentlyContinue)
    }
}
$pythonDependenciesReady = $false
if ($offlineWheelFiles.Count -gt 0) {
    Write-Host "发现 $($offlineWheelFiles.Count) 个离线 wheel，优先离线安装。"
    & $venvPython -m pip install --disable-pip-version-check --no-index --find-links $wheelsDir --find-links $offlineDir -r (Join-Path $projectRoot 'requirements.txt')
    if ($LASTEXITCODE -eq 0) {
        & $venvPython -c "import curl_cffi, playwright"
        if ($LASTEXITCODE -eq 0) {
            $pythonDependenciesReady = $true
            Write-Host '离线 Python 依赖安装成功。'
        }
    }
    if (-not $pythonDependenciesReady) {
        Write-WarningLine '离线 wheel 安装失败（可能 wheel 与当前 Python 版本不匹配），将联网安装。'
    }
}
if (-not $pythonDependenciesReady) {
    & $venvPython -m pip install --disable-pip-version-check -r (Join-Path $projectRoot 'requirements.txt')
    if ($LASTEXITCODE -ne 0) {
        Stop-Install 'Python 依赖安装失败。请检查网络，或在 offline-deps\wheels 放入与当前 Python 匹配的 wheel 后重试。'
    }
    & $venvPython -c "import curl_cffi, playwright"
    if ($LASTEXITCODE -ne 0) {
        Stop-Install 'Python 依赖安装后无法导入 curl_cffi/playwright。'
    }
}

if (-not $SkipPlaywright) {
    Write-Step '检查 Playwright Chromium'
    $chromiumDir = Get-PlaywrightChromiumDirectory
    $chromiumExe = Join-Path $chromiumDir 'chrome-win64\chrome.exe'
    $browserReady = Test-Path -LiteralPath $chromiumExe

    if (-not $browserReady) {
        $chromiumZipPath = Join-Path $offlineDir $chromiumZipName
        if (Test-Path -LiteralPath $chromiumZipPath) {
            $browserReady = Expand-ChromiumArchive $chromiumZipPath
            if (-not $browserReady) {
                Write-WarningLine '本地 Chromium 压缩包不可用，将尝试联网下载。'
                Remove-Item -LiteralPath $chromiumZipPath -Force -ErrorAction SilentlyContinue
            }
        }
    }

    if (-not $browserReady) {
        if (Test-SystemChrome) {
            Write-Host '检测到系统 Chrome/Chromium，跳过 Playwright Chromium 下载。'
            $browserReady = $true
        } else {
            Write-Host '本地没有可用 Chromium，联网下载 Playwright Chromium 压缩包。'
            $chromiumZipPath = Join-Path $offlineDir $chromiumZipName
            if (Download-File -url $chromiumZipUrl -target $chromiumZipPath -label 'Playwright Chromium') {
                $browserReady = Expand-ChromiumArchive $chromiumZipPath
            }
            if (-not $browserReady) {
                Write-WarningLine '压缩包方案失败，尝试 playwright install chromium。'
                & $venvPython -m playwright install chromium
                if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $chromiumExe)) {
                    $browserReady = $true
                }
            }
        }
    }

    if (-not $browserReady) {
        Stop-Install '未找到可用的 Chromium/Chrome。请安装 Google Chrome，或在 offline-deps 放入 chromium-1254.zip 后重试。'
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

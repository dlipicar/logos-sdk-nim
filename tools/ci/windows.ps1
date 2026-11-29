# The Windows leg's steps for logos-sdk-nim (A6, G334). Runs under Windows PowerShell 5.1 and
# PowerShell 7 alike (`shell: pwsh`).
#
#   windows.ps1 toolchain [-ToolDir D]   pinned Nim and MinGW-w64 into D, hashes checked, on PATH
#   windows.ps1 setup                    Nimble's package list, then `nimble --useSystemNim setup -l`
#   windows.ps1 test                     `nimble --useSystemNim test`, sharded by LCN_SHARD

param(
  [Parameter(Mandatory = $true, Position = 0)]
  [ValidateSet('toolchain', 'setup', 'test')]
  [string]$Step,
  [string]$ToolDir = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$NimVersion = '2.2.14'
$Archives = @(
  @{
    Name = "nim-$NimVersion`_x64.zip"
    Url = "https://nim-lang.org/download/nim-$NimVersion`_x64.zip"
    Sha256 = '204f1272946acd3786a5abb4b91fc2f3e27355e8b148c4ea1ad05ac0cb5627c8'
    Dir = "nim-$NimVersion"
    Bin = "nim-$NimVersion\bin"
  },
  @{
    Name = 'mingw64.7z'
    Url = 'https://nim-lang.org/download/mingw64.7z'
    Sha256 = '04a535d1e0880364ca9609713744f1a9a36835c4ced834cf435c4dc4eca2159a'
    Dir = 'mingw64'
    Bin = 'mingw64\bin'
  }
)

$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if ($ToolDir -eq '') {
  if ($env:RUNNER_TEMP) { $ToolDir = Join-Path $env:RUNNER_TEMP 'lcn-toolchain' }
  else { $ToolDir = Join-Path $Repo 'build\toolchain' }
}
$ToolDir = [IO.Path]::GetFullPath($ToolDir)

$GitConfig = [ordered]@{
  GIT_CONFIG_COUNT = '2'
  GIT_CONFIG_KEY_0 = 'core.autocrlf'; GIT_CONFIG_VALUE_0 = 'false'
  GIT_CONFIG_KEY_1 = 'core.eol'; GIT_CONFIG_VALUE_1 = 'lf'
}

function Invoke-Native([string]$What, [scriptblock]$Block) {
  & $Block
  if ($LASTEXITCODE -ne 0) { throw "$What failed with exit code $LASTEXITCODE" }
}

function Test-Sha256([string]$Path, [string]$Want) {
  (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant() -eq $Want
}

function Expand-Into([string]$Archive, [string]$Dest) {
  $sevenZip = Get-Command 7z.exe -ErrorAction SilentlyContinue
  if (-not $sevenZip -and (Test-Path 'C:\Program Files\7-Zip\7z.exe')) {
    $sevenZip = Get-Command 'C:\Program Files\7-Zip\7z.exe'
  }
  if ($sevenZip) {
    Invoke-Native "7z x $Archive" { & $sevenZip.Source x -y -bso0 -bsp0 "-o$Dest" $Archive }
  } else {
    Invoke-Native "tar -xf $Archive" { & "$env:SystemRoot\System32\tar.exe" -xf $Archive -C $Dest }
  }
}

function Use-Toolchain {
  foreach ($a in $Archives) {
    $bin = Join-Path $ToolDir $a.Bin
    if (-not (Test-Path $bin)) { throw "$bin is missing: run the toolchain step first" }
    if (-not (($env:PATH -split ';') -contains $bin)) { $env:PATH = "$bin;$env:PATH" }
  }
}

function Step-Toolchain {
  $store = Join-Path $ToolDir 'archives'
  New-Item -ItemType Directory -Force $store | Out-Null
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  foreach ($a in $Archives) {
    $file = Join-Path $store $a.Name
    if ((Test-Path $file) -and -not (Test-Sha256 $file $a.Sha256)) {
      Write-Host "$($a.Name): cached copy does not match its SHA-256; fetching again"
      Remove-Item -Force $file
    }
    if (-not (Test-Path $file)) {
      Write-Host "$($a.Name): downloading $($a.Url)"
      Invoke-WebRequest -UseBasicParsing -Uri $a.Url -OutFile $file
      if (-not (Test-Sha256 $file $a.Sha256)) {
        Remove-Item -Force $file
        throw "$($a.Name): SHA-256 does not match $($a.Sha256)"
      }
    }
    Write-Host "$($a.Name): SHA-256 $($a.Sha256) ok"
    $dir = Join-Path $ToolDir $a.Dir
    if (Test-Path $dir) { Remove-Item -Recurse -Force $dir }
    Expand-Into $file $ToolDir
    if (-not (Test-Path (Join-Path $ToolDir $a.Bin))) { throw "$($a.Name) has no $($a.Bin)" }
  }
  Use-Toolchain
  if ($env:GITHUB_PATH) {
    for ($i = $Archives.Count - 1; $i -ge 0; $i--) {
      Add-Content -LiteralPath $env:GITHUB_PATH -Value (Join-Path $ToolDir $Archives[$i].Bin) -Encoding ascii
    }
  }
  Show-Toolchain
}

function Show-Toolchain {
  Invoke-Native 'nim -v' { nim -v }
  Invoke-Native 'nimble -v' { nimble -v }
  Invoke-Native 'gcc --version' { gcc --version }
  $gcc = (Get-Command gcc.exe).Source
  $want = Join-Path $ToolDir 'mingw64\bin\gcc.exe'
  if ($gcc -ne $want) { throw "gcc on PATH is $gcc, not $want" }
}

function Assert-NimPin {
  $have = (& nim --version | Select-Object -First 1)
  if ($have -notmatch "^Nim Compiler Version $([regex]::Escape($NimVersion)) ") {
    throw "the Nim on PATH is '$have', not $NimVersion"
  }
  Write-Host "Nim on PATH matches ${NimVersion}: $have"
}

function Step-Setup {
  Use-Toolchain
  Set-Location $Repo
  Assert-NimPin
  New-Item -ItemType Directory -Force (Join-Path $Repo 'nimbledeps') | Out-Null
  $list = Join-Path $Repo 'nimbledeps\packages_official.json'
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  Invoke-WebRequest -UseBasicParsing -OutFile $list `
    -Uri 'https://raw.githubusercontent.com/nim-lang/packages/master/packages.json'
  Invoke-Native 'nimble setup -l' { nimble --useSystemNim -y setup -l }
  Get-Content (Join-Path $Repo 'nimble.paths')
  Invoke-Native 'check_installs' { nim r --hints:off tools/check_installs.nim }
}

function Step-Test {
  Use-Toolchain
  Set-Location $Repo
  Write-Host "LCN_SHARD=$env:LCN_SHARD"
  Assert-NimPin
  Invoke-Native 'nimble test' { nimble --useSystemNim test }
}

$savedGitConfig = @{}
foreach ($name in $GitConfig.Keys) {
  $savedGitConfig[$name] = [Environment]::GetEnvironmentVariable($name)
  Set-Item "Env:$name" $GitConfig[$name]
}
try {
  switch ($Step) {
    'toolchain' { Step-Toolchain }
    'setup' { Step-Setup }
    'test' { Step-Test }
  }
} finally {
  foreach ($name in $GitConfig.Keys) {
    if ($null -eq $savedGitConfig[$name]) { Remove-Item -ErrorAction SilentlyContinue "Env:$name" }
    else { Set-Item "Env:$name" $savedGitConfig[$name] }
  }
}

param(
  [ValidateSet('windows','linux','darwin')][string]$DesktopOS = 'windows',
  [string]$AndroidNdk = $env:ANDROID_NDK_HOME,
  [switch]$SkipAndroid
)
$ErrorActionPreference = 'Stop'
$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$env:GOTOOLCHAIN = 'go1.27.5'
$env:GOMAXPROCS = '2'
$env:Path = 'C:\Program Files\Go\bin;' + $env:Path
Push-Location $PSScriptRoot
try {
  go mod download
  if ($LASTEXITCODE -ne 0) { throw 'Go module download failed.' }
  go test -p 1 ./...
  if ($LASTEXITCODE -ne 0) { throw 'Tailcat Go tests failed.' }
  $desktopOut = Join-Path $Root 'data\bin\tailcat-sidecar'
  if ($DesktopOS -eq 'windows') { $desktopOut += '.exe' }
  New-Item -ItemType Directory -Force (Split-Path $desktopOut) | Out-Null
  $env:GOOS = $DesktopOS
  $env:GOARCH = if ($DesktopOS -eq 'darwin') { 'arm64' } elseif ($DesktopOS -eq 'linux') { 'amd64' } else { 'amd64' }
  $env:CGO_ENABLED = '0'
  go build -p 1 -trimpath -ldflags='-s -w' -o $desktopOut ./cmd/tailcat-sidecar
  if ($LASTEXITCODE -ne 0) { throw "Tailcat desktop build failed for $DesktopOS." }

  if (-not $SkipAndroid) {
    if (-not $AndroidNdk) {
      $candidate = Join-Path $env:LOCALAPPDATA 'Android\Sdk\ndk'
      if (Test-Path $candidate) {
        $AndroidNdk = (Get-ChildItem $candidate -Directory | Sort-Object Name -Descending | Select-Object -First 1).FullName
      }
    }
    if (-not $AndroidNdk -or -not (Test-Path $AndroidNdk)) {
      throw 'Android NDK not found. Set ANDROID_NDK_HOME or pass -AndroidNdk.'
    }
    $toolchain = Join-Path $AndroidNdk 'toolchains\llvm\prebuilt\windows-x86_64\bin'
    foreach ($abi in @(@{arch='arm64'; triplet='aarch64-linux-android'; folder='arm64-v8a'}, @{arch='amd64'; triplet='x86_64-linux-android'; folder='x86_64'})) {
      $env:GOOS = 'android'
      $env:GOARCH = $abi.arch
      $env:CGO_ENABLED = '1'
      $env:CC = Join-Path $toolchain ($abi.triplet + '23-clang.cmd')
      $dest = Join-Path $Root ('mobile_app\android\app\src\main\jniLibs\' + $abi.folder)
      New-Item -ItemType Directory -Force $dest | Out-Null
      go build -p 1 -trimpath -buildmode=c-shared -ldflags='-s -w' -o (Join-Path $dest 'libtailcat_bridge.so') ./mobile
      if ($LASTEXITCODE -ne 0) { throw "Tailcat Android build failed for $($abi.folder)." }
      Remove-Item (Join-Path $dest 'libtailcat_bridge.h') -ErrorAction SilentlyContinue
    }
  }
} finally {
  Remove-Item Env:GOOS,Env:GOARCH,Env:CGO_ENABLED,Env:CC,Env:GOMAXPROCS -ErrorAction SilentlyContinue
  Pop-Location
}

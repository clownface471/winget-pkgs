# Installs, opens, and uninstalls the one manifest that $env:BRANCH adds.
$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
$out = "$env:RUNNER_TEMP\out"; $man = "$env:RUNNER_TEMP\manifest"; $null = mkdir $out, $man
$r = [ordered]@{ branch = $env:BRANCH; os = (Get-CimInstance Win32_OperatingSystem).Caption }
function Save { $r | ConvertTo-Json -Depth 6 | Tee-Object "$out\report.json" }
function Arp {
  foreach ($k in 'HKCU:\Software', 'HKLM:\Software', 'HKLM:\Software\WOW6432Node') {
    Get-ChildItem "$k\Microsoft\Windows\CurrentVersion\Uninstall" -EA SilentlyContinue | ForEach-Object {
      $p = Get-ItemProperty $_.PSPath
      if ($p.DisplayName -and -not $p.SystemComponent) {
        [pscustomobject]@{ hive = $k; ProductCode = $_.PSChildName; DisplayName = $p.DisplayName; Publisher = $p.Publisher; DisplayVersion = $p.DisplayVersion; InstallLocation = $p.InstallLocation; DisplayIcon = $p.DisplayIcon }
      } } }
}
function Links { Get-ChildItem "$env:APPDATA\Microsoft\Windows\Start Menu", "$env:ProgramData\Microsoft\Windows\Start Menu", "$env:USERPROFILE\Desktop", "$env:PUBLIC\Desktop" -Recurse -Filter *.lnk -EA SilentlyContinue | ForEach-Object FullName }
try {
  # Manifest files come from the branch's tip commit.
  $c = Invoke-RestMethod "https://api.github.com/repos/$env:REPO/compare/microsoft:master...$env:BRANCH"
  $r.commit = $c.commits[-1].sha
  foreach ($f in $c.files) {
    if ($f.filename -notlike 'manifests/*') { throw "non-manifest file in branch: $($f.filename)" }
    Invoke-WebRequest "https://raw.githubusercontent.com/$env:REPO/$($r.commit)/$($f.filename)" -OutFile "$man\$(Split-Path $f.filename -Leaf)"
  }
  Get-ChildItem $man | ForEach-Object Name
  $inst = Get-Content (Get-Item "$man\*.installer.yaml") -Raw
  $url = [regex]::Match($inst, 'InstallerUrl: (\S+)').Groups[1].Value
  $sha = [regex]::Match($inst, 'InstallerSha256: (\S+)').Groups[1].Value

  # Schema 1.28 needs a 1.28+ client.
  $v = try { winget --version } catch { '' }
  if (-not $v -or [version]($v -replace '[^\d.]') -lt [version]'1.28') {
    Install-PSResource Microsoft.WinGet.Client -TrustRepository -Quiet
    Import-Module Microsoft.WinGet.Client; Repair-WinGetPackageManager -Latest -Force
    $v = winget --version
  }
  $r.winget = $v
  winget settings --enable LocalManifestFiles | Out-Host
  winget validate --manifest $man --disable-interactivity | Tee-Object -Variable val | Out-Host
  $r.validate = "exit $LASTEXITCODE"

  # Defender scan, in a job-independent order: download, hash, scan.
  $exe = "$env:RUNNER_TEMP\$(Split-Path $url -Leaf)"
  Invoke-WebRequest $url -OutFile $exe
  $r.hashOk = (Get-FileHash $exe).Hash -eq $sha
  try {
    Start-Service WinDefend -EA SilentlyContinue
    $mp = Get-Item "$env:ProgramData\Microsoft\Windows Defender\Platform\*\MpCmdRun.exe", "$env:ProgramFiles\Windows Defender\MpCmdRun.exe" -EA SilentlyContinue | Select-Object -Last 1
    & $mp.FullName -SignatureUpdate | Out-Host
    $d = & $mp.FullName -Scan -ScanType 3 -File $exe -DisableRemediation; $code = $LASTEXITCODE; $d | Out-Host
    $st = Get-MpComputerStatus
    $r.defender = @{ exit = $code; text = ($d -join ' '); signatures = "$($st.AntivirusSignatureVersion) $($st.AntivirusSignatureLastUpdated)"; service = "$((Get-Service WinDefend).Status)" }
  } catch { $r.defender = "not run: $_" }

  $a0 = Arp; $l0 = Links
  $sw = [Diagnostics.Stopwatch]::StartNew()
  winget install --manifest $man --accept-package-agreements --accept-source-agreements --disable-interactivity 2>&1 | Out-File "$out\install.txt"
  $r.install = @{ exit = $LASTEXITCODE; seconds = [int]$sw.Elapsed.TotalSeconds }
  Get-Content "$out\install.txt" | Where-Object { $_ -match '[a-z]{3}' } | Out-Host
  $new = @(Arp | Where-Object { $_.ProductCode -notin $a0.ProductCode }); $r.arp = $new
  $nl = @(Links | Where-Object { $_ -notin $l0 }); $sh = New-Object -ComObject WScript.Shell
  $r.links = @($nl | ForEach-Object { @{ link = $_; target = $sh.CreateShortcut($_).TargetPath } })
  if (-not $new) { throw 'no new entry in the Windows app list' }

  $app = @($r.links.target | Where-Object { $_ -like '*.exe' -and $_ -notmatch 'unins|\\msiexec|\\Installer\\' }) | Select-Object -First 1
  if (-not $app) { $app = @($new | ForEach-Object { ($_.DisplayIcon -replace ',\d+$').Trim('"') } | Where-Object { $_ -like '*.exe' -and $_ -notmatch 'unins' -and (Test-Path $_) }) | Select-Object -First 1 }
  $r.app = $app
  if (-not $app) { throw 'no application executable found' }
  $dir = Split-Path $app
  # The runner has the VC++ runtime already, so a missing dependency would not show as a crash here.
  $bins = Get-ChildItem $dir -Recurse -Include *.exe, *.dll -EA SilentlyContinue
  $r.vcImports = @($bins | Where-Object Length -lt 60MB | ForEach-Object { $t = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($_.FullName)); [regex]::Matches($t, '(?i)\b(vcruntime140(_1)?|msvcp140)\.dll') | ForEach-Object { $_.Value.ToLower() } } | Sort-Object -Unique)
  $r.vcBundled = @($bins.Name | Where-Object { $_ -match '(?i)^(vcruntime140|msvcp140)' } | Sort-Object -Unique)

  $p = Start-Process $app -PassThru; Start-Sleep 30
  $alive = @(Get-Process | Where-Object { $_.Path -and $_.Path.StartsWith($dir, 'OrdinalIgnoreCase') })
  $r.open = @{ startedStillRunning = -not $p.HasExited; exitCode = $(if ($p.HasExited) { $p.ExitCode }); processes = @($alive | ForEach-Object { "$($_.Name) title='$($_.MainWindowTitle)' responding=$($_.Responding)" }) }
  $r.openOk = $alive.Count -gt 0
  try {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $b = [Windows.Forms.SystemInformation]::VirtualScreen; $bmp = [Drawing.Bitmap]::new($b.Width, $b.Height)
    [Drawing.Graphics]::FromImage($bmp).CopyFromScreen($b.Location, [Drawing.Point]::Empty, $b.Size); $bmp.Save("$out\open.png")
  } catch { $r.screenshot = "$_" }
  $r.crashes = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error'; StartTime = (Get-Date).AddMinutes(-3) } -EA SilentlyContinue | ForEach-Object { ($_.Message -split "`n")[0] })
  $alive | Stop-Process -Force -EA SilentlyContinue; Start-Sleep 3

  winget uninstall --manifest $man --silent --accept-source-agreements --disable-interactivity 2>&1 | Out-File "$out\uninstall.txt"
  $r.uninstall = @{ exit = $LASTEXITCODE }
  for ($i = 0; $i -lt 12 -and ($left = @(Arp | Where-Object { $_.ProductCode -in $new.ProductCode })); $i++) { Start-Sleep 5 }
  $r.leftInList = @($left | ForEach-Object DisplayName)
  $r.exeGone = -not (Test-Path $app)
} catch { $r.error = "$_" }
Save
if ($r.error -or $r.install.exit -or -not $r.openOk -or $r.leftInList) { exit 1 }

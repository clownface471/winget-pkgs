# Installs, uses, and uninstalls one portable command-line package, then upgrades from $env:OLD.
$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
$out = "$env:RUNNER_TEMP\out"; $man = "$env:RUNNER_TEMP\manifest"; $work = "$env:RUNNER_TEMP\work"; $null = mkdir $out, $man, $work
$id = $env:BRANCH -replace '-\d[^-]*$'
$arch = if ((Get-CimInstance Win32_Processor | Select-Object -First 1).Architecture -eq 12) { 'arm64' } else { 'x64' }
$r = [ordered]@{ branch = $env:BRANCH; os = (Get-CimInstance Win32_OperatingSystem).Caption; arch = $arch }
function Retry($what) { for ($i = 1; ; $i++) { try { return & $what } catch { if ($i -eq 5) { throw }; Start-Sleep (20 * $i) } } }
function Arp {
  foreach ($k in 'HKCU:\Software', 'HKLM:\Software', 'HKLM:\Software\WOW6432Node') {
    Get-ChildItem "$k\Microsoft\Windows\CurrentVersion\Uninstall" -EA SilentlyContinue | ForEach-Object { Get-ItemProperty $_.PSPath } |
      Where-Object { $_.DisplayName -and $_.PSChildName -like "$id*" } | ForEach-Object { [pscustomobject]@{ code = $_.PSChildName; name = $_.DisplayName; publisher = $_.Publisher; version = $_.DisplayVersion; dir = $_.InstallLocation } }
  }
}
function Shot($name) {
  try {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $b = [Windows.Forms.SystemInformation]::VirtualScreen; $bmp = [Drawing.Bitmap]::new($b.Width, $b.Height)
    [Drawing.Graphics]::FromImage($bmp).CopyFromScreen($b.Location, [Drawing.Point]::Empty, $b.Size); $bmp.Save("$out\$name.png")
  } catch { Write-Host "no screenshot: $_" }
}
# Runs a program with a time limit and returns exit code and output. A blocked program stays blocked.
function Run($name, $limit, $exe, $argv) {
  $null = Set-Content "$work\empty" '' -NoNewline
  $a = @{ FilePath = $exe; PassThru = $true; NoNewWindow = $true; WorkingDirectory = $work; RedirectStandardInput = "$work\empty"; RedirectStandardOutput = "$out\$name.txt"; RedirectStandardError = "$out\$name.err.txt" }
  if ($argv) { $a.ArgumentList = $argv }
  $p = Start-Process @a; $null = $p.Handle
  $x = if ($p.WaitForExit($limit * 1000)) { $p.ExitCode } else { Shot "$name-hang"; $p.Kill($true); 'timeout' }
  [ordered]@{ exit = $x; text = ("$(Get-Content "$out\$name.txt" -Raw)$(Get-Content "$out\$name.err.txt" -Raw)").Trim() }
}
function Wg($name, $limit, $argv) { (Run $name $limit 'winget' "$argv --accept-source-agreements --disable-interactivity").exit }
function Refresh { $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User') }
function Put($f, $t) { [IO.File]::WriteAllText("$work\$f", $t) }

# One real task per tool; returns @{ ok; results }.
function Use-Tool($tag) {
  Refresh; $s = [ordered]@{}; $n = { param($k, $exe, $argv, $limit = 120) $s[$k] = Run "$tag-$k" $limit (Get-Command $exe).Source $argv; $s[$k] }
  $ok = switch ($id) {
    'Magefile.mage' {
      Put 'go.mod' "module uji`n`ngo 1.21`n"
      Put 'magefile.go' "//go:build mage`n`npackage main`n`nimport `"fmt`"`n`n// Hello prints a line.`nfunc Hello() { fmt.Println(`"hello from mage`") }`n"
      $a = & $n 'target' 'mage' 'hello'; $a.exit -eq 0 -and $a.text -match 'hello from mage'
    }
    'Warrensbox.TerraformSwitcher' {
      $null = mkdir "$work\tf" -Force
      $a = & $n 'switch' 'tfswitch' "-b $work\tf\terraform.exe 1.9.8"
      $null = & $n 'default-path' 'tfswitch' '1.9.8'
      $b = if (Test-Path "$work\tf\terraform.exe") { Run "$tag-terraform" 60 "$work\tf\terraform.exe" 'version' }; $s['terraform'] = $b
      $a.exit -eq 0 -and $b.text -match 'Terraform v1\.9\.8'
    }
    'Vultr.CLI' { $a = & $n 'regions' 'vultr-cli' 'regions list'; $a.exit -eq 0 -and $a.text -match '(?m)^ewr\s' }
    'sigoden.argc' {
      Put 'greet.sh' "#!/usr/bin/env bash`n# @cmd Greet someone`n# @flag -l --loud`n# @arg name!`ngreet() { echo `"hello `$argc_name loud=`$argc_loud`"; }`neval `"`$(argc --argc-eval `"`$0`" `"`$@`")`"`n"
      $bash = 'C:\Program Files\Git\bin\bash.exe'
      $a = Run "$tag-script" 60 $bash 'greet.sh greet --loud dunia'; $b = Run "$tag-missing" 60 $bash 'greet.sh greet'; $s['script'] = $a; $s['missing'] = $b
      $a.exit -eq 0 -and $a.text -match 'hello dunia loud=1' -and $b.exit -ne 0
    }
    'Boeing.config-file-validator' {
      Put 'good.json' "{`n  `"a`": 1`n}`n"; Put 'bad.json' "{`n  `"a`": 1,,`n}`n"
      $a = & $n 'good' 'cfv' 'check good.json'; $b = & $n 'bad' 'cfv' 'check bad.json'
      $a.exit -eq 0 -and $b.exit -eq 1
    }
    'Microsoft.Z3' {
      Put 't.smt2' "(declare-const x Int)`n(assert (> x 5))`n(assert (< x 7))`n(check-sat)`n(get-value (x))`n"
      $a = & $n 'solve' 'z3' 't.smt2'; $a.exit -eq 0 -and $a.text -match 'sat\s+\(\(x 6\)\)'
    }
    'antonmedv.fx' { Put 'd.json' '{"a":{"b":[40,42]}}'; $a = & $n 'query' 'fx' 'd.json .a.b[1]'; $a.exit -eq 0 -and $a.text -match '42' }
    'Luau.Luau' {
      Put 't.luau' "local function f(n: number): number return bit32.band(n, 10) end`nprint(`"result`", f(12))`n"; Put 'bad.luau' "--!strict`nlocal x: number = `"text`"`nreturn x`n"
      $a = & $n 'run' 'luau' 't.luau'; $b = & $n 'analyze' 'luau-analyze' 'bad.luau'; $c = & $n 'compile' 'luau-compile' '--text t.luau'
      $a.exit -eq 0 -and $a.text -match 'result\s+8' -and $b.exit -ne 0 -and $b.text -match 'TypeError' -and $c.exit -eq 0
    }
  }
  [ordered]@{ ok = [bool]$ok; results = $s }
}

try {
  foreach ($f in "$id.yaml", "$id.installer.yaml", "$id.locale.en-US.yaml") { Retry { Invoke-WebRequest "https://raw.githubusercontent.com/$env:REPO/$env:SHA/uji/m/$env:BRANCH/$f" -OutFile "$man\$f" } }
  $inst = Get-Content "$man\$id.installer.yaml" -Raw
  $v = try { winget --version } catch { '' }
  if (-not $v -or [version]($v -replace '[^\d.]') -lt [version]'1.28') {
    Retry { Install-PSResource Microsoft.WinGet.Client -TrustRepository -Quiet -EA Stop }
    Import-Module Microsoft.WinGet.Client; Retry { Repair-WinGetPackageManager -Latest -Force }; $v = winget --version
  }
  $r.winget = $v; winget settings --enable LocalManifestFiles | Out-Host
  winget validate --manifest $man --disable-interactivity | Out-Host; $r.validate = $LASTEXITCODE

  # Hash and scan every installer in the manifest, not only the one for this machine.
  Start-Service WinDefend -EA SilentlyContinue
  $mp = (Get-Item "$env:ProgramData\Microsoft\Windows Defender\Platform\*\MpCmdRun.exe", "$env:ProgramFiles\Windows Defender\MpCmdRun.exe" -EA SilentlyContinue | Select-Object -Last 1).FullName
  & $mp -SignatureUpdate | Out-Host; $r.signatures = "$((Get-MpComputerStatus).AntivirusSignatureVersion)"
  $r.files = @(foreach ($m in [regex]::Matches($inst, 'InstallerUrl: (\S+)\s+InstallerSha256: (\S+)')) {
    $f = "$work\$(Split-Path $m.Groups[1].Value -Leaf)"; Retry { Invoke-WebRequest $m.Groups[1].Value -OutFile $f }
    $d = & $mp -Scan -ScanType 3 -File $f -DisableRemediation; $code = $LASTEXITCODE
    $z = if ($f -like '*.zip') { Add-Type -AssemblyName System.IO.Compression.FileSystem; $h = [IO.Compression.ZipFile]::OpenRead($f); @($h.Entries.FullName | Where-Object { $_ -match '\.(exe|dll)$' }); $h.Dispose() }
    [ordered]@{ file = Split-Path $f -Leaf; hashOk = (Get-FileHash $f).Hash -eq $m.Groups[2].Value; scanExit = $code; scan = "$($d[-1])"; entries = $z }
  })

  $x = Wg install 180 "install --manifest $man --accept-package-agreements"; $r.install = $x
  if ($x -eq 'timeout') { throw 'HOLD: winget install did not finish' }
  $r.arp = @(Arp)
  $dir = $r.arp[0].dir
  $r.vcImports = @(Get-ChildItem $dir -Recurse -Include *.exe, *.dll | ForEach-Object { $f = $_; $t = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($f.FullName)); [regex]::Matches($t, '(?i)\b(vcruntime140(_1)?|msvcp140)\.dll') | ForEach-Object { "$($f.Name): $($_.Value.ToLower())" } } | Sort-Object -Unique)
  $r.use = Use-Tool 'new'
  $alias = [regex]::Matches($inst, '(?m)(?:PortableCommandAlias: |^Commands:\r?\n- )(\S+)') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique
  # Microsoft's validation starts the program without arguments.
  $r.noArguments = @(foreach ($a in $alias) { $q = Run "noargs-$a" 15 (Get-Command $a).Source ''; "${a}: exit $($q.exit)" })
  $va = @{ 'Warrensbox.TerraformSwitcher' = 'tfswitch', '--version'; 'sigoden.argc' = 'argc', '--argc-version'; 'Boeing.config-file-validator' = 'cfv', 'version' }[$id]
  if ($va) { $q = Run 'version' 15 (Get-Command $va[0]).Source $va[1]; $r.versionCommand = "$va`: exit $($q.exit), $($q.text)" }
  $r.uninstall = Wg uninstall 120 "uninstall --manifest $man --silent"
  Start-Sleep 2; $r.leftInList = @(Arp).Count; $r.exeGone = -not (Test-Path "$dir\*.exe") -and -not ($alias | Where-Object { Test-Path "$env:LOCALAPPDATA\Microsoft\WinGet\Links\$_.exe" })

  if ($env:OLD) {
    # The published old manifest is installed from a folder too: winget tracks portable packages per source.
    $om = "$env:RUNNER_TEMP\old"; $null = mkdir $om; $base = "https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/$($id.Substring(0, 1).ToLower())/$($id -replace '\.', '/')/$env:OLD"
    foreach ($f in "$id.yaml", "$id.installer.yaml", "$id.locale.en-US.yaml") { Retry { Invoke-WebRequest "$base/$f" -OutFile "$om/$f" } }
    $u = [ordered]@{ old = $env:OLD; oldExit = Wg old 180 "install --manifest $om --accept-package-agreements" }
    $u.before = @(Arp); $u.exit = Wg upgrade 180 "upgrade --manifest $man --accept-package-agreements"
    $u.after = @(Arp); if ($u.exit -ne 0) { $u.text = Get-Content "$out\upgrade.txt" -Tail 4 }
    $u.use = Use-Tool 'upgraded'
    $u.links = @(Get-ChildItem "$env:LOCALAPPDATA\Microsoft\WinGet\Links" -EA SilentlyContinue | ForEach-Object Name)
    $r.upgrade = $u
  }
} catch { $r.error = "$_ $($_.InvocationInfo.PositionMessage)" }
$r | ConvertTo-Json -Depth 8 | Tee-Object "$out\report.json"
if ($r.error -or $r.install -or -not $r.use.ok -or $r.uninstall -or $r.leftInList -or -not $r.exeGone -or ($env:OLD -and ($r.upgrade.exit -or -not $r.upgrade.use.ok -or $r.upgrade.after.Count -ne 1))) { exit 1 }

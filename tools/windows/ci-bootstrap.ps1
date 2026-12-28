#Requires -Version 7.0
# One fresh hosted runner per build. No workspaces or installs are reused.
param([string]$Approval, [string]$InputTar)
$ErrorActionPreference = 'Stop'
if ($Approval -cne '--accept-cost' -or !$InputTar) { throw 'Supply --accept-cost and windows-inputs.tar' }
if (!$IsWindows -or [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne 'X64') {
    throw 'Windows x64 is required'
}
$repo = (Resolve-Path "$PSScriptRoot/../..").Path
$recipe = Get-Content "$repo/recipes/gcc/windows-x86_64-ucrt64.json" -Raw | ConvertFrom-Json
$lock = Get-Content "$repo/$($recipe.profile.builder.lock.file)" -Raw | ConvertFrom-Json
$root = 'D:/move5'
if ([IO.DriveInfo]::new('D').AvailableFreeSpace -lt 80GB) { throw 'GCC requires 80 GiB free on D:' }
$git = (Get-Command git.exe).Source
$node = (Get-Command node.exe).Source
$tar = "$env:SystemRoot/System32/tar.exe"
function Run([string]$Program, [string[]]$Arguments) {
    & $Program @Arguments
    if ($LASTEXITCODE) { throw "$Program exited with $LASTEXITCODE" }
}
New-Item -ItemType Directory $root | Out-Null
Set-Location $root
Run $tar @('-xf', $InputTar)
foreach ($asset in @($lock.base) + @($lock.packages) + @($lock.packages.signature)) {
    $file = Get-Item -LiteralPath "cache/$($asset.file)"
    if ($file.Length -ne $asset.bytes -or (Get-FileHash -LiteralPath $file.FullName).Hash -ne $asset.sha256) {
        throw "Locked file mismatch: $($asset.file)"
    }
}
if ((Get-Content signatures.log).Count -ne $lock.packages.Count) { throw 'Incomplete signature evidence' }
Run $git @('-C','source','config','core.filemode','false')
Run $git @('-C','source','config','core.autocrlf','false')
Run $git @('-C','source','config','core.longpaths','true')
if ((& $git -C source rev-parse HEAD) -ne $recipe.source.revision -or
    (& $git -C source write-tree) -ne $recipe.profile.phases[3].operations[0].expectedTree) {
    throw 'Unexpected GCC source or prepared index'
}
Run $git @('-C','source','checkout-index','-u','--all')
$base = (Resolve-Path "cache/$($lock.base.file)").Path
Run $base @('-y','-oD:\move5')
# Extract with a separate copy: the lock also updates the builder's own MSYS runtime.
Run $base @('-y','-oD:\move5\bootstrap')
$bsdtar = "$root/bootstrap/msys64/usr/bin/bsdtar.exe"
foreach ($name in 'install','build','temp','checks') { New-Item -ItemType Directory $name | Out-Null }
foreach ($pkg in $lock.packages) {
    $file = "cache/$($pkg.file)"
    Run $bsdtar @('-xf',$file,'-C','msys64','--exclude=.PKGINFO','--exclude=.BUILDINFO','--exclude=.MTREE','--exclude=.INSTALL')
    if ($pkg.name -in $recipe.profile.builder.payloadPackages) {
        Run $bsdtar @('-xf',$file,'-C','install','--strip-components','1','ucrt64')
    }
}
$posix = '/d/move5'
$flags = $recipe.profile.phases[4].operations[0].arguments | ForEach-Object {
    $_.Replace('@install@',"$posix/install").Replace('@sysroot@',"$posix/install").Replace('@sysroot-windows@',"$root/install")
}
$build = $recipe.profile.phases[5].operations[0]
$buildArgs = ($build.arguments -join ' ').Replace('@jobs@','4')
$installArgs = $recipe.profile.phases[6].operations[0].arguments -join ' '
$commands = @('set -euo pipefail',"cd $posix/source",'/usr/bin/autoreconf -fiv',"cd $posix/build",
    ('../source/configure ' + (($flags | ForEach-Object { "'$_'" }) -join ' ')),
    "MSYS2_ARG_CONV_EXCL='$($build.environment.MSYS2_ARG_CONV_EXCL)' make $buildArgs", "make $installArgs")
[IO.File]::WriteAllText("$root/compile.sh", ($commands -join "`n") + "`n")
$start = [Diagnostics.ProcessStartInfo]::new("$root/msys64/usr/bin/bash.exe")
$start.UseShellExecute = $false
$start.ArgumentList.Add('-c')
$start.ArgumentList.Add("exec bash $posix/compile.sh > $posix/build.log 2>&1")
$start.Environment.Clear()
$start.Environment['SystemRoot'] = $env:SystemRoot
$start.Environment['MSYSTEM'] = 'UCRT64'
$start.Environment['TEMP'] = $start.Environment['TMP'] = "$root/temp"
foreach ($item in $recipe.profile.environment.PSObject.Properties) {
    $start.Environment[$item.Name] = $item.Value.Replace('@source-date-epoch@',[string]$recipe.sourceDateEpoch).Replace('@builder@','')
}
$start.Environment['PATH'] = "$root/install/bin;$root/msys64/ucrt64/bin;$root/msys64/usr/bin;$env:SystemRoot/System32"
Write-Host "Starting $buildArgs at $(Get-Date -Format o)"
$process = [Diagnostics.Process]::Start($start)
$process.WaitForExit()
Get-Content "$root/build.log" -Tail 60
if ($process.ExitCode) { throw "GCC build exited with $($process.ExitCode)" }
$env:Path = "$root/install/bin;$env:SystemRoot/System32"
Run "$root/install/bin/g++.exe" @('--version')
Set-Location $repo
# The packager builds the corrected TLS linker later, before the link tests.
@'
import {qualifyGccModules} from './tools/qualify-gcc-modules.mjs';
const root = 'D:/move5';
console.log(await qualifyGccModules(`${root}/install`, `${root}/source`, `${root}/checks`, process.env));
'@ | & $node --input-type=module -
if ($LASTEXITCODE) { throw 'Public GCC module regressions failed' }
Set-Location $root
$file = 'gcc-16.2.0-move.5-windows-x86_64-ucrt64-unqualified.tar.gz'
Run $tar @('-czf',$file,'install','compile.sh','signatures.log')
$hash = (Get-FileHash $file).Hash.ToLowerInvariant()
"$hash  $file" | Tee-Object -FilePath "$file.sha256"

<#
    deploy.ps1 - Copy Wanderful (and optionally WanderfulProbe) into the Forever
    AddOns folder.

    The embedded LibGlass deploys through its own checkout's Tools\deploy.ps1.
    Which checkout (#22): LibGlass at its .pkgmeta pin, what the package ships.
    The shared Use-LibAt.ps1 -Pin makes a clean cached copy at the pin and prints
    its commit; with -PassThru it sets nothing in the session. If the pin can't
    be resolved, nothing is deployed. An $env:LIBGLASS that is already set wins
    and needs no Use-LibAt.ps1, so Use-LibAt.ps1 -Lib LibGlass -PR <n> -Deploy deploys that pull
    request. -SiblingLibs skips the pin, to try local library work: the checkout
    is then $env:LIBGLASS, else ..\LibGlass, on whatever branch it is.

    WanderfulProbe is a ForeverProbe module, deployed by the ForeverProbe
    checkout's Tools\deploy.ps1 -Module ($env:FOREVERPROBE, else
    ..\ForeverProbe; #21). It checks the module, deploys the host, copies what
    the module's TOC lists, stamps the copy's TOC with ## X-FP-Commit, lints its
    globals and removes files the TOC no longer lists. A refusal copies nothing.

    Usage:
        pwsh Tools/deploy.ps1                 # Wanderful
        pwsh Tools/deploy.ps1 -Probe          # ...and ForeverProbe with WanderfulProbe
        pwsh Tools/deploy.ps1 -ProbeOnly      # just ForeverProbe with WanderfulProbe
        pwsh Tools/deploy.ps1 -SiblingLibs    # with $env:LIBGLASS or ..\LibGlass as it is
        pwsh Tools/deploy.ps1 -AddOnsPath "D:\...\_forever_\Interface\AddOns"
#>
param(
    [switch]$Probe,
    [switch]$ProbeOnly,
    [switch]$SiblingLibs,
    [string]$AddOnsPath = "C:\Program Files (x86)\World of Warcraft\_forever_\Interface\AddOns",
    [string]$Lua = "lua"
)
$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
$HostRoot = if ($env:FOREVERPROBE) { $env:FOREVERPROBE } else {
    Join-Path (Split-Path -Parent $RepoRoot) "ForeverProbe"
}
$RuntimeFiles = @("Wanderful.toc", "Core.lua", "Catalog.lua", "Comparison.lua", "Data\Wands.lua", "GuideModel.lua", "ItemPresentation.lua", "UI.lua", "Equipment.lua", "Runtime.lua")
$ProbeRoot = Join-Path $PSScriptRoot "WanderfulProbe"
if (-not (Test-Path -LiteralPath $AddOnsPath -PathType Container)) {
    throw "AddOns path not found: $AddOnsPath"
}
$AddOnsPath = (Resolve-Path -LiteralPath $AddOnsPath).ProviderPath
$LuaPath = (Get-Command $Lua -ErrorAction Stop).Source

# Preflight all project sources before touching either installed project addon.
$wanted = if ($ProbeOnly) { @() } else { $RuntimeFiles | ForEach-Object { Join-Path $RepoRoot $_ } }
foreach ($path in $wanted) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Source missing: $path" }
}

# The LibGlass checkout, found before anything is copied. Without -SiblingLibs it
# must come back from Use-LibAt.ps1, or the deploy stops: never a silent sibling.
function Resolve-LibGlass {
    if ($SiblingLibs) {
        $root, $from = if ($env:LIBGLASS) { $env:LIBGLASS, '$env:LIBGLASS is set' }
            else { (Join-Path (Split-Path -Parent $RepoRoot) "LibGlass"), "the sibling checkout" }
        Write-Host "-SiblingLibs, not the .pkgmeta pin: LibGlass-1.0 from $root ($from)" -ForegroundColor Yellow
    } elseif ($env:LIBGLASS) {
        # Set on purpose (Use-LibAt.ps1 -PR <n> -Deploy sets it too): no pin to resolve.
        $root = $env:LIBGLASS
        Write-Host "LibGlass-1.0 from $root (`$env:LIBGLASS is set, kept)" -ForegroundColor Cyan
    } else {
        # The standard path first: the script's cache is beside the References it
        # runs from, and a worktree's ..\References can be a junction.
        $useLibAt = @("C:\Projects\WoW\References\Tools\Use-LibAt.ps1",
            (Join-Path (Split-Path -Parent $RepoRoot) "References\Tools\Use-LibAt.ps1")) |
            Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
        if (-not $useLibAt) {
            throw "Use-LibAt.ps1 not found in C:\Projects\WoW\References or ..\References, so LibGlass's pin can't be resolved; nothing was deployed (set LIBGLASS, or -SiblingLibs)."
        }
        Write-Host "LibGlass-1.0 at its .pkgmeta pin (-SiblingLibs for the sibling checkout):" -ForegroundColor Cyan
        $libs = $null
        try {
            $global:LASTEXITCODE = 0
            $libs = & $useLibAt -Repo $RepoRoot -Pin -PassThru |
                Where-Object { $_ -is [Collections.IDictionary] } | Select-Object -Last 1
            if ($LASTEXITCODE -ne 0) { $libs = $null }
        } catch {
            Write-Host $_.Exception.Message -ForegroundColor Red
        }
        $root = if ($libs) { $libs["LIBGLASS"] }
        if (-not $root) {
            throw "LibGlass's pin could not be resolved by $useLibAt; nothing was deployed (-SiblingLibs deploys the sibling checkout)."
        }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $root "Tools\deploy.ps1") -PathType Leaf)) {
        throw "LibGlass checkout missing at $root; nothing was deployed."
    }
    return $root
}

# The package ships the .pkgmeta tag. Another checkout is legitimate (trying a
# library change), but the in-game check then isn't of the package: say so.
function Write-PinStatus($Root) {
    $pkg = Get-Content -LiteralPath (Join-Path $RepoRoot ".pkgmeta") -Raw
    $m = [regex]::Match($pkg, "Libs/LibGlass-1\.0:\s*\r?\n\s*url: [^\r\n]+\r?\n\s*(?:tag|commit): (\S+)")
    if (-not $m.Success) { Write-Host "WARNING: no pin for LibGlass-1.0 in .pkgmeta" -ForegroundColor Yellow; return }
    $pin = $m.Groups[1].Value
    $want = git -C $Root rev-parse --verify --quiet "$pin^{commit}" 2>$null
    $head = git -C $Root rev-parse HEAD 2>$null
    $dirty = git -C $Root status --porcelain 2>$null
    if (-not $want -or $want -ne $head -or $dirty) {
        Write-Host "WARNING: LibGlass-1.0 at $Root is not at the .pkgmeta pin ($pin)$(if ($dirty) { ', or has uncommitted changes' }): this deploy tests a library the package won't ship" -ForegroundColor Yellow
    }
}

if (-not $ProbeOnly) {
    $LibRoot = Resolve-LibGlass
    Write-PinStatus $LibRoot
}

Push-Location $RepoRoot
try {
    if (-not $ProbeOnly) {
        # Tools/manifest.lua compiles LibGlass from $env:LIBGLASS, else ../LibGlass:
        # give it the checkout this deploy ships, for this one call.
        $before = $env:LIBGLASS
        try {
            $env:LIBGLASS = $LibRoot
            & $LuaPath Tools/check.lua
            if ($LASTEXITCODE -ne 0) { throw "Runtime syntax preflight failed" }
        } finally {
            if ($null -eq $before) { Remove-Item Env:LIBGLASS } else { $env:LIBGLASS = $before }
        }
    }
    if ($Probe -or $ProbeOnly) {
        & $LuaPath Tools/check.lua Tools/WanderfulProbe/WanderfulProbe.toc
        if ($LASTEXITCODE -ne 0) { throw "Probe syntax preflight failed" }
    }
} finally { Pop-Location }

if ($Probe -or $ProbeOnly) {
    $HostDeploy = Join-Path $HostRoot "Tools\deploy.ps1"
    if (-not (Test-Path -LiteralPath $HostDeploy -PathType Leaf)) {
        throw "ForeverProbe checkout missing at $HostRoot (or set FOREVERPROBE)."
    }
    # A checkout from before ForeverProbe#47 has no -Module: it would deploy only
    # the host and exit 0.
    if (-not (Get-Command -Name $HostDeploy).Parameters.ContainsKey("Module")) {
        throw "ForeverProbe at $HostRoot has no deploy.ps1 -Module (ForeverProbe#47): update that checkout."
    }
    # The host and the module, before the addon: a refusal leaves it as it was.
    & pwsh -NoProfile -File $HostDeploy -AddOnsPath $AddOnsPath -Module $ProbeRoot -Lua $LuaPath
    if ($LASTEXITCODE -ne 0) { throw "The probe deploy failed (ForeverProbe's message is above); Wanderful was not touched." }
}

function Copy-AddonFiles($SourceRoot, $Name, $Files) {
    $destination = Join-Path $AddOnsPath $Name
    foreach ($file in $Files) {
        $target = Join-Path $destination $file
        New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $SourceRoot $file) -Destination $target -Force
    }
    Write-Host "Copied $Name ($($Files.Count) files) to $destination"
}
if (-not $ProbeOnly) {
    & pwsh -NoProfile -File (Join-Path $LibRoot "Tools\deploy.ps1") -Addon Wanderful -AddOnsPath $AddOnsPath -Lua $LuaPath
    if ($LASTEXITCODE -ne 0) { throw "LibGlass deploy failed; Wanderful runtime was not copied." }
    Copy-AddonFiles $RepoRoot "Wanderful" $RuntimeFiles
}
Write-Host "Use /reload to load the copied files."

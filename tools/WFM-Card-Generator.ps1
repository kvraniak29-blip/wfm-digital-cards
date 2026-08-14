#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$BrokerFolder,
    [switch]$Generate,
    [switch]$Publish,
    [switch]$Silent,
    [switch]$ValidationSelfTest,
    [switch]$BrokerLoadSelfTest,
    [switch]$GuiLoadSelfTest,
    [switch]$GuiGenerateSelfTest,
    [switch]$GuiPhotoPositionSelfTest,
    [switch]$GuiAutoFaceCropSelfTest,
    [switch]$PhotoCropSelfTest,
    [switch]$PublishPlanSelfTest,
    [switch]$PublishWorktreeIsolationSelfTest,
    [switch]$BatchDiscoverySelfTest,
    [switch]$BatchAllowlistSelfTest,
    [switch]$BatchResultFileSelfTest,
    [switch]$BatchEmptyCollectionSelfTest,
    [switch]$PublicPreview404SelfTest,
    [string]$BatchFolder,
    [string]$OverrideFile,
    [string]$ResultFile,
    [switch]$SkipInvalid,
    [switch]$SkipImportTests,
    [string]$ExpectedBatchBaseSha,
    [string]$ExpectedBatchPlanHash
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$LogsDir = Join-Path $ProjectRoot 'logs'
New-Item -ItemType Directory -Path $LogsDir -Force | Out-Null
$LogFile = Join-Path $LogsDir ("WFM-Generator-{0}-{1}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $PID)
$script:PreviewServerProcess = $null
$script:PhotoReviewServerProcess = $null
$script:LastBrokerInfo = $null
$script:LastOverrideFile = $null
$script:LastOutputFolder = Join-Path $ProjectRoot 'dist'
$script:IsLoadingBroker = $false
$script:GenerationProcess = $null
$script:GenerationTimer = $null
$script:GenerationResultFile = $null
$script:GenerationOverrideFile = $null
$script:CurrentPublishMode = $false
$script:GuiSelfTestSkipImportTests = $false
$script:LastBatchFolder = ''
$script:LastBatchScan = $null

function Write-Log {
    param([string]$Message)
    $line = "{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
}

function Join-ProcessArguments {
    param([string[]]$Arguments)
    return ($Arguments | ForEach-Object {
        $value = [string]$_
        if ($value -notmatch '[\s"]') {
            $value
        } else {
            '"' + ($value.Replace('"', '\"')) + '"'
        }
    }) -join ' '
}

function Write-ResultFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Status,
        [string]$Slug,
        [bool]$Published = $false,
        [Parameter(Mandatory)][string]$Message,
        [string]$Detail = '',
        [string]$Phase = '',
        [string]$PublicUrl = '',
        [string]$PublishBranch = '',
        [string]$PrNumber = '',
        [string]$PrUrl = '',
        [string]$HeadSha = '',
        [string]$MergeSha = '',
        [string]$WorkflowRunUrl = '',
        [string]$Mode = 'SINGLE',
        [object]$Batch
    )

    $result = [ordered]@{
        status = $Status
        mode = $Mode
        slug = $Slug
        published = [bool]$Published
        message = $Message
        detail = $Detail
        phase = $Phase
        publicUrl = $PublicUrl
        publishBranch = $PublishBranch
        prNumber = $PrNumber
        prUrl = $PrUrl
        headSha = $HeadSha
        mergeSha = $MergeSha
        workflowRunUrl = $WorkflowRunUrl
        logFile = $LogFile
    }
    if ($Batch) {
        foreach ($name in @('total','new','updated','skipped','invalid','published','publishedCount','publishable','upToDate','broken','baseSha','planHash','previousBaseSha','previousPlanHash','brokers')) {
            if ($Batch.PSObject.Properties.Name -contains $name) { $result[$name] = $Batch.$name }
        }
    }
    $json = ($result | ConvertTo-Json -Depth 5)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $json, $utf8NoBom)
}

function Get-FailureSummary {
    param([string]$Message)

    $text = [string]$Message
    $lines = @($text -split "\r?\n" | Where-Object { $_ -and $_.Trim() })
    $failLine = $lines | Where-Object { $_ -match '^FAIL\s+' } | Select-Object -First 1
    if ($failLine) { return $failLine.Trim() }

    $assertLine = $lines | Where-Object { $_ -match 'AssertionError|Expected values|actual|expected|ERR_ASSERTION|notEqual|strictEqual' } | Select-Object -First 1
    if ($assertLine) { return $assertLine.Trim() }

    $commandLine = $lines | Where-Object { $_ -match 'Príkaz zlyhal|Command failed' } | Select-Object -First 1
    if ($commandLine) { return $commandLine.Trim() }

    if ($lines.Count -gt 0) { return $lines[0].Trim() }
    return 'Neznáma chyba child procesu.'
}

function Limit-Text {
    param(
        [string]$Text,
        [int]$MaxLength = 420
    )
    $value = ([string]$Text).Trim()
    if ($value.Length -le $MaxLength) { return $value }
    return $value.Substring(0, $MaxLength - 3) + '...'
}

function Format-ResultFailureForGui {
    param($Result)

    $message = Limit-Text ([string]$Result.message) 260
    if ($Result.phase) { $message = "[$($Result.phase)] $message" }
    $log = if ($Result.logFile) { [string]$Result.logFile } else { $LogFile }
    $extra = if ($Result.prUrl) { "`nPR: $($Result.prUrl)" } else { '' }
    return "FAIL $message`nLog: $log$extra"
}

function Invoke-CommandInDirectory {
    param(
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter()][string[]]$Arguments = @()
    )

    Write-Log ("RUN [{0}] {1} {2}" -f $WorkingDirectory, $FilePath, ($Arguments -join " "))
    Push-Location $WorkingDirectory
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $rawOutput = & $FilePath @Arguments 2>&1
        $exitCode = $LASTEXITCODE
        $ErrorActionPreference = $previousErrorActionPreference
        if ($null -eq $exitCode) { $exitCode = 0 }
        $output = ($rawOutput | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
        if ($output) { Write-Log $output }
        if ($exitCode -ne 0) {
            throw "Príkaz zlyhal s kódom ${exitCode}: $FilePath $($Arguments -join ' ')`n$output"
        }
        return $output
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
        Pop-Location
    }
}

function Get-ResultSlug {
    param(
        [string]$Folder,
        [string]$PreparedOverrideFile
    )
    if ($PreparedOverrideFile -and (Test-Path -LiteralPath $PreparedOverrideFile -PathType Leaf)) {
        try {
            $data = Get-Content -LiteralPath $PreparedOverrideFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($data.slug) { return [string]$data.slug }
        } catch {}
    }
    if ($Folder) {
        try {
            return [string](Get-BrokerInfo $Folder).broker.slug
        } catch {}
    }
    return ''
}

function Invoke-ProjectCommand {
    param(
        [Parameter(Mandatory)]
        [string]$FilePath,

        [Parameter()]
        [string[]]$Arguments = @()
    )

    Write-Log ("RUN {0} {1}" -f $FilePath, ($Arguments -join " "))
    Push-Location $ProjectRoot
    $previousErrorActionPreference = $ErrorActionPreference

    try {
        $ErrorActionPreference = 'Continue'
        $rawOutput = & $FilePath @Arguments 2>&1
        $exitCode = $LASTEXITCODE
        $ErrorActionPreference = $previousErrorActionPreference
        if ($null -eq $exitCode) { $exitCode = 0 }

        $output = ($rawOutput | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
        if ($output) { Write-Log $output }

        if ($exitCode -ne 0) {
            throw "Príkaz zlyhal s kódom ${exitCode}: $FilePath $($Arguments -join ' ')`n$output"
        }

        return $output
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
        Pop-Location
    }
}

function Get-NodeExe {
    $cmd = Get-Command node -ErrorAction SilentlyContinue
    if (-not $cmd) { throw "Node.js nie je dostupný v PATH." }
    return $cmd.Source
}

function Get-NpmExe {
    $cmd = Get-Command npm.cmd -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $cmd = Get-Command npm -ErrorAction SilentlyContinue
    if (-not $cmd) { throw "npm nie je dostupné v PATH." }
    return $cmd.Source
}

function Get-CompanyConfig {
    $file = Join-Path $ProjectRoot 'config\company.json'
    return (Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Get-OptionalPropertyValue {
    param(
        [Parameter(Mandatory)]$Object,
        [Parameter(Mandatory)][string]$Name,
        $Default = $null
    )
    if ($null -eq $Object) { return $Default }
    if ($Object.PSObject.Properties.Name -contains $Name) { return $Object.$Name }
    return $Default
}

function Get-BrokerInfo {
    param([Parameter(Mandatory)][string]$Folder)
    $node = Get-NodeExe
    $json = Invoke-ProjectCommand $node @('scripts/inspect-broker-folder.mjs', '--folder', $Folder)
    $info = $json | ConvertFrom-Json
    $company = Get-CompanyConfig

    if (-not $info.broker.company) { $info.broker.company = $company.name }
    if (-not $info.broker.website) { $info.broker.website = $company.website }
    if (-not $info.broker.whatsapp -and $info.broker.phoneE164) {
        $info.broker.whatsapp = "https://wa.me/$($info.broker.phoneE164.Replace('+',''))"
    }
    if (-not $info.broker.social.facebook) { $info.broker.social.facebook = $company.facebook }
    if (-not $info.broker.social.instagram) { $info.broker.social.instagram = $company.instagram }
    if (-not $info.broker.photoPosition) { $info.broker.photoPosition = '50% 50%' }
    if (-not (Get-OptionalPropertyValue -Object $info.broker -Name 'photoPositionMode' -Default $null)) {
        $info.broker | Add-Member -NotePropertyName 'photoPositionMode' -NotePropertyValue 'manual' -Force
    }

    return $info
}

function Get-PhotoCropAnalysis {
    param(
        [Parameter(Mandatory)][string]$PhotoPath,
        [string]$Fallback = '50% 50%'
    )
    $node = Get-NodeExe
    $json = Invoke-ProjectCommand $node @('scripts/photo-crop.mjs', 'detect', '--photo', $PhotoPath)
    $result = $json | ConvertFrom-Json
    if (-not $result.photoPosition) { $result.photoPosition = $Fallback }
    return $result
}

function Get-PhotoCalibrationScan {
    param([Parameter(Mandatory)][string]$Folder)
    $node = Get-NodeExe
    $reviewDir = Join-Path $ProjectRoot 'outputs\photo-review'
    $json = Invoke-ProjectCommand $node @('scripts/photo-crop.mjs', 'calibrate', '--folder', $Folder, '--review', $reviewDir)
    return ($json | ConvertFrom-Json)
}

function Remove-OldLogs {
    $limit = (Get-Date).AddDays(-30)
    Get-ChildItem -LiteralPath $LogsDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $limit -and ($_.Name -like 'WFM-Generator-*.log' -or $_.Name -like 'broker-override-*.json') } |
        ForEach-Object {
            try {
                Remove-Item -LiteralPath $_.FullName -Force
                Write-Log "Odstránený starý dočasný súbor: $($_.FullName)"
            } catch {
                Write-Log "WARN Nepodarilo sa odstrániť starý súbor: $($_.FullName) - $($_.Exception.Message)"
            }
        }
}

function Write-BrokerOverride {
    param(
        [Parameter(Mandatory)]$Broker
    )
    $override = [ordered]@{
        active = $true
        slug = $Broker.slug
        firstName = $Broker.firstName
        lastName = $Broker.lastName
        displayName = $Broker.displayName
        title = $Broker.title
        company = $Broker.company
        phoneDisplay = $Broker.phoneDisplay
        phoneE164 = $Broker.phoneE164
        email = $Broker.email
        website = $Broker.website
        whatsapp = $Broker.whatsapp
        photoPosition = $Broker.photoPosition
        photoPositionMode = if ((Get-OptionalPropertyValue -Object $Broker -Name 'photoPositionMode' -Default $null)) { $Broker.photoPositionMode } else { 'manual' }
        social = [ordered]@{
            facebook = $Broker.facebook
            instagram = $Broker.instagram
        }
    }
    $safe = ($Broker.slug -replace '[^a-zA-Z0-9-]', '-')
    if (-not $safe) { $safe = 'broker' }
    $file = Join-Path $LogsDir ("broker-override-{0}-{1}.json" -f $safe, (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $json = ($override | ConvertTo-Json -Depth 8) + [Environment]::NewLine
    [System.IO.File]::WriteAllText($file, $json, [System.Text.UTF8Encoding]::new($false))
    Write-Log "Zapísaný dočasný broker override: $file"
    return $file
}

function Write-SourceBrokerJson {
    param(
        [Parameter(Mandatory)][string]$Folder,
        [Parameter(Mandatory)]$Broker
    )

    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) { throw "Priečinok makléra neexistuje: $Folder" }
    $file = Join-Path $Folder 'broker.json'
    $source = [ordered]@{
        active = $true
        slug = $Broker.slug
        firstName = $Broker.firstName
        lastName = $Broker.lastName
        displayName = $Broker.displayName
        title = $Broker.title
        company = $Broker.company
        phoneDisplay = $Broker.phoneDisplay
        phoneE164 = $Broker.phoneE164
        email = $Broker.email
        website = $Broker.website
        whatsapp = $Broker.whatsapp
        photoPosition = $Broker.photoPosition
        photoPositionMode = if ((Get-OptionalPropertyValue -Object $Broker -Name 'photoPositionMode' -Default $null)) { $Broker.photoPositionMode } else { 'manual' }
        social = [ordered]@{
            facebook = $Broker.facebook
            instagram = $Broker.instagram
        }
    }
    $json = ($source | ConvertTo-Json -Depth 8) + [Environment]::NewLine
    [System.IO.File]::WriteAllText($file, $json, [System.Text.UTF8Encoding]::new($false))
    Write-Log "Uložený zdrojový broker.json: $file"
    return $file
}

function Test-FieldValues {
    param(
        [Parameter(Mandatory)]$Broker
    )

    $errors = [System.Collections.Generic.List[string]]::new()
    foreach ($pair in @(
        @('firstName', 'Meno'),
        @('lastName', 'Priezvisko'),
        @('displayName', 'Zobrazované meno'),
        @('title', 'Pracovná pozícia'),
        @('company', 'Spoločnosť'),
        @('phoneE164', 'Telefón - medzinárodný formát'),
        @('email', 'E-mail'),
        @('website', 'Web'),
        @('whatsapp', 'WhatsApp'),
        @('slug', 'URL identifikátor'),
        @('photoPosition', 'Pozícia fotografie')
    )) {
        if ([string]::IsNullOrWhiteSpace([string]$Broker.($pair[0]))) { [void]$errors.Add("$($pair[1]) je povinné pole.") }
    }

    if ($Broker.phoneE164 -and $Broker.phoneE164 -notmatch '^\+[1-9]\d{7,14}$') { [void]$errors.Add('Telefón musí byť vo formáte E.164, napríklad +421900111222.') }
    if ($Broker.email -and $Broker.email -notmatch '^[^\s@]+@[^\s@]+\.[^\s@]+$') { [void]$errors.Add('E-mail nemá platný formát.') }
    foreach ($pair in @(
        @('website', 'Web'),
        @('whatsapp', 'WhatsApp'),
        @('facebook', 'Facebook'),
        @('instagram', 'Instagram')
    )) {
        $value = [string]$Broker.($pair[0])
        if ($value -and $value -notmatch '^https://[^\s]+$') { [void]$errors.Add("$($pair[1]) musí byť HTTPS URL.") }
    }
    if ($Broker.whatsapp -and $Broker.phoneE164) {
        $expected = "https://wa.me/$($Broker.phoneE164.Replace('+',''))"
        if ($Broker.whatsapp -ne $expected) { [void]$errors.Add("WhatsApp URL musí zodpovedať telefónu: $expected") }
    }
    if ($Broker.slug -and $Broker.slug -notmatch '^[a-z0-9]+(?:-[a-z0-9]+)*$') { [void]$errors.Add('URL identifikátor smie obsahovať malé písmená bez diakritiky, čísla a pomlčky.') }
    if ($Broker.photoPosition -and $Broker.photoPosition -notmatch '^(left|right|center|top|bottom|[0-9]{1,3}%)(\s+(left|right|center|top|bottom|[0-9]{1,3}%))?$') {
        [void]$errors.Add('Pozícia fotografie musí byť napríklad 50% 50%, center alebo top center.')
    }
    $photoMode = Get-OptionalPropertyValue -Object $Broker -Name 'photoPositionMode' -Default ''
    if ($photoMode -and $photoMode -notin @('manual','auto','needs_review')) {
        [void]$errors.Add('Režim pozície fotografie musí byť manual, auto alebo needs_review.')
    }

    return $errors.ToArray()
}

function Get-ImageCopy {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Fotografia neexistuje: $Path" }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 4) { throw "Fotografia je prázdna alebo nečitateľná: $Path" }
    $stream = [System.IO.MemoryStream]::new($bytes)
    $image = $null
    try {
        $image = [System.Drawing.Image]::FromStream($stream)
        return New-Object System.Drawing.Bitmap($image)
    } catch {
        throw "Fotografia sa nedá načítať: $Path - $($_.Exception.Message)"
    } finally {
        if ($image) { $image.Dispose() }
        $stream.Dispose()
    }
}

function Convert-FieldsToBroker {
    param([hashtable]$Fields)
    $broker = [ordered]@{}
    foreach ($key in $Fields.Keys) { $broker[$key] = $Fields[$key].Text.Trim() }
    return [pscustomobject]$broker
}

function Invoke-GenerateCore {
    param(
        [Parameter(Mandatory)][string]$Folder,
        [Parameter()][object]$Broker,
        [Parameter()][bool]$DoPublish = $false,
        [Parameter()][string]$PreparedOverrideFile,
        [Parameter()][bool]$SkipImportTests = $false
    )

    Remove-OldLogs
    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) { throw "Priečinok makléra neexistuje: $Folder" }
    if ($Broker) {
        $errors = @(Test-FieldValues $Broker)
        if ($errors.Count -gt 0) { throw ($errors -join [Environment]::NewLine) }
        $script:LastOverrideFile = Write-BrokerOverride $Broker
    } elseif ($PreparedOverrideFile) {
        if (-not (Test-Path -LiteralPath $PreparedOverrideFile -PathType Leaf)) { throw "Override súbor neexistuje: $PreparedOverrideFile" }
        $script:LastOverrideFile = $PreparedOverrideFile
    } else {
        $script:LastOverrideFile = $null
    }

    $node = Get-NodeExe
    $npm = Get-NpmExe
    try {
        $importArgs = @('scripts/import-broker.mjs', '--folder', $Folder, '--yes-update')
        if ($script:LastOverrideFile) { $importArgs += @('--override', $script:LastOverrideFile) }
        if ($SkipImportTests) { $importArgs += '--skip-tests' }
        Invoke-ProjectCommand $node $importArgs | Out-Null
        Invoke-ProjectCommand $npm @('run', 'build:github-pages') | Out-Null

        if ($script:LastOverrideFile -and -not $PreparedOverrideFile -and (Test-Path -LiteralPath $script:LastOverrideFile)) {
            Remove-Item -LiteralPath $script:LastOverrideFile -Force
            Write-Log "Odstránený úspešný dočasný override: $script:LastOverrideFile"
            $script:LastOverrideFile = $null
        }

        if ($DoPublish) {
            $slug = Get-ResultSlug $Folder $script:LastOverrideFile
            $displayName = ''
            try { $displayName = [string](Get-BrokerFromCanonicalJson -RepoRoot $ProjectRoot -Slug $slug).displayName } catch {}
            if (-not $displayName -and $Broker -and $Broker.displayName) { $displayName = [string]$Broker.displayName }
            if (-not $displayName) { $displayName = $slug }
            return (Invoke-IsolatedPublish -Slug $slug -DisplayName $displayName)
        }
        return $false
    } catch {
        if ($script:LastOverrideFile) { Write-Log "Dočasný override ponechaný pre diagnostiku: $script:LastOverrideFile" }
        throw
    }
}

function Get-GitPorcelain {
    $out = Invoke-ProjectCommand 'git.exe' @('-c', 'core.quotepath=false', 'status', '--porcelain')
    if (-not $out) { return @() }
    return @($out -split "`r?`n" | Where-Object { $_.Trim() })
}

function Get-CurrentGitBranch {
    try {
        return (Invoke-ProjectCommand 'git.exe' @('branch', '--show-current')).Trim()
    } catch {
        return ''
    }
}

function Get-PublishAllowedPaths {
    param([Parameter(Mandatory)][string]$Slug)
    return @(
        "data/brokers/$Slug.json",
        "data/status/$Slug.json",
        "assets/brokers/$Slug/photo.jpg"
    )
}

function Get-PublishAllowedPathsForSlugs {
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Slugs)
    $paths = New-Object 'System.Collections.Generic.List[string]'
    foreach ($slug in $Slugs) {
        foreach ($path in (Get-PublishAllowedPaths $slug)) { [void]$paths.Add($path) }
    }
    return $paths.ToArray()
}

function Get-PublicBrokerUrl {
    param([Parameter(Mandatory)][string]$Slug)
    return "https://kvraniak29-blip.github.io/wfm-digital-cards/$Slug/"
}

function Get-PublishPlan {
    param([Parameter(Mandatory)][string]$Slug)
    $paths = Get-PublishAllowedPaths $Slug
    foreach ($relative in $paths) {
        $file = Join-Path $ProjectRoot ($relative -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Publikačný súbor neexistuje: $relative" }
    }
    return [pscustomobject]@{
        slug = $Slug
        publicUrl = Get-PublicBrokerUrl $Slug
        allowedPaths = $paths
    }
}

function Assert-PublishPathsOnly {
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [string]$Slug,
        [string[]]$Slugs
    )

    if (-not $Slugs -or $Slugs.Count -eq 0) { $Slugs = @($Slug) }
    $allowed = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($path in (Get-PublishAllowedPathsForSlugs $Slugs)) { [void]$allowed.Add($path) }
    $status = Invoke-CommandInDirectory $RepoRoot 'git.exe' @('-c', 'core.quotepath=false', 'status', '--porcelain=v1', '--untracked-files=all')
    $lines = @($status -split "`r?`n" | Where-Object { $_.Trim() })
    foreach ($line in $lines) {
        $relative = $line.Substring(3).Trim().Replace('\','/')
        if ($relative -match ' -> ') { $relative = ($relative -split ' -> ')[1] }
        if (-not $allowed.Contains($relative)) {
            throw "Publikačný worktree obsahuje nepovolenú cestu: $relative"
        }
    }
}

function Assert-PublishDiffOnly {
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string[]]$Slugs,
        [switch]$Cached
    )

    $allowed = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($path in (Get-PublishAllowedPathsForSlugs $Slugs)) { [void]$allowed.Add($path) }
    $args = @('-c', 'core.quotepath=false', 'diff', '--name-status')
    if ($Cached) { $args = @('-c', 'core.quotepath=false', 'diff', '--cached', '--name-status') }
    $diff = Invoke-CommandInDirectory $RepoRoot 'git.exe' $args
    $lines = @($diff -split "`r?`n" | Where-Object { $_.Trim() })
    foreach ($line in $lines) {
        $parts = @($line -split "\s+" | Where-Object { $_ })
        $relative = $parts[$parts.Count - 1].Trim().Replace('\','/')
        if (-not $allowed.Contains($relative)) {
            throw "Git diff obsahuje nepovolenú cestu: $relative"
        }
    }
}

function Copy-PublishFilesToWorktree {
    param(
        [Parameter(Mandatory)][string]$Slug,
        [Parameter(Mandatory)][string]$DestinationRoot
    )

    foreach ($relative in (Get-PublishAllowedPaths $Slug)) {
        $source = Join-Path $ProjectRoot ($relative -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        $destination = Join-Path $DestinationRoot ($relative -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        $destinationFolder = Split-Path -Parent $destination
        New-Item -ItemType Directory -Path $destinationFolder -Force | Out-Null
        Copy-Item -LiteralPath $source -Destination $destination -Force
    }
}

function Invoke-BatchBrokerTool {
    param(
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [Parameter(Mandatory)][string[]]$Arguments
    )
    $json = Invoke-CommandInDirectory $WorkingDirectory (Get-NodeExe) (@('scripts/batch-brokers.mjs') + $Arguments)
    return ($json | ConvertFrom-Json)
}

function Get-BatchScan {
    param([Parameter(Mandatory)][string]$Folder)
    return Invoke-BatchBrokerTool -WorkingDirectory $ProjectRoot -Arguments @('scan', '--folder', $Folder)
}

function Get-BatchScanCounts {
    param([Parameter(Mandatory)]$Scan)
    return [pscustomobject]@{
        total = [int]$Scan.total
        new = [int]$Scan.new
        updated = [int]$Scan.updated
        skipped = [int]$Scan.upToDate
        invalid = [int]$Scan.invalid
        broken = [int]$Scan.broken
        publishable = [int]$Scan.publishable
        baseSha = [string]$Scan.baseSha
        planHash = [string]$Scan.planHash
        brokers = @($Scan.brokers)
    }
}

function New-BatchNoOpResult {
    param(
        [Parameter(Mandatory)]$Scan,
        [string]$Phase = 'PREFLIGHT',
        [string]$PreviousBaseSha = '',
        [string]$PreviousPlanHash = ''
    )
    $counts = Get-BatchScanCounts -Scan $Scan
    return [pscustomobject]@{
        status = 'PASS'
        published = $false
        message = 'Všetci makléri sú už publikovaní a aktuálni.'
        phase = $Phase
        publishBranch = ''
        prNumber = ''
        prUrl = ''
        headSha = ''
        mergeSha = ''
        workflowRunUrl = ''
        brokers = @()
        total = $counts.total
        new = $counts.new
        updated = $counts.updated
        skipped = $counts.skipped
        invalid = $counts.invalid
        broken = $counts.broken
        publishable = $counts.publishable
        publishedCount = 0
        baseSha = $counts.baseSha
        planHash = $counts.planHash
        previousBaseSha = $PreviousBaseSha
        previousPlanHash = $PreviousPlanHash
    }
}

function New-BatchRescanRequiredResult {
    param(
        [Parameter(Mandatory)]$Scan,
        [string]$PreviousBaseSha = '',
        [string]$PreviousPlanHash = ''
    )
    $counts = Get-BatchScanCounts -Scan $Scan
    return [pscustomobject]@{
        status = 'RESCAN_REQUIRED'
        published = $false
        message = 'Stav origin/main sa zmenil. Batch plán bol obnovený.'
        phase = 'PREFLIGHT_REFRESH'
        publishBranch = ''
        prNumber = ''
        prUrl = ''
        headSha = ''
        mergeSha = ''
        workflowRunUrl = ''
        brokers = @($Scan.brokers)
        total = $counts.total
        new = $counts.new
        updated = $counts.updated
        skipped = $counts.skipped
        invalid = $counts.invalid
        broken = $counts.broken
        publishable = $counts.publishable
        publishedCount = 0
        baseSha = $counts.baseSha
        planHash = $counts.planHash
        previousBaseSha = $PreviousBaseSha
        previousPlanHash = $PreviousPlanHash
    }
}

function Get-BatchPublishItems {
    param(
        [Parameter(Mandatory)]$Scan,
        [bool]$SkipInvalid = $false
    )
    $invalid = @($Scan.brokers | Where-Object { $_.classification -eq 'INVALID' })
    if ($invalid.Count -gt 0 -and -not $SkipInvalid) {
        throw "Hromadné publikovanie bolo zastavené. Opravte $($invalid.Count) chybný priečinok."
    }
    return @($Scan.brokers | Where-Object { $_.classification -eq 'NOT_PUBLISHED' -or $_.classification -eq 'PUBLISHED_OUTDATED' -or $_.classification -eq 'PUBLISHED_BROKEN' })
}

function Test-BuildContainsBrokers {
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string[]]$Slugs
    )
    foreach ($slug in $Slugs) { Test-BuildContainsBroker -RepoRoot $RepoRoot -Slug $slug }
}

function Test-PublicCards {
    param([Parameter(Mandatory)][string[]]$Slugs)
    foreach ($slug in $Slugs) { Test-PublicCard -Slug $slug }
}

function Get-BrokerFromCanonicalJson {
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$Slug
    )
    $file = Join-Path $RepoRoot "data\brokers\$Slug.json"
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Broker JSON neexistuje: $file" }
    return (Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Test-BuildContainsBroker {
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$Slug
    )

    $broker = Get-BrokerFromCanonicalJson -RepoRoot $RepoRoot -Slug $Slug
    $htmlFile = Join-Path $RepoRoot "dist\$Slug\index.html"
    $photoFile = Join-Path $RepoRoot "dist\$Slug\photo.jpg"
    $vcfFile = Join-Path $RepoRoot "dist\$Slug\$Slug.vcf"
    $qrFile = Join-Path $RepoRoot "dist\$Slug\qr.png"
    foreach ($file in @($htmlFile, $photoFile, $vcfFile, $qrFile)) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Build neobsahuje očakávaný súbor: $file" }
    }
    $html = Get-Content -LiteralPath $htmlFile -Raw -Encoding UTF8
    foreach ($value in @($broker.displayName, $broker.title, $broker.phoneE164, $broker.email, $broker.website)) {
        if ($value -and -not $html.Contains([string]$value)) { throw "HTML neobsahuje hodnotu: $value" }
    }
    $position = if ($broker.photoPosition) { [string]$broker.photoPosition } else { '50% 50%' }
    if (-not $html.Contains("object-position: $position;")) { throw "HTML nepoužíva photoPosition z JSON: $position" }
    $vcf = Get-Content -LiteralPath $vcfFile -Raw -Encoding UTF8
    if (-not $vcf.Contains('PHOTO;ENCODING=b;TYPE=JPEG:')) { throw 'VCF neobsahuje JPEG PHOTO.' }
    $photoBytes = [System.IO.File]::ReadAllBytes($photoFile)
    if ($photoBytes.Length -lt 2 -or $photoBytes[0] -ne 0xFF -or $photoBytes[1] -ne 0xD8) { throw 'Fotografia v builde nie je JPEG.' }
    $qrBytes = [System.IO.File]::ReadAllBytes($qrFile)
    if ($qrBytes.Length -lt 2 -or $qrBytes[0] -ne 0x89 -or $qrBytes[1] -ne 0x50) { throw 'QR v builde nie je PNG.' }
}

function Wait-GitHubChecks {
    param(
        [Parameter(Mandatory)][string]$PrNumber,
        [Parameter(Mandatory)][string]$HeadSha,
        [string[]]$Required = @('build', 'windows-generator-smoke'),
        [int]$Attempts = 90
    )

    for ($i = 0; $i -lt $Attempts; $i++) {
        $json = Invoke-ProjectCommand 'gh.exe' @('pr', 'view', $PrNumber, '--json', 'headRefOid,statusCheckRollup,url')
        $view = $json | ConvertFrom-Json
        if ($view.headRefOid -ne $HeadSha) { throw "PR head SHA sa zmenil: $($view.headRefOid)" }
        $pending = @()
        foreach ($name in $Required) {
            $check = @($view.statusCheckRollup | Where-Object { $_.name -eq $name } | Select-Object -First 1)
            if (-not $check) { $pending += $name; continue }
            if ($check.conclusion -eq 'FAILURE' -or $check.conclusion -eq 'CANCELLED' -or $check.conclusion -eq 'TIMED_OUT') {
                throw "GitHub check zlyhal: $name $($check.conclusion) $($check.detailsUrl)"
            }
            if ($check.status -ne 'COMPLETED' -or $check.conclusion -ne 'SUCCESS') { $pending += $name }
        }
        if ($pending.Count -eq 0) { return $view }
        Start-Sleep -Seconds 10
    }
    throw 'GitHub checks nedokončili v časovom limite.'
}

function Wait-MainWorkflow {
    param(
        [Parameter(Mandatory)][string]$MergeSha,
        [int]$Attempts = 90
    )

    for ($i = 0; $i -lt $Attempts; $i++) {
        $listJson = Invoke-ProjectCommand 'gh.exe' @('run', 'list', '--branch', 'main', '--commit', $MergeSha, '--limit', '5', '--json', 'databaseId,status,conclusion,url')
        $run = @($listJson | ConvertFrom-Json | Select-Object -First 1)
        if ($run) {
            $viewJson = Invoke-ProjectCommand 'gh.exe' @('run', 'view', [string]$run.databaseId, '--json', 'status,conclusion,jobs,url')
            $view = $viewJson | ConvertFrom-Json
            if ($view.status -eq 'completed') {
                if ($view.conclusion -ne 'success') { throw "Main workflow zlyhal: $($view.conclusion) $($view.url)" }
                foreach ($name in @('build', 'windows-generator-smoke', 'deploy')) {
                    $job = @($view.jobs | Where-Object { $_.name -eq $name } | Select-Object -First 1)
                    if (-not $job -or $job.conclusion -ne 'success') { throw "Main workflow job nie je SUCCESS: $name" }
                }
                return $view
            }
        }
        Start-Sleep -Seconds 10
    }
    throw 'Main workflow nedokončil v časovom limite.'
}

function Test-PublicCard {
    param([Parameter(Mandatory)][string]$Slug)
    $url = Get-PublicBrokerUrl $Slug
    $response = Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 20
    if ($response.StatusCode -ne 200) { throw "Verejná vizitka nevrátila HTTP 200: $($response.StatusCode)" }
    foreach ($suffix in @('photo.jpg', "$Slug.vcf", 'qr.png')) {
        $asset = Invoke-WebRequest -UseBasicParsing -Uri ($url + $suffix) -TimeoutSec 20
        if ($asset.StatusCode -ne 200) { throw "Verejný súbor nevrátil HTTP 200: $suffix $($asset.StatusCode)" }
    }
}

function Test-PublicUrlAvailable {
    param([Parameter(Mandatory)][string]$Slug)
    $url = Get-PublicBrokerUrl $Slug
    try {
        $response = Invoke-WebRequest -UseBasicParsing -Method Head -Uri $url -TimeoutSec 10
        return [pscustomobject]@{ StatusCode = [int]$response.StatusCode; Url = $url }
    } catch {
        $statusCode = 0
        if ($_.Exception.Response -and $_.Exception.Response.StatusCode) { $statusCode = [int]$_.Exception.Response.StatusCode }
        return [pscustomobject]@{ StatusCode = $statusCode; Url = $url }
    }
}

function Get-PublicPreviewMessage {
    param(
        [Parameter(Mandatory)][int]$StatusCode,
        [Parameter(Mandatory)][string]$Url
    )
    if ($StatusCode -eq 200) { return "PASS Verejná vizitka: $Url" }
    if ($StatusCode -eq 404) { return 'Vizitka zatiaľ nie je publikovaná.' }
    return "FAIL Verejná URL nevrátila HTTP 200. Status=$StatusCode"
}

function Invoke-IsolatedPublishCore {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Items,
        [Parameter(Mandatory)][string]$Mode,
        [string]$SourceParentFolder
    )

    $phase = 'PREFLIGHT'
    $worktree = $null
    $publishBranch = $null
    $prNumber = ''
    $prUrl = ''
    $headSha = ''
    $mergeSha = ''
    $workflowUrl = ''
    $itemsList = @($Items)
    if ($itemsList.Count -eq 0) { throw 'Nie je čo publikovať.' }
    $slugs = @($itemsList | ForEach-Object { [string]$_.slug })
    $isBatch = $Mode -eq 'BATCH'
    $beforeStatus = (Invoke-ProjectCommand 'git.exe' @('-c', 'core.quotepath=false', 'status', '--porcelain=v1'))
    $beforeBranch = Get-CurrentGitBranch
    Write-Log "PUBLISH mode=$Mode originalBranch=$beforeBranch slugs=$($slugs -join ',')"
    Write-Log "PUBLISH originalStatus=$beforeStatus"
    try {
        $plans = @()
        if (-not $isBatch) {
            foreach ($item in $itemsList) { $plans += Get-PublishPlan ([string]$item.slug) }
        }
        foreach ($tool in @('git.exe', 'gh.exe', (Get-NodeExe), (Get-NpmExe))) {
            Get-Command $tool -ErrorAction Stop | Out-Null
        }

        $phase = 'WORKTREE'
        Invoke-ProjectCommand 'git.exe' @('fetch', 'origin', 'main') | Out-Null
        $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $branchPart = if ($isBatch) { "batch" } else { ($slugs[0] -replace '[^a-zA-Z0-9-]', '-') }
        $publishBranch = "publish/$branchPart-$timestamp"
        $worktreeRoot = Join-Path $ProjectRoot 'work\publish-worktrees'
        New-Item -ItemType Directory -Path $worktreeRoot -Force | Out-Null
        $worktree = Join-Path $worktreeRoot "$branchPart-$timestamp"
        Invoke-ProjectCommand 'git.exe' @('worktree', 'add', $worktree, 'origin/main') | Out-Null
        Invoke-CommandInDirectory $worktree 'git.exe' @('switch', '-c', $publishBranch) | Out-Null
        if ($isBatch) {
            $phase = 'IMPORT'
            if (-not $SourceParentFolder) { throw 'Batch publish nemá zdrojový nadradený priečinok.' }
            Invoke-BatchBrokerTool -WorkingDirectory $worktree -Arguments @('import', '--folder', $SourceParentFolder, '--slugs', ($slugs -join ',')) | Out-Null
        } else {
            Copy-PublishFilesToWorktree -Slug $slugs[0] -DestinationRoot $worktree
        }
        Assert-PublishPathsOnly -RepoRoot $worktree -Slugs $slugs

        $phase = 'VALIDATE'
        Invoke-CommandInDirectory $worktree (Get-NpmExe) @('ci') | Out-Null
        Invoke-CommandInDirectory $worktree (Get-NpmExe) @('run', 'validate') | Out-Null
        $phase = 'TEST'
        Invoke-CommandInDirectory $worktree (Get-NpmExe) @('test') | Out-Null
        $phase = 'BUILD'
        Invoke-CommandInDirectory $worktree (Get-NpmExe) @('run', 'build:github-pages') | Out-Null
        Test-BuildContainsBrokers -RepoRoot $worktree -Slugs $slugs

        $phase = 'COMMIT'
        $addArgs = @('add', '--') + (Get-PublishAllowedPathsForSlugs $slugs)
        Invoke-CommandInDirectory $worktree 'git.exe' $addArgs | Out-Null
        Assert-PublishPathsOnly -RepoRoot $worktree -Slugs $slugs
        Assert-PublishDiffOnly -RepoRoot $worktree -Slugs $slugs -Cached
        $pending = Invoke-CommandInDirectory $worktree 'git.exe' @('-c', 'core.quotepath=false', 'status', '--porcelain=v1')
        if (-not $pending.Trim()) { throw 'Publikovanie nemá žiadne zmeny na commit.' }
        $commitMessage = if ($isBatch) { 'Publish WFM broker batch' } else { "Publish $([string]$itemsList[0].displayName) digital card" }
        Invoke-CommandInDirectory $worktree 'git.exe' @('commit', '-m', $commitMessage) | Out-Null
        $headSha = (Invoke-CommandInDirectory $worktree 'git.exe' @('rev-parse', 'HEAD')).Trim()

        $phase = 'PUSH'
        Invoke-CommandInDirectory $worktree 'git.exe' @('push', '-u', 'origin', $publishBranch) | Out-Null

        $phase = 'PR'
        if ($isBatch) {
            $rows = @('| Maklér | Slug | Typ |', '| --- | --- | --- |')
            foreach ($item in $itemsList) {
                $type = if ($item.classification -eq 'NOT_PUBLISHED') { 'NEW' } elseif ($item.classification -eq 'PUBLISHED_OUTDATED') { 'UPDATE' } else { 'REPAIR' }
                $rows += "| $($item.displayName) | $($item.slug) | $type |"
            }
            $body = @(
                "Hromadné publikovanie pripravených WFM maklérov.",
                "",
                ($rows -join [Environment]::NewLine),
                "",
                "New: $(@($itemsList | Where-Object { $_.classification -eq 'NOT_PUBLISHED' }).Count)",
                "Updated: $(@($itemsList | Where-Object { $_.classification -eq 'PUBLISHED_OUTDATED' }).Count)",
                "Skipped: automaticky preskočené v preflight",
                "Invalid: 0 v publikovanom batchi",
                "",
                "validate: PASS",
                "npm test: PASS",
                "build: PASS"
            ) -join [Environment]::NewLine
            $title = 'Publish prepared WFM broker batch'
        } else {
            $slug = $slugs[0]
            $body = @(
                "Slug: $slug",
                "Verejná URL: $((Get-PublicBrokerUrl $slug))",
                "photoPosition: $((Get-BrokerFromCanonicalJson -RepoRoot $worktree -Slug $slug).photoPosition)",
                "validate/test/build: PASS",
                "Publikované cesty:",
                "- data/brokers/$slug.json",
                "- data/status/$slug.json",
                "- assets/brokers/$slug/photo.jpg"
            ) -join [Environment]::NewLine
            $title = "Publish $([string]$itemsList[0].displayName) digital card"
        }
        $prOutput = Invoke-CommandInDirectory $worktree 'gh.exe' @('pr', 'create', '--base', 'main', '--head', $publishBranch, '--title', $title, '--body', $body)
        $prUrl = ($prOutput -split "`r?`n" | Where-Object { $_ -match '^https://github.com/' } | Select-Object -First 1).Trim()
        if (-not $prUrl) { throw 'GitHub PR URL nebola vytvorená.' }
        $prNumber = [regex]::Match($prUrl, '/pull/(\d+)').Groups[1].Value

        $phase = 'CHECKS'
        Wait-GitHubChecks -PrNumber $prNumber -HeadSha $headSha | Out-Null

        $phase = 'MERGE'
        $viewJson = Invoke-CommandInDirectory $worktree 'gh.exe' @('pr', 'view', $prNumber, '--json', 'headRefOid')
        $view = $viewJson | ConvertFrom-Json
        if ($view.headRefOid -ne $headSha) { throw "PR head SHA sa pred merge zmenil: $($view.headRefOid)" }
        Assert-PublishDiffOnly -RepoRoot $worktree -Slugs $slugs -Cached
        Invoke-CommandInDirectory $worktree 'gh.exe' @('pr', 'merge', $prNumber, '--merge') | Out-Null
        $mergedJson = Invoke-CommandInDirectory $worktree 'gh.exe' @('pr', 'view', $prNumber, '--json', 'mergeCommit,state,mergedAt,url')
        $merged = $mergedJson | ConvertFrom-Json
        if ($merged.state -ne 'MERGED' -or -not $merged.mergeCommit.oid) { throw 'PR nebol zlúčený.' }
        $mergeSha = [string]$merged.mergeCommit.oid

        $phase = 'DEPLOY'
        $workflow = Wait-MainWorkflow -MergeSha $mergeSha
        $workflowUrl = [string]$workflow.url

        $phase = 'VERIFY'
        Test-PublicCards -Slugs $slugs

        return [pscustomobject]@{
            status = 'PASS'
            published = $true
            message = if ($isBatch) { 'Hromadné publikovanie bolo úspešne dokončené.' } else { 'Vizitka bola úspešne publikovaná.' }
            slug = if ($isBatch) { '' } else { $slugs[0] }
            publicUrl = if ($isBatch) { '' } else { Get-PublicBrokerUrl $slugs[0] }
            publishBranch = $publishBranch
            prNumber = $prNumber
            prUrl = $prUrl
            headSha = $headSha
            mergeSha = $mergeSha
            workflowRunUrl = $workflowUrl
            brokers = @($itemsList)
        }
    } catch {
        $detail = [string]$_.Exception.Message
        throw "[PUBLISH_PHASE=$phase] $detail"
    } finally {
        if ($worktree -and (Test-Path -LiteralPath $worktree)) {
            try { Invoke-ProjectCommand 'git.exe' @('worktree', 'remove', '--force', $worktree) | Out-Null } catch { Write-Log "WARN worktree remove zlyhal: $($_.Exception.Message)" }
        }
        if ($publishBranch) {
            try { Invoke-ProjectCommand 'git.exe' @('branch', '-D', $publishBranch) | Out-Null } catch {}
        }
        $afterStatus = (Invoke-ProjectCommand 'git.exe' @('-c', 'core.quotepath=false', 'status', '--porcelain=v1'))
        if ($afterStatus -ne $beforeStatus) {
            Write-Log "WARN Stav pôvodného repozitára sa zmenil počas publish kroku."
            Write-Log "BEFORE: $beforeStatus"
            Write-Log "AFTER: $afterStatus"
        }
    }
}

function Invoke-IsolatedPublish {
    param(
        [Parameter(Mandatory)][string]$Slug,
        [Parameter(Mandatory)][string]$DisplayName
    )
    $item = [pscustomobject]@{
        slug = $Slug
        displayName = $DisplayName
        classification = 'SINGLE'
    }
    return Invoke-IsolatedPublishCore -Items @($item) -Mode 'SINGLE'
}

function Invoke-IsolatedBatchPublish {
    param(
        [Parameter(Mandatory)][string]$Folder,
        [bool]$SkipInvalid = $false,
        [string]$ExpectedBaseSha = '',
        [string]$ExpectedPlanHash = ''
    )
    $scan = Get-BatchScan $Folder
    $items = @(Get-BatchPublishItems -Scan $scan -SkipInvalid $SkipInvalid)
    $planChanged = $false
    if ($ExpectedBaseSha -and $ExpectedBaseSha -ne [string]$scan.baseSha) { $planChanged = $true }
    if ($ExpectedPlanHash -and $ExpectedPlanHash -ne [string]$scan.planHash) { $planChanged = $true }
    if ($items.Count -eq 0) {
        $phase = if ($planChanged) { 'PREFLIGHT_REFRESH' } else { 'PREFLIGHT' }
        return New-BatchNoOpResult -Scan $scan -Phase $phase -PreviousBaseSha $ExpectedBaseSha -PreviousPlanHash $ExpectedPlanHash
    }
    if ($planChanged) {
        return New-BatchRescanRequiredResult -Scan $scan -PreviousBaseSha $ExpectedBaseSha -PreviousPlanHash $ExpectedPlanHash
    }
    return Invoke-IsolatedPublishCore -Items $items -Mode 'BATCH' -SourceParentFolder $Folder
}

function Test-PortOpen {
    param([int]$Port)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne(300)) { return $false }
        $client.EndConnect($iar)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Invoke-HttpWait {
    param([string]$Url)
    for ($i = 0; $i -lt 40; $i++) {
        try {
            $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 2
            if ($response.StatusCode -eq 200) { return }
        } catch {}
        Start-Sleep -Milliseconds 500
    }
    throw "Lokálny HTTP server neodpovedá: $Url"
}

function Start-LocalPreview {
    param([string]$Slug)
    $manifest = Join-Path $ProjectRoot 'dist\manifest.json'
    if (-not (Test-Path -LiteralPath $manifest)) {
        Invoke-ProjectCommand (Get-NpmExe) @('run', 'build:github-pages') | Out-Null
    }

    if (-not (Test-PortOpen 4173)) {
        $node = Get-NodeExe
        $script = Join-Path $ProjectRoot 'scripts\serve.mjs'
        $script:PreviewServerProcess = Start-Process -FilePath $node -ArgumentList @($script) -WorkingDirectory $ProjectRoot -WindowStyle Hidden -PassThru
    }

    Invoke-HttpWait 'http://127.0.0.1:4173/wfm-digital-cards/'
    $target = 'http://127.0.0.1:4173/wfm-digital-cards/'
    if ($Slug) { $target = "http://127.0.0.1:4173/wfm-digital-cards/$Slug/" }
    Invoke-HttpWait $target
    Start-Process $target
    return $target
}


function Start-PhotoReviewServer {
    param([string]$Folder)
    if (-not $Folder -or -not (Test-Path -LiteralPath $Folder -PathType Container)) {
        throw 'Priečinok s maklérmi neexistuje.'
    }
    if ($script:PhotoReviewServerProcess -and -not $script:PhotoReviewServerProcess.HasExited) {
        try { $script:PhotoReviewServerProcess.Kill() } catch {}
        $script:PhotoReviewServerProcess = $null
    }
    $node = Get-NodeExe
    $serverScript = Join-Path $ProjectRoot 'scripts\photo-review-server.mjs'
    if (-not (Test-Path -LiteralPath $serverScript -PathType Leaf)) { throw "Photo review server neexistuje: $serverScript" }
    $reviewDir = Join-Path $ProjectRoot 'outputs\photo-review'
    $readyDir = Join-Path $ProjectRoot 'work\photo-review-server'
    New-Item -ItemType Directory -Force -Path $readyDir | Out-Null
    $readyFile = Join-Path $readyDir ('ready-{0}.json' -f ([Guid]::NewGuid().ToString('N')))
    $args = @($serverScript, '--folder', $Folder, '--review', $reviewDir, '--port', '4174', '--result-file', $readyFile)
    $script:PhotoReviewServerProcess = Start-Process -FilePath $node -ArgumentList $args -WorkingDirectory $ProjectRoot -WindowStyle Hidden -PassThru
    for ($i = 0; $i -lt 60; $i++) {
        if ($script:PhotoReviewServerProcess.HasExited) { throw 'Photo review server sa ukončil pred spustením.' }
        if (Test-Path -LiteralPath $readyFile -PathType Leaf) { break }
        Start-Sleep -Milliseconds 500
    }
    if (-not (Test-Path -LiteralPath $readyFile -PathType Leaf)) { throw 'Photo review server nevytvoril ready súbor v časovom limite.' }
    $ready = Get-Content -LiteralPath $readyFile -Raw | ConvertFrom-Json
    if ($ready.status -ne 'PASS' -or -not $ready.url) { throw 'Photo review server nevrátil platnú localhost URL.' }
    Invoke-HttpWait ([string]$ready.url)
    Start-Process ([string]$ready.url)
    return [string]$ready.url
}
function Start-Gui {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'WFM Reality - generátor digitálnych vizitiek'
    $form.MinimumSize = New-Object System.Drawing.Size(1040, 760)
    $form.Size = New-Object System.Drawing.Size(1180, 820)
    $form.StartPosition = 'CenterScreen'
    $form.AutoScroll = $true

    $toolTip = New-Object System.Windows.Forms.ToolTip
    $rootLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $rootLayout.Dock = 'Fill'
    $rootLayout.ColumnCount = 2
    $rootLayout.RowCount = 1
    [void]$rootLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 42)))
    [void]$rootLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 58)))
    $form.Controls.Add($rootLayout)

    $left = New-Object System.Windows.Forms.TableLayoutPanel
    $left.Dock = 'Fill'
    $left.RowCount = 5
    $left.ColumnCount = 1
    $left.Padding = New-Object System.Windows.Forms.Padding(12)
    $left.AutoScroll = $true
    [void]$rootLayout.Controls.Add($left, 0, 0)

    $right = New-Object System.Windows.Forms.TableLayoutPanel
    $right.Dock = 'Fill'
    $right.RowCount = 5
    $right.ColumnCount = 1
    $right.Padding = New-Object System.Windows.Forms.Padding(12)
    $right.AutoScroll = $true
    [void]$rootLayout.Controls.Add($right, 1, 0)

    function Add-Group {
        param($Parent, [string]$Text, [int]$Height)
        $group = New-Object System.Windows.Forms.GroupBox
        $group.Text = $Text
        $group.Dock = 'Top'
        $group.Height = $Height
        $group.Padding = New-Object System.Windows.Forms.Padding(12)
        [void]$Parent.Controls.Add($group)
        return $group
    }

    $folderGroup = Add-Group $left 'Výber priečinka' 120
    $pathBox = New-Object System.Windows.Forms.TextBox
    $pathBox.Anchor = 'Left,Top,Right'
    $pathBox.Left = 14; $pathBox.Top = 28; $pathBox.Width = 330
    $folderGroup.Controls.Add($pathBox)
    $choose = New-Object System.Windows.Forms.Button
    $choose.Text = 'Vybrať priečinok makléra'
    $choose.Anchor = 'Top,Right'
    $choose.Left = 355; $choose.Top = 26; $choose.Width = 170
    $folderGroup.Controls.Add($choose)
    $reload = New-Object System.Windows.Forms.Button
    $reload.Text = 'Načítať a skontrolovať'
    $reload.Left = 14; $reload.Top = 62; $reload.Width = 170
    $folderGroup.Controls.Add($reload)

    $batchGroup = Add-Group $left 'Hromadné spracovanie' 335
    $batchPath = New-Object System.Windows.Forms.TextBox
    $batchPath.Anchor = 'Left,Top,Right'
    $batchPath.Left = 14; $batchPath.Top = 28; $batchPath.Width = 330
    $batchGroup.Controls.Add($batchPath)
    $batchChoose = New-Object System.Windows.Forms.Button
    $batchChoose.Text = 'Vybrať priečinok s maklérmi'
    $batchChoose.Anchor = 'Top,Right'
    $batchChoose.Left = 355; $batchChoose.Top = 26; $batchChoose.Width = 190
    $batchGroup.Controls.Add($batchChoose)
    $batchScan = New-Object System.Windows.Forms.Button
    $batchScan.Text = 'Skontrolovať všetkých'
    $batchScan.Left = 14; $batchScan.Top = 62; $batchScan.Width = 160
    $batchGroup.Controls.Add($batchScan)
    $batchPublish = New-Object System.Windows.Forms.Button
    $batchPublish.Text = 'Vygenerovať a publikovať všetkých pripravených'
    $batchPublish.Left = 185; $batchPublish.Top = 62; $batchPublish.Width = 310
    $batchPublish.Enabled = $false
    $batchGroup.Controls.Add($batchPublish)
    $batchSkipInvalid = New-Object System.Windows.Forms.CheckBox
    $batchSkipInvalid.Text = 'Preskočiť chybné priečinky a pokračovať'
    $batchSkipInvalid.Left = 14; $batchSkipInvalid.Top = 96; $batchSkipInvalid.Width = 300
    $batchSkipInvalid.Checked = $false
    $batchGroup.Controls.Add($batchSkipInvalid)
    $batchCalibrate = New-Object System.Windows.Forms.Button
    $batchCalibrate.Text = 'Skontrolovať zarovnanie fotografií'
    $batchCalibrate.Left = 14; $batchCalibrate.Top = 126; $batchCalibrate.Width = 250
    $toolTip.SetToolTip($batchCalibrate, 'Read-only kalibrácia: vypočíta CURRENT/SUGGESTED bez zápisu do broker.json.')
    $batchGroup.Controls.Add($batchCalibrate)
    $batchPreview = New-Object System.Windows.Forms.Button
    $batchPreview.Text = 'Otvoriť hromadný lokálny náhľad'
    $batchPreview.Left = 275; $batchPreview.Top = 126; $batchPreview.Width = 265
    $batchGroup.Controls.Add($batchPreview)
    $batchGrid = New-Object System.Windows.Forms.DataGridView
    $batchGrid.Left = 14; $batchGrid.Top = 160; $batchGrid.Width = 525; $batchGrid.Height = 112
    $batchGrid.Anchor = 'Left,Top,Right'
    $batchGrid.ReadOnly = $true
    $batchGrid.AllowUserToAddRows = $false
    $batchGrid.AllowUserToDeleteRows = $false
    $batchGrid.RowHeadersVisible = $false
    $batchGrid.SelectionMode = 'FullRowSelect'
    foreach ($name in @('Meno','Slug','Stav','Akcia','Detail','Current','Suggested','Mode','Confidence')) { [void]$batchGrid.Columns.Add($name, $name) }
    $batchGroup.Controls.Add($batchGrid)
    $batchSummary = New-Object System.Windows.Forms.Label
    $batchSummary.Left = 14; $batchSummary.Top = 278; $batchSummary.Width = 525; $batchSummary.Height = 44
    $batchSummary.Text = 'Batch: vyberte nadradený priečinok.'
    $batchGroup.Controls.Add($batchSummary)

    $stateGroup = Add-Group $left 'Stav vstupných súborov' 145
    $stateLabel = New-Object System.Windows.Forms.Label
    $stateLabel.Dock = 'Fill'
    $stateLabel.Text = 'Vyberte priečinok s presne jedným VCF súborom a jednou fotografiou.'
    $stateLabel.AutoSize = $false
    $stateGroup.Controls.Add($stateLabel)

    $photoGroup = Add-Group $left 'Fotografia' 300
    $picture = New-Object System.Windows.Forms.PictureBox
    $picture.Width = 210; $picture.Height = 210; $picture.Left = 18; $picture.Top = 28
    $picture.SizeMode = 'Zoom'
    $picture.BorderStyle = 'FixedSingle'
    $photoGroup.Controls.Add($picture)
    $photoPreview = New-Object System.Windows.Forms.Panel
    $photoPreview.Left = 245; $photoPreview.Top = 30; $photoPreview.Width = 124; $photoPreview.Height = 124
    $photoPreview.BackColor = [System.Drawing.Color]::FromArgb(8, 35, 59)
    $toolTip.SetToolTip($photoPreview, 'Živý kruhový náhľad výrezu použitého na webovej vizitke.')
    $photoGroup.Controls.Add($photoPreview)
    $photoInfo = New-Object System.Windows.Forms.Label
    $photoInfo.Left = 385; $photoInfo.Top = 30; $photoInfo.Width = 180; $photoInfo.Height = 150
    $photoGroup.Controls.Add($photoInfo)
    $autoCenter = New-Object System.Windows.Forms.Button
    $autoCenter.Text = 'Automaticky vycentrovať tvár'
    $autoCenter.Left = 385; $autoCenter.Top = 188; $autoCenter.Width = 180
    $toolTip.SetToolTip($autoCenter, 'Lokálne rozpozná tvár a nastaví photoPosition. Pri manuálnom režime sa najprv opýta.')
    $photoGroup.Controls.Add($autoCenter)
    $resetAuto = New-Object System.Windows.Forms.Button
    $resetAuto.Text = 'Prepočítať automaticky'
    $resetAuto.Left = 385; $resetAuto.Top = 224; $resetAuto.Width = 180
    $toolTip.SetToolTip($resetAuto, 'Vedome prepíše aktuálny výrez novým automatickým návrhom.')
    $photoGroup.Controls.Add($resetAuto)

    $urlGroup = Add-Group $left 'URL a výstup' 170
    $slugLabel = New-Object System.Windows.Forms.Label
    $slugLabel.Left = 14; $slugLabel.Top = 30; $slugLabel.Width = 500; $slugLabel.Height = 28
    $urlGroup.Controls.Add($slugLabel)
    $publicUrlLabel = New-Object System.Windows.Forms.Label
    $publicUrlLabel.Left = 14; $publicUrlLabel.Top = 62; $publicUrlLabel.Width = 500; $publicUrlLabel.Height = 48
    $urlGroup.Controls.Add($publicUrlLabel)
    $localPreview = New-Object System.Windows.Forms.Button
    $localPreview.Text = 'Otvoriť lokálny náhľad'
    $localPreview.Left = 14; $localPreview.Top = 115; $localPreview.Width = 170
    $localPreview.Enabled = $false
    $urlGroup.Controls.Add($localPreview)
    $publicPreview = New-Object System.Windows.Forms.Button
    $publicPreview.Text = 'Otvoriť verejnú vizitku'
    $publicPreview.Left = 200; $publicPreview.Top = 115; $publicPreview.Width = 170
    $publicPreview.Enabled = $false
    $urlGroup.Controls.Add($publicPreview)

    $fields = [ordered]@{}
    $fieldMeta = @(
        @('firstName', 'Meno *', 'Krstné meno makléra.'),
        @('lastName', 'Priezvisko *', 'Priezvisko makléra.'),
        @('displayName', 'Zobrazované meno *', 'Meno zobrazené na vizitke.'),
        @('title', 'Pracovná pozícia *', 'Napríklad Realitný maklér.'),
        @('company', 'Spoločnosť *', 'Firemný názov.'),
        @('phoneDisplay', 'Telefón - zobrazenie', 'Čitateľný zápis telefónu.'),
        @('phoneE164', 'Telefón - medzinárodný formát *', 'Formát +421904882685.'),
        @('email', 'E-mail *', 'Pracovný e-mail.'),
        @('website', 'Web *', 'HTTPS adresa webu.'),
        @('whatsapp', 'WhatsApp *', 'HTTPS adresa wa.me podľa telefónu.')
    )
    $contactGroup = Add-Group $right 'Kontaktné údaje' 395
    $top = 28
    foreach ($meta in $fieldMeta) {
        $label = New-Object System.Windows.Forms.Label
        $label.Text = $meta[1]
        $label.Left = 14; $label.Top = $top + 4; $label.Width = 210
        $contactGroup.Controls.Add($label)
        $box = New-Object System.Windows.Forms.TextBox
        $box.Left = 230; $box.Top = $top; $box.Width = 440; $box.Anchor = 'Left,Top,Right'
        $contactGroup.Controls.Add($box)
        $toolTip.SetToolTip($box, $meta[2])
        $fields[$meta[0]] = $box
        $top += 34
    }

    $socialGroup = Add-Group $right 'Sociálne siete' 118
    foreach ($meta in @(
        @('facebook', 'Facebook', 'Oficiálny firemný Facebook.'),
        @('instagram', 'Instagram', 'Oficiálny firemný Instagram.')
    )) {
        $label = New-Object System.Windows.Forms.Label
        $label.Text = $meta[1]
        $label.Left = 14; $label.Top = 28 + (($fields.Count - 10) * 34); $label.Width = 120
        $socialGroup.Controls.Add($label)
        $box = New-Object System.Windows.Forms.TextBox
        $box.Left = 135; $box.Top = $label.Top - 4; $box.Width = 535; $box.Anchor = 'Left,Top,Right'
        $socialGroup.Controls.Add($box)
        $toolTip.SetToolTip($box, $meta[2])
        $fields[$meta[0]] = $box
    }

    $settingsGroup = Add-Group $right 'Nastavenie fotografie' 285
    foreach ($meta in @(
        @('slug', 'URL identifikátor *', 'Časť adresy bez diakritiky, napríklad jakub-svec.'),
        @('photoPosition', 'Pozícia fotografie *', 'CSS pozícia výrezu, napríklad 50% 50%.'),
        @('photoPositionMode', 'Režim výrezu', 'manual má prednosť pred auto; needs_review znamená ručnú kontrolu.')
    )) {
        $label = New-Object System.Windows.Forms.Label
        $label.Text = $meta[1]
        $label.Left = 14; $label.Top = 28 + (($fields.Count - 12) * 34); $label.Width = 165
        $settingsGroup.Controls.Add($label)
        $box = New-Object System.Windows.Forms.TextBox
        $box.Left = 185; $box.Top = $label.Top - 4; $box.Width = 485; $box.Anchor = 'Left,Top,Right'
        $settingsGroup.Controls.Add($box)
        $toolTip.SetToolTip($box, $meta[2])
        $fields[$meta[0]] = $box
    }

    $photoXLabel = New-Object System.Windows.Forms.Label
    $photoXLabel.Text = 'Horizontálne: 50%'
    $photoXLabel.Left = 14; $photoXLabel.Top = 134; $photoXLabel.Width = 165
    $settingsGroup.Controls.Add($photoXLabel)
    $photoXTrack = New-Object System.Windows.Forms.TrackBar
    $photoXTrack.Left = 185; $photoXTrack.Top = 126; $photoXTrack.Width = 485; $photoXTrack.Minimum = 0; $photoXTrack.Maximum = 100; $photoXTrack.TickFrequency = 10; $photoXTrack.Value = 50
    $toolTip.SetToolTip($photoXTrack, 'Posun výrezu fotografie doľava alebo doprava.')
    $settingsGroup.Controls.Add($photoXTrack)

    $photoYLabel = New-Object System.Windows.Forms.Label
    $photoYLabel.Text = 'Vertikálne: 50%'
    $photoYLabel.Left = 14; $photoYLabel.Top = 189; $photoYLabel.Width = 165
    $settingsGroup.Controls.Add($photoYLabel)
    $photoYTrack = New-Object System.Windows.Forms.TrackBar
    $photoYTrack.Left = 185; $photoYTrack.Top = 181; $photoYTrack.Width = 485; $photoYTrack.Minimum = 0; $photoYTrack.Maximum = 100; $photoYTrack.TickFrequency = 10; $photoYTrack.Value = 50
    $toolTip.SetToolTip($photoYTrack, 'Posun výrezu fotografie hore alebo dole.')
    $settingsGroup.Controls.Add($photoYTrack)

    $publishGroup = Add-Group $right 'Publikovanie' 170
    $generateLocal = New-Object System.Windows.Forms.Button
    $generateLocal.Text = 'Vygenerovať lokálne'
    $generateLocal.Left = 14; $generateLocal.Top = 28; $generateLocal.Width = 170
    $generateLocal.Enabled = $false
    $publishGroup.Controls.Add($generateLocal)
    $generatePublish = New-Object System.Windows.Forms.Button
    $generatePublish.Text = 'Vygenerovať a publikovať'
    $generatePublish.Left = 200; $generatePublish.Top = 28; $generatePublish.Width = 190
    $generatePublish.Enabled = $false
    $publishGroup.Controls.Add($generatePublish)
    $openLog = New-Object System.Windows.Forms.Button
    $openLog.Text = 'Otvoriť log'
    $openLog.Left = 405; $openLog.Top = 28; $openLog.Width = 110
    $publishGroup.Controls.Add($openLog)
    $openOutput = New-Object System.Windows.Forms.Button
    $openOutput.Text = 'Otvoriť priečinok výstupu'
    $openOutput.Left = 530; $openOutput.Top = 28; $openOutput.Width = 160
    $publishGroup.Controls.Add($openOutput)
    $progress = New-Object System.Windows.Forms.ProgressBar
    $progress.Left = 14; $progress.Top = 72; $progress.Width = 675; $progress.Style = 'Continuous'
    $publishGroup.Controls.Add($progress)
    $status = New-Object System.Windows.Forms.Label
    $status.Left = 14; $status.Top = 105; $status.Width = 675; $status.Height = 50
    $status.Text = "Pripravené. Log: $LogFile"
    $publishGroup.Controls.Add($status)

    function Convert-PhotoPositionToPercent {
        param([string]$Value)
        $x = 50
        $y = 50
        $parts = @(([string]$Value).Trim() -split '\s+' | Where-Object { $_ })
        if ($parts.Count -ge 1 -and $parts[0] -match '^([0-9]{1,3})%$') { $x = [Math]::Min(100, [Math]::Max(0, [int]$Matches[1])) }
        if ($parts.Count -ge 2 -and $parts[1] -match '^([0-9]{1,3})%$') { $y = [Math]::Min(100, [Math]::Max(0, [int]$Matches[1])) }
        return [pscustomobject]@{ X = $x; Y = $y }
    }

    function Set-PhotoPositionControls {
        param([string]$Value)
        $position = Convert-PhotoPositionToPercent $Value
        $photoXTrack.Value = $position.X
        $photoYTrack.Value = $position.Y
        $photoXLabel.Text = "Horizontálne: $($position.X)%"
        $photoYLabel.Text = "Vertikálne: $($position.Y)%"
        $photoPreview.Invalidate()
    }

    function Update-PhotoPositionFromSliders {
        $fields['photoPosition'].Text = "$($photoXTrack.Value)% $($photoYTrack.Value)%"
        if ($fields.Contains('photoPositionMode')) { $fields['photoPositionMode'].Text = 'manual' }
        Set-PhotoPositionControls $fields['photoPosition'].Text
    }

    function Update-PhotoInfoText {
        if (-not $script:LastBrokerInfo -or -not $picture.Image) { return }
        $mode = if ($fields.Contains('photoPositionMode')) { [string]$fields['photoPositionMode'].Text } else { 'manual' }
        $photoInfo.Text = "Súbor: $([System.IO.Path]::GetFileName($script:LastBrokerInfo.photo))`nRozmery: $($picture.Image.Width)x$($picture.Image.Height)`nVýrez: $($fields['photoPosition'].Text)`nRežim: $mode`nKruhový náhľad používa rovnaké centrovanie ako web."
    }

    function Apply-AutoPhotoCrop {
        param([bool]$Force)
        if (-not $script:LastBrokerInfo) { return }
        if (-not $Force -and $fields.Contains('photoPositionMode') -and $fields['photoPositionMode'].Text -eq 'manual') {
            $answer = [System.Windows.Forms.MessageBox]::Show('Tento výrez bol manuálne upravený. Prepočítať ho automaticky?', 'Automatické centrovanie tváre', 'YesNo', 'Warning')
            if ($answer -ne 'Yes') { return }
        }
        $status.Text = 'Automaticky centrovam tvár...'
        try {
            $analysis = Get-PhotoCropAnalysis -PhotoPath $script:LastBrokerInfo.photo -Fallback $fields['photoPosition'].Text
            $fields['photoPosition'].Text = [string]$analysis.photoPosition
            $mode = if ($analysis.status -eq 'AUTO') { 'auto' } else { 'needs_review' }
            if ($fields.Contains('photoPositionMode')) { $fields['photoPositionMode'].Text = $mode }
            Set-PhotoPositionControls $fields['photoPosition'].Text
            Update-PhotoInfoText
            if ($analysis.status -eq 'AUTO') {
                $confidence = [Math]::Round(([double]$analysis.confidence) * 100)
                $status.Text = "PASS Automatická detekcia: PASS. Tvár nájdená. Confidence: $confidence %."
            } else {
                $status.Text = "PASS Automatická detekcia: NEEDS REVIEW. Tvár sa nepodarilo automaticky rozpoznať. Skontrolujte výrez manuálne."
            }
        } catch {
            $status.Text = "FAIL $($_.Exception.Message)"
            Write-Log $status.Text
        }
        Update-Validation
    }

    function Paint-CircularPhotoPreview {
        param($Sender, $EventArgs)
        $graphics = $EventArgs.Graphics
        $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $graphics.Clear($photoPreview.BackColor)
        $image = $picture.Image
        if (-not $image) { return }

        $diameter = [Math]::Min($Sender.ClientSize.Width, $Sender.ClientSize.Height) - 4
        if ($diameter -le 0) { return }
        $target = New-Object System.Drawing.Rectangle 2, 2, $diameter, $diameter
        $path = [System.Drawing.Drawing2D.GraphicsPath]::new()
        $path.AddEllipse($target)
        $oldClip = $graphics.Clip
        $graphics.SetClip($path)

        $scale = [Math]::Max($diameter / $image.Width, $diameter / $image.Height)
        $drawWidth = $image.Width * $scale
        $drawHeight = $image.Height * $scale
        $position = Convert-PhotoPositionToPercent $fields['photoPosition'].Text
        $offsetX = $target.Left + (($diameter - $drawWidth) * ($position.X / 100.0))
        $offsetY = $target.Top + (($diameter - $drawHeight) * ($position.Y / 100.0))
        $destination = [System.Drawing.RectangleF]::new([single]$offsetX, [single]$offsetY, [single]$drawWidth, [single]$drawHeight)
        $graphics.DrawImage($image, $destination)
        $graphics.Clip = $oldClip
        $path.Dispose()

        $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(53, 214, 199), 3)
        $graphics.DrawEllipse($pen, $target)
        $pen.Dispose()
    }

    $photoPreview.Add_Paint({ param($sender, $eventArgs) Paint-CircularPhotoPreview $sender $eventArgs })
    $photoXTrack.Add_Scroll({ Update-PhotoPositionFromSliders })
    $photoYTrack.Add_Scroll({ Update-PhotoPositionFromSliders })

    function Set-UiBusy {
        param([bool]$Busy)
        foreach ($control in @($choose, $reload, $generateLocal, $generatePublish, $localPreview, $publicPreview, $batchChoose, $batchScan, $batchPublish, $batchPreview, $batchCalibrate, $batchSkipInvalid, $autoCenter, $resetAuto)) { $control.Enabled = (-not $Busy) }
        if (-not $script:LastBrokerInfo) {
            $generateLocal.Enabled = $false; $generatePublish.Enabled = $false; $localPreview.Enabled = $false; $publicPreview.Enabled = $false
        }
        if (-not $script:LastBatchScan -or @($script:LastBatchScan.brokers | Where-Object { $_.classification -eq 'NOT_PUBLISHED' -or $_.classification -eq 'PUBLISHED_OUTDATED' -or $_.classification -eq 'PUBLISHED_BROKEN' }).Count -eq 0) {
            $batchPublish.Enabled = $false
        }
        if ($Busy) { $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor; $progress.Style = 'Marquee' }
        else { $form.Cursor = [System.Windows.Forms.Cursors]::Default; $progress.Style = 'Continuous'; $progress.Value = 0 }
    }

    function Update-Validation {
        foreach ($box in $fields.Values) { $box.BackColor = [System.Drawing.SystemColors]::Window }
        if (-not $script:LastBrokerInfo) {
            $generateLocal.Enabled = $false
            $generatePublish.Enabled = $false
            return
        }
        $broker = Convert-FieldsToBroker $fields
        $errors = @(Test-FieldValues $broker)
        $ok = $errors.Count -eq 0 -and (Test-Path -LiteralPath $script:LastBrokerInfo.vcf) -and (Test-Path -LiteralPath $script:LastBrokerInfo.photo)
        $generateLocal.Enabled = $ok
        $generatePublish.Enabled = $ok
        $localPreview.Enabled = [bool]$broker.slug
        $publicPreview.Enabled = [bool]$broker.slug
        if (-not $ok -and $errors.Count -gt 0) { $status.Text = 'FAIL ' + ($errors[0]) }
    }

    function Update-BatchGrid {
        param($Scan)
        $batchGrid.Rows.Clear()
        if (-not $Scan) {
            $batchSummary.Text = 'Batch: vyberte nadradený priečinok.'
            $batchPublish.Enabled = $false
            return
        }
        foreach ($item in @($Scan.brokers)) {
            $crop = $item.photoCrop
            $confidence = ''
            if ($crop -and $null -ne $crop.confidence) { $confidence = "$([Math]::Round(([double]$crop.confidence) * 100))%" }
            [void]$batchGrid.Rows.Add([string]$item.displayName, [string]$item.slug, [string]$item.classification, [string]$item.action, [string]$item.detail, [string]$crop.currentPosition, [string]$crop.suggestedPosition, [string]$crop.recommendation, $confidence)
        }
        $publishable = [int]$Scan.publishable
        $batchSummary.Text = "Nájdených: $($Scan.total) | Už aktuálnych: $($Scan.upToDate) | Nových: $($Scan.new) | Aktualizovaných: $($Scan.updated) | Chybných: $($Scan.invalid) | Na publikovanie: $publishable"
        $batchPublish.Enabled = $publishable -gt 0
    }

    function Run-BatchScan {
        if (-not $batchPath.Text -or -not (Test-Path -LiteralPath $batchPath.Text -PathType Container)) {
            $status.Text = 'FAIL Vyberte existujúci nadradený priečinok s maklérmi.'
            return
        }
        try {
            $status.Text = 'Kontrolujem všetkých maklérov...'
            $script:LastBatchFolder = $batchPath.Text
            $script:LastBatchScan = Get-BatchScan $batchPath.Text
            Update-BatchGrid $script:LastBatchScan
            $invalid = [int]$script:LastBatchScan.invalid
            if ($invalid -gt 0) {
                $status.Text = "FAIL Hromadné publikovanie bolo zastavené. Opravte $invalid chybný priečinok."
            } elseif ([int]$script:LastBatchScan.publishable -eq 0) {
                $status.Text = 'PASS Všetci makléri sú už publikovaní a aktuálni.'
            } else {
                $status.Text = "PASS Batch preflight dokončený. Na publikovanie: $($script:LastBatchScan.publishable)"
            }
        } catch {
            $status.Text = "FAIL $($_.Exception.Message)"
            Write-Log $status.Text
            $script:LastBatchScan = $null
            Update-BatchGrid $null
        }
    }

    foreach ($box in $fields.Values) {
        $box.Add_TextChanged({
            param($sender, $eventArgs)
            if (-not $script:IsLoadingBroker) {
                if ($sender -eq $fields['photoPosition']) {
                    Set-PhotoPositionControls $fields['photoPosition'].Text
                }
                Update-Validation
            }
        })
    }

    function Load-BrokerIntoForm {
        param([string]$Folder)
        $status.Text = 'Načítavam makléra...'
        $script:IsLoadingBroker = $true
        try {
            $info = Get-BrokerInfo $Folder
            $script:LastBrokerInfo = $info
            $pathBox.Text = $info.folder
            $fields['firstName'].Text = [string]$info.broker.firstName
            $fields['lastName'].Text = [string]$info.broker.lastName
            $fields['displayName'].Text = [string]$info.broker.displayName
            $fields['title'].Text = [string]$info.broker.title
            $fields['company'].Text = [string]$info.broker.company
            $fields['phoneDisplay'].Text = [string]$info.broker.phoneDisplay
            $fields['phoneE164'].Text = [string]$info.broker.phoneE164
            $fields['email'].Text = [string]$info.broker.email
            $fields['website'].Text = [string]$info.broker.website
            $fields['whatsapp'].Text = [string]$info.broker.whatsapp
            $fields['facebook'].Text = [string]$info.broker.social.facebook
            $fields['instagram'].Text = [string]$info.broker.social.instagram
            $fields['slug'].Text = [string]$info.broker.slug
            $fields['photoPosition'].Text = [string]$info.broker.photoPosition
            if ($fields.Contains('photoPositionMode')) { $fields['photoPositionMode'].Text = [string]$info.broker.photoPositionMode }
            Set-PhotoPositionControls $fields['photoPosition'].Text

            $image = Get-ImageCopy $info.photo
            if ($picture.Image) {
                $picture.Image.Dispose()
                $picture.Image = $null
            }
            $picture.Image = $image
            $photoPreview.Invalidate()
            $stateLabel.Text = "PASS Vstup načítaný.`nVCF: $([System.IO.Path]::GetFileName($info.vcf))`nFotografia: $([System.IO.Path]::GetFileName($info.photo))"
            Update-PhotoInfoText
            $slugLabel.Text = "Slug: $($info.broker.slug)"
            $publicUrlLabel.Text = "Verejná URL: https://kvraniak29-blip.github.io/wfm-digital-cards/$($info.broker.slug)/"
            $status.Text = 'PASS Načítané. Skontrolujte údaje alebo generujte.'
        }
        finally {
            $script:IsLoadingBroker = $false
        }
        Update-Validation
    }

    $choose.Add_Click({
        try {
            $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
            $dialog.Description = 'Vyberte priečinok jedného makléra'
            $initial = $ProjectRoot
            if ($pathBox.Text -and (Test-Path -LiteralPath $pathBox.Text -PathType Container)) { $initial = $pathBox.Text }
            $dialog.SelectedPath = $initial
            if ($dialog.ShowDialog() -eq 'OK') { Load-BrokerIntoForm $dialog.SelectedPath }
        } catch {
            $status.Text = "FAIL $($_.Exception.Message)"
            Write-Log $status.Text
            Update-Validation
        }
    })

    $batchChoose.Add_Click({
        try {
            $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
            $dialog.Description = 'Vyberte nadradený priečinok Makléri'
            $dialog.SelectedPath = if ($batchPath.Text -and (Test-Path -LiteralPath $batchPath.Text -PathType Container)) { $batchPath.Text } else { $ProjectRoot }
            if ($dialog.ShowDialog() -eq 'OK') {
                $batchPath.Text = $dialog.SelectedPath
                Run-BatchScan
            }
        } catch {
            $status.Text = "FAIL $($_.Exception.Message)"
            Write-Log $status.Text
        }
    })

    $batchScan.Add_Click({ Run-BatchScan })

    $reload.Add_Click({
        try { Load-BrokerIntoForm $pathBox.Text }
        catch {
            $status.Text = "FAIL $($_.Exception.Message)"
            Write-Log $status.Text
            Update-Validation
        }
    })

    function Start-GenerateWorker {
        param([bool]$DoPublish)
        if (-not $script:LastBrokerInfo) { return }
        $broker = Convert-FieldsToBroker $fields
        $errors = @(Test-FieldValues $broker)
        if ($errors.Count -gt 0) {
            $status.Text = 'FAIL ' + ($errors -join ' ')
            return
        }
        if ($DoPublish) {
            $message = "Maklér: $($broker.displayName)`nSlug: $($broker.slug)`nRepozitár: kvraniak29-blip/wfm-digital-cards`n`nPublikovanie prebehne bezpečne cez izolovanú vetvu z origin/main.`n`nPokračovať v publikovaní?"
            $answer = [System.Windows.Forms.MessageBox]::Show($message, 'Potvrdenie publikovania', 'YesNo', 'Warning')
            if ($answer -ne 'Yes') { return }
        }

        try {
            Write-SourceBrokerJson -Folder $pathBox.Text -Broker $broker | Out-Null
            $script:GenerationOverrideFile = Write-BrokerOverride $broker
            $script:GenerationResultFile = Join-Path $LogsDir ("generation-result-{0}-{1}.json" -f $broker.slug, (Get-Date -Format 'yyyyMMdd-HHmmssfff'))
            $powerShell = (Get-Command powershell.exe -ErrorAction Stop).Source
            $scriptFile = Join-Path $ProjectRoot 'tools\WFM-Card-Generator.ps1'
            $arguments = @(
                '-NoProfile',
                '-ExecutionPolicy', 'Bypass',
                '-File', $scriptFile,
                '-BrokerFolder', $pathBox.Text,
                '-OverrideFile', $script:GenerationOverrideFile,
                '-ResultFile', $script:GenerationResultFile,
                '-Generate',
                '-Silent'
            )
            if ($DoPublish) { $arguments += '-Publish' }
            if ($script:GuiSelfTestSkipImportTests) { $arguments += '-SkipImportTests' }

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $powerShell
            $psi.Arguments = Join-ProcessArguments $arguments
            $psi.WorkingDirectory = $ProjectRoot
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $process = New-Object System.Diagnostics.Process
            $process.StartInfo = $psi

            $timer = New-Object System.Windows.Forms.Timer
            $timer.Interval = 250
            $timer.add_Tick({
                if (-not $script:GenerationProcess) { return }
                if (-not $script:GenerationProcess.HasExited) { return }

                $script:GenerationTimer.Stop()
                Set-UiBusy $false
                try {
                    $exitCode = $script:GenerationProcess.ExitCode
                    $result = $null
                    if ($script:GenerationResultFile -and (Test-Path -LiteralPath $script:GenerationResultFile -PathType Leaf)) {
                        $result = Get-Content -LiteralPath $script:GenerationResultFile -Raw -Encoding UTF8 | ConvertFrom-Json
                    }

                    if (-not $result) {
                        $status.Text = "FAIL Generovanie skončilo bez ResultFile. ExitCode=$exitCode`nLog: $LogFile"
                        Write-Log $status.Text
                        return
                    }

                    if ($exitCode -ne 0 -or $result.status -ne 'PASS') {
                        $status.Text = Format-ResultFailureForGui $result
                        Write-Log $status.Text
                        return
                    }

                    $status.Text = "PASS $($result.message)"
                    if ($result.published -and $result.publicUrl) {
                        $stateLabel.Text = "PASS Vizitka bola publikovaná.`nURL: $($result.publicUrl)"
                    } else {
                        $stateLabel.Text = 'PASS Výstup bol úspešne vytvorený.'
                    }
                    if ($script:GenerationOverrideFile -and (Test-Path -LiteralPath $script:GenerationOverrideFile)) {
                        Remove-Item -LiteralPath $script:GenerationOverrideFile -Force
                    }
                    if ($script:GenerationResultFile -and (Test-Path -LiteralPath $script:GenerationResultFile)) {
                        Remove-Item -LiteralPath $script:GenerationResultFile -Force
                    }
                    Update-Validation
                } catch {
                    $status.Text = "FAIL $($_.Exception.Message)"
                    Write-Log $status.Text
                    Update-Validation
                } finally {
                    if ($script:GenerationProcess) {
                        $script:GenerationProcess.Dispose()
                        $script:GenerationProcess = $null
                    }
                    if ($script:GenerationTimer) {
                        $script:GenerationTimer.Dispose()
                        $script:GenerationTimer = $null
                    }
                    $script:GenerationOverrideFile = $null
                    $script:GenerationResultFile = $null
                    $script:CurrentPublishMode = $false
                }
            })

            $script:GenerationProcess = $process
            $script:GenerationTimer = $timer
            $script:CurrentPublishMode = $DoPublish
            $status.Text = if ($DoPublish) { 'Generujem a publikujem cez izolovaný worktree...' } else { 'Generujem lokálne...' }
            Set-UiBusy $true
            if (-not $process.Start()) { throw 'Generovanie sa nepodarilo spustiť.' }
            $timer.Start()
        } catch {
            Set-UiBusy $false
            if ($script:GenerationProcess) {
                $script:GenerationProcess.Dispose()
                $script:GenerationProcess = $null
            }
            if ($script:GenerationTimer) {
                $script:GenerationTimer.Dispose()
                $script:GenerationTimer = $null
            }
            $script:CurrentPublishMode = $false
            $status.Text = "FAIL $($_.Exception.Message)"
            Write-Log $status.Text
            Update-Validation
        }
    }

    function Start-BatchPublishWorker {
        if (-not $script:LastBatchScan) { Run-BatchScan }
        if (-not $script:LastBatchScan) { return }
        try {
            $items = @(Get-BatchPublishItems -Scan $script:LastBatchScan -SkipInvalid ([bool]$batchSkipInvalid.Checked))
        } catch {
            $status.Text = "FAIL $($_.Exception.Message)"
            Write-Log $status.Text
            return
        }
        if ($items.Count -eq 0) {
            $status.Text = 'FAIL Batch neobsahuje žiadneho pripraveného makléra.'
            return
        }
        $message = @(
            'Hromadné publikovanie',
            '',
            "Noví makléri: $($script:LastBatchScan.new)",
            "Aktualizácie: $($script:LastBatchScan.updated)",
            "Preskočení ako aktuálni: $($script:LastBatchScan.upToDate)",
            '',
            "Na GitHub bude publikovaných $($items.Count) maklérov.",
            '',
            'Pokračovať?'
        ) -join [Environment]::NewLine
        $answer = [System.Windows.Forms.MessageBox]::Show($message, 'Hromadné publikovanie', 'YesNo', 'Warning')
        if ($answer -ne 'Yes') { return }

        try {
            $script:GenerationResultFile = Join-Path $LogsDir ("batch-result-{0}.json" -f (Get-Date -Format 'yyyyMMdd-HHmmssfff'))
            $powerShell = (Get-Command powershell.exe -ErrorAction Stop).Source
            $scriptFile = Join-Path $ProjectRoot 'tools\WFM-Card-Generator.ps1'
            $arguments = @(
                '-NoProfile',
                '-ExecutionPolicy', 'Bypass',
                '-File', $scriptFile,
                '-BatchFolder', $script:LastBatchFolder,
                '-Publish',
                '-ResultFile', $script:GenerationResultFile,
                '-Silent',
                '-ExpectedBatchBaseSha', ([string]$script:LastBatchScan.baseSha),
                '-ExpectedBatchPlanHash', ([string]$script:LastBatchScan.planHash)
            )
            if ($batchSkipInvalid.Checked) { $arguments += '-SkipInvalid' }

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $powerShell
            $psi.Arguments = Join-ProcessArguments $arguments
            $psi.WorkingDirectory = $ProjectRoot
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $process = New-Object System.Diagnostics.Process
            $process.StartInfo = $psi

            $timer = New-Object System.Windows.Forms.Timer
            $timer.Interval = 250
            $timer.add_Tick({
                if (-not $script:GenerationProcess) { return }
                if (-not $script:GenerationProcess.HasExited) { return }
                $script:GenerationTimer.Stop()
                Set-UiBusy $false
                try {
                    $exitCode = $script:GenerationProcess.ExitCode
                    $result = $null
                    if ($script:GenerationResultFile -and (Test-Path -LiteralPath $script:GenerationResultFile -PathType Leaf)) {
                        $result = Get-Content -LiteralPath $script:GenerationResultFile -Raw -Encoding UTF8 | ConvertFrom-Json
                    }
                    if (-not $result) {
                        $status.Text = "FAIL Batch skončil bez ResultFile. ExitCode=$exitCode`nLog: $LogFile"
                        return
                    }
                    if ($result.status -eq 'RESCAN_REQUIRED') {
                        $script:LastBatchScan = $result
                        Update-BatchGrid $script:LastBatchScan
                        $status.Text = "PASS $($result.message) Skontrolujte obnovený plán a potvrďte publikovanie znova."
                        return
                    }
                    if ($exitCode -ne 0 -or $result.status -ne 'PASS') {
                        $status.Text = Format-ResultFailureForGui $result
                        return
                    }
                    $status.Text = "PASS $($result.message)"
                    if (-not [bool]$result.published) {
                        Run-BatchScan
                        $status.Text = "PASS $($result.message)"
                    } else {
                        $batchSummary.Text = "Batch PASS | Publikované: $($result.publishedCount) | PR: $($result.prUrl)"
                    }
                    if ($script:GenerationResultFile -and (Test-Path -LiteralPath $script:GenerationResultFile)) {
                        Remove-Item -LiteralPath $script:GenerationResultFile -Force
                    }
                } catch {
                    $status.Text = "FAIL $($_.Exception.Message)"
                    Write-Log $status.Text
                } finally {
                    if ($script:GenerationProcess) { $script:GenerationProcess.Dispose(); $script:GenerationProcess = $null }
                    if ($script:GenerationTimer) { $script:GenerationTimer.Dispose(); $script:GenerationTimer = $null }
                    $script:GenerationResultFile = $null
                }
            })

            $script:GenerationProcess = $process
            $script:GenerationTimer = $timer
            $status.Text = 'Hromadné publikovanie: WORKTREE / IMPORT / VALIDATE / TEST / BUILD / PR / CHECKS / MERGE / DEPLOY / VERIFY'
            Set-UiBusy $true
            if (-not $process.Start()) { throw 'Batch publikovanie sa nepodarilo spustiť.' }
            $timer.Start()
        } catch {
            Set-UiBusy $false
            if ($script:GenerationProcess) { $script:GenerationProcess.Dispose(); $script:GenerationProcess = $null }
            if ($script:GenerationTimer) { $script:GenerationTimer.Dispose(); $script:GenerationTimer = $null }
            $status.Text = "FAIL $($_.Exception.Message)"
            Write-Log $status.Text
        }
    }

    $generateLocal.Add_Click({ Start-GenerateWorker $false })
    $generatePublish.Add_Click({ Start-GenerateWorker $true })
    $autoCenter.Add_Click({ Apply-AutoPhotoCrop $false })
    $resetAuto.Add_Click({ Apply-AutoPhotoCrop $true })
    $batchPublish.Add_Click({ Start-BatchPublishWorker })
    $batchCalibrate.Add_Click({
        if (-not $batchPath.Text -or -not (Test-Path -LiteralPath $batchPath.Text -PathType Container)) {
            $status.Text = 'FAIL Vyberte existujúci nadradený priečinok s maklérmi.'
            return
        }
        try {
            $status.Text = 'Kontrolujem zarovnanie fotografií...'
            Set-UiBusy $true
            $calibration = Get-PhotoCalibrationScan $batchPath.Text
            $batchGrid.Rows.Clear()
            foreach ($item in @($calibration.brokers)) {
                $confidence = ''
                if ($null -ne $item.confidence) { $confidence = "$([Math]::Round(([double]$item.confidence) * 100))%" }
                [void]$batchGrid.Rows.Add([string]$item.displayName, [string]$item.slug, [string]$item.status, [string]$item.recommendation, [string]$item.detail, [string]$item.currentPosition, [string]$item.suggestedPosition, [string]$item.mode, $confidence)
            }
            $batchSummary.Text = "Kalibrácia: $($calibration.total) | KEEP: $($calibration.keep) | AUTO_CHANGE: $($calibration.autoChange) | MANUAL_KEEP: $($calibration.manualKeep) | NEEDS_REVIEW: $($calibration.needsReview)"
            $reviewUrl = Start-PhotoReviewServer $batchPath.Text
            if ($calibration.reviewFile -and (Test-Path -LiteralPath $calibration.reviewFile -PathType Leaf)) {
                $status.Text = "PASS Kalibrácia fotografií dokončená. Editor: $reviewUrl"
            } else {
                $status.Text = "PASS Kalibrácia fotografií dokončená. Editor: $reviewUrl"
            }
        } catch {
            $status.Text = "FAIL $($_.Exception.Message)"
            Write-Log $status.Text
        } finally {
            Set-UiBusy $false
        }
    })
    $batchPreview.Add_Click({
        try {
            $url = Start-LocalPreview ''
            $status.Text = "PASS Hromadný lokálny náhľad: $url"
        } catch {
            $status.Text = "FAIL $($_.Exception.Message)"
            Write-Log $status.Text
        }
    })
    $localPreview.Add_Click({
        try {
            $url = Start-LocalPreview $fields['slug'].Text
            $status.Text = "PASS Lokálny náhľad: $url"
        } catch {
            $status.Text = "FAIL $($_.Exception.Message)"
            Write-Log $status.Text
        }
    })
    $publicPreview.Add_Click({
        try {
            $slug = $fields['slug'].Text.Trim()
            if (-not $slug) { return }
            $check = Test-PublicUrlAvailable -Slug $slug
            if ($check.StatusCode -eq 200) {
                Start-Process $check.Url
                $status.Text = Get-PublicPreviewMessage -StatusCode $check.StatusCode -Url $check.Url
            } else {
                $status.Text = Get-PublicPreviewMessage -StatusCode $check.StatusCode -Url $check.Url
            }
        } catch {
            $status.Text = "FAIL $($_.Exception.Message)"
            Write-Log $status.Text
        }
    })
    $openLog.Add_Click({ if (Test-Path -LiteralPath $LogFile) { Start-Process $LogFile } })
    $openOutput.Add_Click({ if (Test-Path -LiteralPath $script:LastOutputFolder) { Start-Process $script:LastOutputFolder } })
    $form.Add_FormClosing({
        param($sender, $eventArgs)
        if ($script:GenerationProcess -and -not $script:GenerationProcess.HasExited) {
            $answer = [System.Windows.Forms.MessageBox]::Show('Generovanie ešte beží. Chcete ukončiť proces generovania?', 'Generovanie beží', 'YesNo', 'Warning')
            if ($answer -eq 'Yes') {
                try { $script:GenerationProcess.Kill() } catch {}
            } else {
                $eventArgs.Cancel = $true
                return
            }
        }
        if ($script:PreviewServerProcess -and -not $script:PreviewServerProcess.HasExited) {
            try { $script:PreviewServerProcess.Kill() } catch {}
        }
    })

    if ($GuiLoadSelfTest) {
        if (-not $BrokerFolder) { throw "-BrokerFolder je povinný pre -GuiLoadSelfTest." }
        Load-BrokerIntoForm $BrokerFolder
        if (-not $picture.Image) { throw 'GUI self-test: fotografia nie je načítaná v PictureBox.Image.' }
        if ($picture.Image.Width -le 0 -or $picture.Image.Height -le 0) { throw "GUI self-test: fotografia má neplatné rozmery $($picture.Image.Width)x$($picture.Image.Height)." }
        if (-not $generateLocal.Enabled) { throw 'GUI self-test: tlačidlo Vygenerovať lokálne nie je aktívne.' }
        $sourcePhoto = $script:LastBrokerInfo.photo
        $lockStream = [System.IO.File]::Open((Resolve-Path $sourcePhoto).Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $lockStream.Dispose()
        Write-Log "PASS GuiLoadSelfTest slug=$($fields['slug'].Text) photo=$($picture.Image.Width)x$($picture.Image.Height) generateLocalEnabled=$($generateLocal.Enabled)"
        if (-not $Silent) { Write-Host "PASS GuiLoadSelfTest slug=$($fields['slug'].Text) photo=$($picture.Image.Width)x$($picture.Image.Height) generateLocalEnabled=$($generateLocal.Enabled)" }
        if ($picture.Image) {
            $picture.Image.Dispose()
            $picture.Image = $null
        }
        $form.Dispose()
        return
    }

    if ($GuiGenerateSelfTest) {
        if (-not $BrokerFolder) { throw "-BrokerFolder je povinný pre -GuiGenerateSelfTest." }
        $script:GuiSelfTestSkipImportTests = $true
        $form.Show()
        [System.Windows.Forms.Application]::DoEvents()
        Load-BrokerIntoForm $BrokerFolder
        if (-not $picture.Image) { throw 'GUI generate self-test: fotografia nie je načítaná.' }
        if (-not $generateLocal.Enabled) { throw 'GUI generate self-test: tlačidlo Vygenerovať lokálne nie je aktívne pred klikom.' }
        $generateLocal.PerformClick()
        [System.Windows.Forms.Application]::DoEvents()
        $deadline = (Get-Date).AddSeconds(90)
        while ($script:GenerationProcess -and (Get-Date) -lt $deadline) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 100
        }
        [System.Windows.Forms.Application]::DoEvents()
        if ($script:GenerationProcess) { throw 'GUI generate self-test: generovanie neskončilo v časovom limite.' }
        if ($status.Text -ne 'PASS Lokálne generovanie bolo dokončené.') { throw "GUI generate self-test: neočakávaný stav: $($status.Text)" }
        if ($progress.Style -ne 'Continuous') { throw "GUI generate self-test: progress bar zostal v stave $($progress.Style)." }
        if (-not $generateLocal.Enabled) { throw 'GUI generate self-test: tlačidlo Vygenerovať lokálne nie je po dokončení aktívne.' }
        Write-Log "PASS GuiGenerateSelfTest slug=$($fields['slug'].Text) status=$($status.Text)"
        if (-not $Silent) { Write-Host "PASS GuiGenerateSelfTest slug=$($fields['slug'].Text) status=$($status.Text)" }
        if ($picture.Image) {
            $picture.Image.Dispose()
            $picture.Image = $null
        }
        $form.Dispose()
        return
    }

    if ($GuiPhotoPositionSelfTest) {
        if (-not $BrokerFolder) { throw "-BrokerFolder je povinný pre -GuiPhotoPositionSelfTest." }
        $script:GuiSelfTestSkipImportTests = $true
        $form.Show()
        [System.Windows.Forms.Application]::DoEvents()
        Load-BrokerIntoForm $BrokerFolder
        if (-not $picture.Image) { throw 'GUI photo-position self-test: fotografia nie je načítaná.' }
        if (-not $photoPreview.Visible) { throw 'GUI photo-position self-test: kruhový náhľad nie je viditeľný.' }

        $photoXTrack.Value = 50
        $photoYTrack.Value = 38
        Update-PhotoPositionFromSliders
        [System.Windows.Forms.Application]::DoEvents()
        if ($fields['photoPosition'].Text -ne '50% 38%') { throw "GUI photo-position self-test: očakávaná pozícia 50% 38%, aktuálne $($fields['photoPosition'].Text)" }
        if ($photoXLabel.Text -ne 'Horizontálne: 50%') { throw "GUI photo-position self-test: neočakávaný X label $($photoXLabel.Text)" }
        if ($photoYLabel.Text -ne 'Vertikálne: 38%') { throw "GUI photo-position self-test: neočakávaný Y label $($photoYLabel.Text)" }

        $generateLocal.PerformClick()
        [System.Windows.Forms.Application]::DoEvents()
        $deadline = (Get-Date).AddSeconds(90)
        while ($script:GenerationProcess -and (Get-Date) -lt $deadline) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 100
        }
        [System.Windows.Forms.Application]::DoEvents()
        if ($script:GenerationProcess) { throw 'GUI photo-position self-test: generovanie neskončilo v časovom limite.' }
        if ($status.Text -ne 'PASS Lokálne generovanie bolo dokončené.') { throw "GUI photo-position self-test: neočakávaný stav: $($status.Text)" }

        $sourceBroker = Get-Content -LiteralPath (Join-Path $BrokerFolder 'broker.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($sourceBroker.photoPosition -ne '50% 38%') { throw "GUI photo-position self-test: zdrojový broker.json má $($sourceBroker.photoPosition)" }
        $canonical = Get-Content -LiteralPath (Join-Path $ProjectRoot "data\brokers\$($sourceBroker.slug).json") -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($canonical.photoPosition -ne '50% 38%') { throw "GUI photo-position self-test: kanonický JSON má $($canonical.photoPosition)" }

        Load-BrokerIntoForm $BrokerFolder
        if ($fields['photoPosition'].Text -ne '50% 38%') { throw "GUI photo-position self-test: reload vrátil $($fields['photoPosition'].Text)" }
        if ($photoYTrack.Value -ne 38) { throw "GUI photo-position self-test: reload slider Y vrátil $($photoYTrack.Value)" }
        Write-Log "PASS GuiPhotoPositionSelfTest slug=$($fields['slug'].Text) photoPosition=$($fields['photoPosition'].Text)"
        if (-not $Silent) { Write-Host "PASS GuiPhotoPositionSelfTest slug=$($fields['slug'].Text) photoPosition=$($fields['photoPosition'].Text)" }
        if ($picture.Image) {
            $picture.Image.Dispose()
            $picture.Image = $null
        }
        $form.Dispose()
        return
    }

    if ($GuiAutoFaceCropSelfTest) {
        if (-not $BrokerFolder) { throw "-BrokerFolder je povinný pre -GuiAutoFaceCropSelfTest." }
        $form.Show()
        [System.Windows.Forms.Application]::DoEvents()
        Load-BrokerIntoForm $BrokerFolder
        if (-not $picture.Image) { throw 'GUI auto face crop self-test: fotografia nie je načítaná.' }
        Apply-AutoPhotoCrop $true
        [System.Windows.Forms.Application]::DoEvents()
        if ($fields['photoPosition'].Text -notmatch '^[0-9]{1,3}(\.[0-9])?% [0-9]{1,3}(\.[0-9])?%$') { throw "GUI auto face crop self-test: neplatný photoPosition $($fields['photoPosition'].Text)" }
        if ($fields['photoPositionMode'].Text -notin @('auto','needs_review')) { throw "GUI auto face crop self-test: neočakávaný režim $($fields['photoPositionMode'].Text)" }
        Write-Log "PASS GuiAutoFaceCropSelfTest slug=$($fields['slug'].Text) photoPosition=$($fields['photoPosition'].Text) mode=$($fields['photoPositionMode'].Text)"
        if (-not $Silent) { Write-Host "PASS GuiAutoFaceCropSelfTest slug=$($fields['slug'].Text) photoPosition=$($fields['photoPosition'].Text) mode=$($fields['photoPositionMode'].Text)" }
        if ($picture.Image) {
            $picture.Image.Dispose()
            $picture.Image = $null
        }
        $form.Dispose()
        return
    }

    [void]$form.ShowDialog()
}

function Invoke-ValidationSelfTest {
    $validBroker = [pscustomobject]@{
        firstName = 'Kristián'
        lastName = 'Vraniak'
        displayName = 'Kristián Vraniak'
        title = 'Realitný maklér'
        company = 'WFM Reality'
        phoneDisplay = '+421 948 104 075'
        phoneE164 = '+421948104075'
        email = 'kristian.vraniak@wfmreality.sk'
        website = 'https://www.wfmreality.sk/'
        whatsapp = 'https://wa.me/421948104075'
        facebook = 'https://www.facebook.com/WFMReality/'
        instagram = 'https://www.instagram.com/wfmreality.sk/'
        slug = 'kristian-vraniak'
        photoPosition = '50% 42%'
    }
    $validErrors = @(Test-FieldValues $validBroker)
    if ($null -eq $validErrors) { throw 'Validácia platného makléra vrátila $null.' }
    if ($validErrors.Count -ne 0) { throw "Platný maklér má chyby: $($validErrors -join '; ')" }

    $invalidBroker = [pscustomobject]@{
        firstName = ''
        lastName = ''
        displayName = ''
        title = ''
        company = ''
        phoneDisplay = ''
        phoneE164 = '0900'
        email = 'neplatny-email'
        website = 'http://example.com'
        whatsapp = 'https://wa.me/000'
        facebook = 'http://facebook.example'
        instagram = 'not-url'
        slug = 'Neplatný Slug'
        photoPosition = 'bad value now'
    }
    $invalidErrors = @(Test-FieldValues $invalidBroker)
    if ($null -eq $invalidErrors) { throw 'Validácia neplatného makléra vrátila $null.' }
    if ($invalidErrors.Count -le 0) { throw 'Neplatný maklér nevrátil žiadne chyby.' }

    Write-Log "PASS ValidationSelfTest validCount=$($validErrors.Count) invalidCount=$($invalidErrors.Count)"
    if (-not $Silent) { Write-Host "PASS ValidationSelfTest validCount=$($validErrors.Count) invalidCount=$($invalidErrors.Count)" }
}

function Invoke-BrokerLoadSelfTest {
    param([Parameter(Mandatory)][string]$Folder)

    Add-Type -AssemblyName System.Drawing
    $info = Get-BrokerInfo $Folder
    $broker = [pscustomobject]@{
        firstName = [string]$info.broker.firstName
        lastName = [string]$info.broker.lastName
        displayName = [string]$info.broker.displayName
        title = [string]$info.broker.title
        company = [string]$info.broker.company
        phoneDisplay = [string]$info.broker.phoneDisplay
        phoneE164 = [string]$info.broker.phoneE164
        email = [string]$info.broker.email
        website = [string]$info.broker.website
        whatsapp = [string]$info.broker.whatsapp
        facebook = [string]$info.broker.social.facebook
        instagram = [string]$info.broker.social.instagram
        slug = [string]$info.broker.slug
        photoPosition = [string]$info.broker.photoPosition
    }
    $errors = @(Test-FieldValues $broker)
    if ($errors.Count -gt 0) { throw "Načítaný maklér má validačné chyby: $($errors -join '; ')" }

    $image = Get-ImageCopy $info.photo
    try {
        if ($image.Width -le 0 -or $image.Height -le 0) { throw "Fotografia má neplatné rozmery: $($image.Width)x$($image.Height)" }
        Write-Log "PASS BrokerLoadSelfTest slug=$($broker.slug) photo=$($image.Width)x$($image.Height)"
        if (-not $Silent) { Write-Host "PASS BrokerLoadSelfTest slug=$($broker.slug) photo=$($image.Width)x$($image.Height)" }
    } finally {
        $image.Dispose()
    }
}

function Invoke-PublishPlanSelfTest {
    $plan = Get-PublishPlan 'stanislav-penxa'
    $expected = @(
        'data/brokers/stanislav-penxa.json',
        'data/status/stanislav-penxa.json',
        'assets/brokers/stanislav-penxa/photo.jpg'
    )
    if ($plan.allowedPaths.Count -ne 3) { throw "Publish plan má neočakávaný počet ciest: $($plan.allowedPaths.Count)" }
    foreach ($path in $expected) {
        if ($plan.allowedPaths -notcontains $path) { throw "Publish plan neobsahuje očakávanú cestu: $path" }
    }
    foreach ($path in $plan.allowedPaths) {
        if ($path -match 'dist/|logs/|work/|node_modules|Makléri') { throw "Publish plan obsahuje nepovolenú cestu: $path" }
    }
    Write-Log "PASS PublishPlanSelfTest slug=$($plan.slug) paths=$($plan.allowedPaths -join ',')"
    if (-not $Silent) { Write-Host "PASS PublishPlanSelfTest slug=$($plan.slug)" }
}

function Invoke-PublicPreview404SelfTest {
    $message = Get-PublicPreviewMessage -StatusCode 404 -Url 'https://example.invalid/wfm-test/'
    if ($message -ne 'Vizitka zatiaľ nie je publikovaná.') { throw "Neoèakávaná 404 správa: $message" }
    $ok = Get-PublicPreviewMessage -StatusCode 200 -Url 'https://example.invalid/wfm-test/'
    if ($ok -notmatch '^PASS Verejná vizitka:') { throw "Neoèakávaná 200 správa: $ok" }
    Write-Log 'PASS PublicPreview404SelfTest'
    if (-not $Silent) { Write-Host 'PASS PublicPreview404SelfTest' }
}

function Invoke-PublishWorktreeIsolationSelfTest {
    $slug = 'wfm-test-publish-isolation'
    $base = Join-Path $ProjectRoot ("work\tests\publish-isolation-{0}" -f (Get-Date -Format 'yyyyMMddHHmmssfff'))
    $remote = Join-Path $base 'remote.git'
    $repo = Join-Path $base 'repo'
    $wt = Join-Path $base 'publish-worktree'
    New-Item -ItemType Directory -Path $base -Force | Out-Null
    try {
        Invoke-CommandInDirectory $base 'git.exe' @('init', '--bare', $remote) | Out-Null
        Invoke-CommandInDirectory $base 'git.exe' @('init', $repo) | Out-Null
        Invoke-CommandInDirectory $repo 'git.exe' @('config', 'user.email', 'test@example.com') | Out-Null
        Invoke-CommandInDirectory $repo 'git.exe' @('config', 'user.name', 'WFM Test') | Out-Null
        Set-Content -LiteralPath (Join-Path $repo 'README.md') -Value "test repo" -Encoding UTF8
        Invoke-CommandInDirectory $repo 'git.exe' @('add', 'README.md') | Out-Null
        Invoke-CommandInDirectory $repo 'git.exe' @('commit', '-m', 'Initial') | Out-Null
        Invoke-CommandInDirectory $repo 'git.exe' @('branch', '-M', 'main') | Out-Null
        Invoke-CommandInDirectory $repo 'git.exe' @('remote', 'add', 'origin', $remote) | Out-Null

        $allowed = @(
            "data\brokers\$slug.json",
            "data\status\$slug.json",
            "assets\brokers\$slug\photo.jpg"
        )
        foreach ($relative in $allowed) {
            $file = Join-Path $repo $relative
            New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force | Out-Null
            if ($relative -like '*.jpg') {
                [System.IO.File]::WriteAllBytes($file, [byte[]](0xFF,0xD8,0xFF,0xD9))
            } else {
                Set-Content -LiteralPath $file -Value "{}" -Encoding UTF8
            }
        }
        Set-Content -LiteralPath (Join-Path $repo 'unrelated.txt') -Value 'staged user file' -Encoding UTF8
        Invoke-CommandInDirectory $repo 'git.exe' @('add', 'unrelated.txt') | Out-Null
        $before = Invoke-CommandInDirectory $repo 'git.exe' @('-c', 'core.quotepath=false', 'status', '--porcelain=v1')

        Invoke-CommandInDirectory $repo 'git.exe' @('worktree', 'add', '--detach', $wt, 'HEAD') | Out-Null
        Invoke-CommandInDirectory $wt 'git.exe' @('switch', '-c', "publish/$slug-test") | Out-Null
        foreach ($relative in $allowed) {
            $source = Join-Path $repo $relative
            $destination = Join-Path $wt $relative
            New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force | Out-Null
            Copy-Item -LiteralPath $source -Destination $destination -Force
        }
        Assert-PublishPathsOnly -RepoRoot $wt -Slug $slug
        Invoke-CommandInDirectory $wt 'git.exe' @('add', '--', "data/brokers/$slug.json", "data/status/$slug.json", "assets/brokers/$slug/photo.jpg") | Out-Null
        Invoke-CommandInDirectory $wt 'git.exe' @('config', 'user.email', 'test@example.com') | Out-Null
        Invoke-CommandInDirectory $wt 'git.exe' @('config', 'user.name', 'WFM Test') | Out-Null
        Invoke-CommandInDirectory $wt 'git.exe' @('commit', '-m', "Publish Test digital card") | Out-Null
        $committed = Invoke-CommandInDirectory $wt 'git.exe' @('show', '--name-only', '--pretty=format:', 'HEAD')
        foreach ($relative in @("data/brokers/$slug.json", "data/status/$slug.json", "assets/brokers/$slug/photo.jpg")) {
            if ($committed -notmatch [regex]::Escape($relative)) { throw "Commit neobsahuje očakávanú cestu: $relative" }
        }
        if ($committed -match 'unrelated|dist/|logs/|work/|node_modules') { throw "Commit obsahuje nepovolenú cestu: $committed" }
        $after = Invoke-CommandInDirectory $repo 'git.exe' @('-c', 'core.quotepath=false', 'status', '--porcelain=v1')
        if ($before -ne $after) { throw "Pôvodný index sa zmenil.`nBEFORE=$before`nAFTER=$after" }
        Write-Log 'PASS PublishWorktreeIsolationSelfTest'
        if (-not $Silent) { Write-Host 'PASS PublishWorktreeIsolationSelfTest' }
    }
    finally {
        if (Test-Path -LiteralPath $wt) {
            try { Invoke-CommandInDirectory $repo 'git.exe' @('worktree', 'remove', '--force', $wt) | Out-Null } catch {}
        }
        if (Test-Path -LiteralPath $base) { Remove-Item -LiteralPath $base -Recurse -Force }
    }
}

function New-BatchSelfTestBrokerFolder {
    param(
        [Parameter(Mandatory)][string]$Parent,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Slug,
        [Parameter(Mandatory)][string]$Email,
        [Parameter(Mandatory)][string]$Phone
    )
    Add-Type -AssemblyName System.Drawing
    $folder = Join-Path $Parent $Name
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $vcf = @(
        'BEGIN:VCARD',
        'VERSION:3.0',
        "N:$($Name.Split(' ')[-1]);$($Name.Split(' ')[0]);;;",
        "FN:$Name",
        'ORG:WFM Reality',
        'TITLE:Realitný maklér',
        "TEL;TYPE=CELL:$Phone",
        "EMAIL:$Email",
        'URL:https://www.wfmreality.sk/',
        'END:VCARD'
    ) -join "`r`n"
    [System.IO.File]::WriteAllText((Join-Path $folder 'kontakt.vcf'), $vcf, [System.Text.UTF8Encoding]::new($false))
    $bitmap = [System.Drawing.Bitmap]::new(40, 40)
    try {
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        $graphics.Clear([System.Drawing.Color]::White)
        $graphics.Dispose()
        $bitmap.Save((Join-Path $folder 'fotografia.jpg'), [System.Drawing.Imaging.ImageFormat]::Jpeg)
    } finally {
        $bitmap.Dispose()
    }
    $broker = [ordered]@{
        slug = $Slug
        displayName = $Name
        firstName = $Name.Split(' ')[0]
        lastName = $Name.Split(' ')[-1]
        title = 'Realitný maklér'
        company = 'WFM Reality'
        phoneDisplay = $Phone
        phoneE164 = $Phone
        email = $Email
        website = 'https://www.wfmreality.sk/'
        whatsapp = "https://wa.me/$($Phone.Replace('+',''))"
        photoPosition = '50% 50%'
        social = [ordered]@{
            facebook = 'https://www.facebook.com/WFMReality/'
            instagram = 'https://www.instagram.com/wfmreality.sk/'
        }
    }
    [System.IO.File]::WriteAllText((Join-Path $folder 'broker.json'), (($broker | ConvertTo-Json -Depth 8) + [Environment]::NewLine), [System.Text.UTF8Encoding]::new($false))
    return $folder
}

function Invoke-BatchDiscoverySelfTest {
    $base = Join-Path $ProjectRoot ("work\tests\batch-discovery-{0}" -f (Get-Date -Format 'yyyyMMddHHmmssfff'))
    New-Item -ItemType Directory -Path $base -Force | Out-Null
    $oldSkip = [Environment]::GetEnvironmentVariable('WFM_BATCH_SKIP_HTTP', 'Process')
    [Environment]::SetEnvironmentVariable('WFM_BATCH_SKIP_HTTP', '1', 'Process')
    try {
        New-BatchSelfTestBrokerFolder -Parent $base -Name 'Batch Test Jeden' -Slug 'batch-test-jeden' -Email 'batch.one@example.com' -Phone '+421900111001' | Out-Null
        New-BatchSelfTestBrokerFolder -Parent $base -Name 'Batch Test Dva' -Slug 'batch-test-dva' -Email 'batch.two@example.com' -Phone '+421900111002' | Out-Null
        New-BatchSelfTestBrokerFolder -Parent $base -Name 'Batch Test Tri' -Slug 'batch-test-tri' -Email 'batch.three@example.com' -Phone '+421900111003' | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $base 'Neplatny Broker') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $base 'pomocny-subor.txt') -Value 'ignore' -Encoding UTF8
        $scan = Get-BatchScan $base
        if ($scan.total -ne 4) { throw "Batch discovery očakával 4 priečinky, našiel $($scan.total)" }
        if ($scan.new -ne 3) { throw "Batch discovery očakával 3 nových, našiel $($scan.new)" }
        if ($scan.invalid -ne 1) { throw "Batch discovery očakával 1 invalid, našiel $($scan.invalid)" }
        Write-Log 'PASS BatchDiscoverySelfTest'
        if (-not $Silent) { Write-Host 'PASS BatchDiscoverySelfTest' }
    } finally {
        [Environment]::SetEnvironmentVariable('WFM_BATCH_SKIP_HTTP', $oldSkip, 'Process')
        if (Test-Path -LiteralPath $base) { Remove-Item -LiteralPath $base -Recurse -Force }
    }
}

function Invoke-BatchAllowlistSelfTest {
    $base = Join-Path $ProjectRoot ("work\tests\batch-allowlist-{0}" -f (Get-Date -Format 'yyyyMMddHHmmssfff'))
    New-Item -ItemType Directory -Path $base -Force | Out-Null
    try {
        Invoke-CommandInDirectory $base 'git.exe' @('init') | Out-Null
        Invoke-CommandInDirectory $base 'git.exe' @('config', 'user.email', 'test@example.com') | Out-Null
        Invoke-CommandInDirectory $base 'git.exe' @('config', 'user.name', 'WFM Test') | Out-Null
        Set-Content -LiteralPath (Join-Path $base 'README.md') -Value 'test' -Encoding UTF8
        Invoke-CommandInDirectory $base 'git.exe' @('add', 'README.md') | Out-Null
        Invoke-CommandInDirectory $base 'git.exe' @('commit', '-m', 'Initial') | Out-Null
        foreach ($slug in @('batch-a','batch-b')) {
            foreach ($relative in (Get-PublishAllowedPaths $slug)) {
                $file = Join-Path $base ($relative -replace '/', [System.IO.Path]::DirectorySeparatorChar)
                New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force | Out-Null
                if ($relative -like '*.jpg') { [System.IO.File]::WriteAllBytes($file, [byte[]](0xFF,0xD8,0xFF,0xD9)) }
                else { Set-Content -LiteralPath $file -Value '{}' -Encoding UTF8 }
            }
        }
        Assert-PublishPathsOnly -RepoRoot $base -Slugs @('batch-a','batch-b')
        Set-Content -LiteralPath (Join-Path $base 'dist-leak.txt') -Value 'bad' -Encoding UTF8
        try {
            Assert-PublishPathsOnly -RepoRoot $base -Slugs @('batch-a','batch-b')
            throw 'Batch allowlist nezachytil nepovolenú cestu.'
        } catch {
            if ($_.Exception.Message -eq 'Batch allowlist nezachytil nepovolenú cestu.') { throw }
        }
        Write-Log 'PASS BatchAllowlistSelfTest'
        if (-not $Silent) { Write-Host 'PASS BatchAllowlistSelfTest' }
    } finally {
        if (Test-Path -LiteralPath $base) { Remove-Item -LiteralPath $base -Recurse -Force }
    }
}

function Invoke-BatchResultFileSelfTest {
    $file = Join-Path $LogsDir ("batch-result-selftest-{0}.json" -f (Get-Date -Format 'yyyyMMddHHmmssfff'))
    $batch = [pscustomobject]@{
        total = 3
        new = 1
        updated = 1
        skipped = 1
        invalid = 0
        broken = 0
        published = 2
        publishedCount = 2
        publishable = 2
        baseSha = 'base-sha-test'
        planHash = 'plan-hash-test'
        brokers = @(
            [pscustomobject]@{ slug = 'batch-a'; displayName = 'Batch A'; classification = 'NOT_PUBLISHED'; result = 'PASS'; publicUrl = Get-PublicBrokerUrl 'batch-a' },
            [pscustomobject]@{ slug = 'batch-b'; displayName = 'Batch B'; classification = 'PUBLISHED_OUTDATED'; result = 'PASS'; publicUrl = Get-PublicBrokerUrl 'batch-b' }
        )
    }
    Write-ResultFile -Path $file -Status 'PASS' -Slug '' -Published $true -Message 'Batch PASS' -Mode 'BATCH' -Batch $batch -Phase 'VERIFY'
    $result = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($result.mode -ne 'BATCH') { throw 'Batch ResultFile nemá mode=BATCH.' }
    foreach ($name in @('total','new','updated','skipped','invalid','broken','published','publishedCount','publishable','baseSha','planHash','brokers','logFile')) {
        if ($result.PSObject.Properties.Name -notcontains $name) { throw "Batch ResultFile neobsahuje $name" }
    }
    Remove-Item -LiteralPath $file -Force
    Write-Log 'PASS BatchResultFileSelfTest'
    if (-not $Silent) { Write-Host 'PASS BatchResultFileSelfTest' }
}

function Invoke-BatchEmptyCollectionSelfTest {
    $paths = @(Get-PublishAllowedPathsForSlugs -Slugs @())
    if ($paths.Count -ne 0) { throw "Prázdny batch allowlist vrátil neočakávané cesty: $($paths -join ',')" }
    try {
        Invoke-IsolatedPublishCore -Items @() -Mode 'BATCH' -SourceParentFolder $ProjectRoot | Out-Null
        throw 'Prázdny Invoke-IsolatedPublishCore mal skončiť bezpečnou chybou bez binding exception.'
    } catch {
        if ($_.Exception.Message -match 'Cannot bind argument to parameter') { throw }
        if ($_.Exception.Message -notmatch 'Nie je čo publikovať') { throw }
    }
    $file = Join-Path $LogsDir ("batch-empty-selftest-{0}.json" -f (Get-Date -Format 'yyyyMMddHHmmssfff'))
    $batch = [pscustomobject]@{
        total = 12
        new = 0
        updated = 0
        skipped = 12
        invalid = 0
        broken = 0
        published = 0
        publishedCount = 0
        publishable = 0
        baseSha = 'base-sha-empty'
        planHash = 'plan-hash-empty'
        brokers = @()
    }
    Write-ResultFile -Path $file -Status 'PASS' -Slug '' -Published $false -Message 'Všetci makléri sú už publikovaní a aktuálni.' -Mode 'BATCH' -Batch $batch -Phase 'PREFLIGHT'
    $result = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($result.status -ne 'PASS') { throw 'Empty ResultFile nemá status PASS.' }
    if ([bool]$result.published) { throw 'Empty ResultFile nesmie mať published=true.' }
    if ([int]$result.publishedCount -ne 0) { throw 'Empty ResultFile nemá publishedCount=0.' }
    if (@($result.brokers).Count -ne 0) { throw 'Empty ResultFile nemá prázdne brokers pole.' }
    Remove-Item -LiteralPath $file -Force
    Write-Log 'PASS BatchEmptyCollectionSelfTest'
    if (-not $Silent) { Write-Host 'PASS BatchEmptyCollectionSelfTest' }
}

function Invoke-PhotoCropSelfTest {
    $base = Join-Path $ProjectRoot ("work\tests\photo-crop-ps-{0}" -f (Get-Date -Format 'yyyyMMddHHmmssfff'))
    New-Item -ItemType Directory -Path $base -Force | Out-Null
    try {
        $photo = Join-Path $base 'face.svg'
        $svg = '<svg width="320" height="320" xmlns="http://www.w3.org/2000/svg"><rect width="100%" height="100%" fill="#0b253d"/><ellipse cx="160" cy="138" rx="44" ry="58" fill="#d99a75"/></svg>'
        [System.IO.File]::WriteAllText($photo, $svg, [System.Text.UTF8Encoding]::new($false))
        $analysis = Get-PhotoCropAnalysis -PhotoPath $photo
        if ($analysis.status -ne 'AUTO') { throw "PhotoCropSelfTest očakával AUTO, aktuálne $($analysis.status)." }
        if ([string]$analysis.photoPosition -notmatch '^[0-9]{1,3}(\.[0-9])?% [0-9]{1,3}(\.[0-9])?%$') { throw "PhotoCropSelfTest vrátil neplatnú pozíciu: $($analysis.photoPosition)" }
        Write-Log "PASS PhotoCropSelfTest photoPosition=$($analysis.photoPosition)"
        if (-not $Silent) { Write-Host "PASS PhotoCropSelfTest photoPosition=$($analysis.photoPosition)" }
    } finally {
        if (Test-Path -LiteralPath $base) { Remove-Item -LiteralPath $base -Recurse -Force }
    }
}

try {
    Write-Log "START ProjectRoot=$ProjectRoot PowerShell=$($PSVersionTable.PSVersion)"
    Remove-OldLogs
    if ($ValidationSelfTest) {
        Invoke-ValidationSelfTest
        Write-Log 'PASS'
        exit 0
    }
    if ($BrokerLoadSelfTest) {
        if (-not $BrokerFolder) { throw "-BrokerFolder je povinný pre -BrokerLoadSelfTest." }
        Invoke-BrokerLoadSelfTest $BrokerFolder
        Write-Log 'PASS'
        exit 0
    }
    if ($GuiLoadSelfTest) {
        Start-Gui
        Write-Log 'PASS'
        exit 0
    }
    if ($GuiGenerateSelfTest) {
        Start-Gui
        Write-Log 'PASS'
        exit 0
    }
    if ($GuiPhotoPositionSelfTest) {
        Start-Gui
        Write-Log 'PASS'
        exit 0
    }
    if ($GuiAutoFaceCropSelfTest) {
        Start-Gui
        Write-Log 'PASS'
        exit 0
    }
    if ($PhotoCropSelfTest) {
        Invoke-PhotoCropSelfTest
        Write-Log 'PASS'
        exit 0
    }
    if ($PublishPlanSelfTest) {
        Invoke-PublishPlanSelfTest
        Write-Log 'PASS'
        exit 0
    }
    if ($PublishWorktreeIsolationSelfTest) {
        Invoke-PublishWorktreeIsolationSelfTest
        Write-Log 'PASS'
        exit 0
    }
    if ($BatchDiscoverySelfTest) {
        Invoke-BatchDiscoverySelfTest
        Write-Log 'PASS'
        exit 0
    }
    if ($BatchAllowlistSelfTest) {
        Invoke-BatchAllowlistSelfTest
        Write-Log 'PASS'
        exit 0
    }
    if ($BatchResultFileSelfTest) {
        Invoke-BatchResultFileSelfTest
        Write-Log 'PASS'
        exit 0
    }
    if ($BatchEmptyCollectionSelfTest) {
        Invoke-BatchEmptyCollectionSelfTest
        Write-Log 'PASS'
        exit 0
    }
    if ($PublicPreview404SelfTest) {
        Invoke-PublicPreview404SelfTest
        Write-Log 'PASS'
        exit 0
    }
    if ($BatchFolder) {
        if (-not $Publish) { throw "-Publish je povinný pre hromadné publikovanie v automatickom režime." }
        $published = Invoke-IsolatedBatchPublish -Folder $BatchFolder -SkipInvalid ([bool]$SkipInvalid) -ExpectedBaseSha $ExpectedBatchBaseSha -ExpectedPlanHash $ExpectedBatchPlanHash
        if ($ResultFile) {
            $publishedBrokers = @($published.brokers)
            $publishedCount = if ($published.PSObject.Properties.Name -contains 'publishedCount') { [int]$published.publishedCount } else { $publishedBrokers.Count }
            $batch = [pscustomobject]@{
                total = if ($published.PSObject.Properties.Name -contains 'total') { [int]$published.total } else { $publishedBrokers.Count }
                new = if ($published.PSObject.Properties.Name -contains 'new') { [int]$published.new } else { @($publishedBrokers | Where-Object { $_.classification -eq 'NOT_PUBLISHED' }).Count }
                updated = if ($published.PSObject.Properties.Name -contains 'updated') { [int]$published.updated } else { @($publishedBrokers | Where-Object { $_.classification -eq 'PUBLISHED_OUTDATED' }).Count }
                skipped = if ($published.PSObject.Properties.Name -contains 'skipped') { [int]$published.skipped } else { 0 }
                invalid = if ($published.PSObject.Properties.Name -contains 'invalid') { [int]$published.invalid } else { 0 }
                broken = if ($published.PSObject.Properties.Name -contains 'broken') { [int]$published.broken } else { 0 }
                publishable = if ($published.PSObject.Properties.Name -contains 'publishable') { [int]$published.publishable } else { $publishedBrokers.Count }
                published = $publishedCount
                publishedCount = $publishedCount
                baseSha = if ($published.PSObject.Properties.Name -contains 'baseSha') { [string]$published.baseSha } else { '' }
                planHash = if ($published.PSObject.Properties.Name -contains 'planHash') { [string]$published.planHash } else { '' }
                previousBaseSha = if ($published.PSObject.Properties.Name -contains 'previousBaseSha') { [string]$published.previousBaseSha } else { '' }
                previousPlanHash = if ($published.PSObject.Properties.Name -contains 'previousPlanHash') { [string]$published.previousPlanHash } else { '' }
                brokers = @($publishedBrokers | ForEach-Object {
                    [pscustomobject]@{
                        slug = [string]$_.slug
                        displayName = [string]$_.displayName
                        classification = [string]$_.classification
                        result = 'PASS'
                        publicUrl = Get-PublicBrokerUrl ([string]$_.slug)
                    }
                })
            }
            Write-ResultFile `
                -Path $ResultFile `
                -Status ([string]$published.status) `
                -Slug '' `
                -Published ([bool]$published.published) `
                -Message $published.message `
                -Mode 'BATCH' `
                -Phase ([string]$published.phase) `
                -PublicUrl '' `
                -PublishBranch ([string]$published.publishBranch) `
                -PrNumber ([string]$published.prNumber) `
                -PrUrl ([string]$published.prUrl) `
                -HeadSha ([string]$published.headSha) `
                -MergeSha ([string]$published.mergeSha) `
                -WorkflowRunUrl ([string]$published.workflowRunUrl) `
                -Batch $batch
        }
        Write-Log 'PASS'
        if (-not $Silent) { Write-Host "PASS. Log: $LogFile" }
        exit 0
    }
    if ($Generate) {
        if (-not $BrokerFolder) { throw "-BrokerFolder je povinný v automatickom režime." }
        $published = Invoke-GenerateCore -Folder $BrokerFolder -Broker $null -DoPublish ([bool]$Publish) -PreparedOverrideFile $OverrideFile -SkipImportTests ([bool]$SkipImportTests)
        if ($ResultFile) {
            $isPublished = [bool]$published
            $message = if ($isPublished) { [string]$published.message } else { 'Lokálne generovanie bolo dokončené.' }
            Write-ResultFile `
                -Path $ResultFile `
                -Status 'PASS' `
                -Slug (Get-ResultSlug $BrokerFolder $OverrideFile) `
                -Published $isPublished `
                -Message $message `
                -PublicUrl $(if ($isPublished) { [string]$published.publicUrl } else { '' }) `
                -PublishBranch $(if ($isPublished) { [string]$published.publishBranch } else { '' }) `
                -PrNumber $(if ($isPublished) { [string]$published.prNumber } else { '' }) `
                -PrUrl $(if ($isPublished) { [string]$published.prUrl } else { '' }) `
                -HeadSha $(if ($isPublished) { [string]$published.headSha } else { '' }) `
                -MergeSha $(if ($isPublished) { [string]$published.mergeSha } else { '' }) `
                -WorkflowRunUrl $(if ($isPublished) { [string]$published.workflowRunUrl } else { '' })
        }
        Write-Log 'PASS'
        if (-not $Silent) { Write-Host "PASS. Log: $LogFile" }
        exit 0
    }
    Start-Gui
    exit 0
} catch {
    Write-Log ("FAIL " + $_.Exception.Message)
    if ($ResultFile) {
        try {
            $detail = [string]$_.Exception.Message
            $phase = ''
            $match = [regex]::Match($detail, '^\[PUBLISH_PHASE=([A-Z]+)\]\s*(.*)$', [System.Text.RegularExpressions.RegexOptions]::Singleline)
            if ($match.Success) {
                $phase = $match.Groups[1].Value
                $detail = $match.Groups[2].Value
            }
            $summary = Get-FailureSummary $detail
            $mode = if ($BatchFolder) { 'BATCH' } else { 'SINGLE' }
            Write-ResultFile -Path $ResultFile -Status 'FAIL' -Slug (Get-ResultSlug $BrokerFolder $OverrideFile) -Published $false -Message $summary -Detail $detail -Phase $phase -Mode $mode
        } catch {
            Write-Log ("FAIL ResultFile zápis zlyhal: " + $_.Exception.Message)
        }
    }
    if (-not $Silent) {
        Write-Host ("FAIL " + $_.Exception.Message)
        Write-Host "Log: $LogFile"
        Read-Host "Stlačte Enter na ukončenie"
    }
    exit 1
}


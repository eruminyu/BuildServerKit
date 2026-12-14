param(
    [ValidateSet("QuickVerify", "FullPackage")]
    [string]$BuildMode = "QuickVerify",
    [string]$BranchName = "main",
    [string]$ClientConfig = "",
    [string]$ProjectDir = "",
    [string]$UE5Root = "",
    [string]$SharedAssets = "C:\BuildSystem\SharedAssets",
    [string]$ArchiveRoot = "C:\BuildArchive",
    [ValidateSet("", "Git", "PerforceHybrid")]
    [string]$VcsMode = "",
    [string]$Changelist = "",
    [string]$CommitAuthor = "",
    [string]$CommitMsg = "",
    [Nullable[bool]]$EnablePackageRetention = $null,
    [int]$MaxRetainedPackages = 0,
    [Nullable[bool]]$AutoUploadPackageToNas = $null,
    [string]$NasUploadTargetPath = "",
    [ValidateSet("", "folder", "zip")]
    [string]$NasUploadMode = "",
    [switch]$AllowEngineVersionMismatch,
    [Nullable[bool]]$AutoCleanCacheOnEngineUpgrade = $null,
    [switch]$CleanCacheOnEngineUpgrade
)

$ErrorActionPreference = "Continue"
$OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$env:P4CHARSET = "utf8"

# ==============================================================================
# 1. 설정 파일(build_manager_config.json) 또는 파라미터에서 경로/정책 로드
# ==============================================================================
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ConfigPath = Join-Path $ScriptDir "build_manager_config.json"
if (-not (Test-Path $ConfigPath)) {
    $ConfigPath = "C:\BuildSystem\Scripts\build_manager_config.json"
}

$Cfg = $null
if (Test-Path $ConfigPath) {
    try {
        $Cfg = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]::IsNullOrWhiteSpace($VcsMode) -and $Cfg.VcsMode) { $VcsMode = $Cfg.VcsMode }
        if ([string]::IsNullOrWhiteSpace($UE5Root) -and $Cfg.UE5Root) { $UE5Root = $Cfg.UE5Root }
        if ([string]::IsNullOrWhiteSpace($ProjectDir) -and $Cfg.ProjectDir) { $ProjectDir = $Cfg.ProjectDir }
        if ($Cfg.SharedAssetsDir) { $SharedAssets = $Cfg.SharedAssetsDir }
        if ($Cfg.ArchiveRoot) { $ArchiveRoot = $Cfg.ArchiveRoot }
        if ([string]::IsNullOrWhiteSpace($ClientConfig) -and $Cfg.ClientConfig) { $ClientConfig = $Cfg.ClientConfig }
        if ($null -eq $EnablePackageRetention -and $null -ne $Cfg.EnablePackageRetention) {
            $EnablePackageRetention = [bool]$Cfg.EnablePackageRetention
        }
        if ($MaxRetainedPackages -le 0 -and $Cfg.MaxRetainedPackages -gt 0) {
            $MaxRetainedPackages = [int]$Cfg.MaxRetainedPackages
        }
        if ($null -eq $AutoUploadPackageToNas -and $null -ne $Cfg.AutoUploadPackageToNas) {
            $AutoUploadPackageToNas = [bool]$Cfg.AutoUploadPackageToNas
        }
        if ([string]::IsNullOrWhiteSpace($NasUploadTargetPath) -and $Cfg.NasUploadTargetPath) {
            $NasUploadTargetPath = [string]$Cfg.NasUploadTargetPath
        }
        if ([string]::IsNullOrWhiteSpace($NasUploadMode) -and $Cfg.NasUploadMode) {
            $NasUploadMode = [string]$Cfg.NasUploadMode
        }
        if ($null -eq $AutoCleanCacheOnEngineUpgrade -and $null -ne $Cfg.AutoCleanCacheOnEngineUpgrade) {
            $AutoCleanCacheOnEngineUpgrade = [bool]$Cfg.AutoCleanCacheOnEngineUpgrade
        }
    } catch {}
}

if ($CleanCacheOnEngineUpgrade) { $AutoCleanCacheOnEngineUpgrade = $true }
if ($null -eq $AutoCleanCacheOnEngineUpgrade) { $AutoCleanCacheOnEngineUpgrade = $false }

function Get-UEEngineVersionInfo {
    param([string]$EngineRoot)
    $FolderName = if (-not [string]::IsNullOrWhiteSpace($EngineRoot)) { Split-Path -Leaf $EngineRoot } else { "" }
    if (-not [string]::IsNullOrWhiteSpace($EngineRoot)) {
        $VerFile = Join-Path $EngineRoot "Engine\Build\Build.version"
        if (Test-Path -LiteralPath $VerFile) {
            try {
                $RawJson = (Get-Content -LiteralPath $VerFile -Raw -Encoding UTF8).TrimStart([char]0xFEFF)
                $Parsed = $RawJson | ConvertFrom-Json
                if ($null -ne $Parsed.MajorVersion -and $null -ne $Parsed.MinorVersion) {
                    $Maj = [int]$Parsed.MajorVersion
                    $Min = [int]$Parsed.MinorVersion
                    $HasPatch = ($null -ne $Parsed.PatchVersion)
                    $Pat = if ($HasPatch) { [int]$Parsed.PatchVersion } else { 0 }
                    return [PSCustomObject]@{
                        Version    = if ($HasPatch) { "$Maj.$Min.$Pat" } else { "$Maj.$Min" }
                        MajorMinor = "$Maj.$Min"
                        Major      = $Maj
                        Minor      = $Min
                        Patch      = $Pat
                        HasVersion = $true
                        Source     = "build.version"
                    }
                }
            } catch {}
        }
    }

    if ($FolderName -match 'UE[_-]?(\d+)\.(\d+)(?:\.(\d+))?' -or $FolderName -match '(\d+)\.(\d+)(?:\.(\d+))?') {
        $Maj = [int]$Matches[1]
        $Min = [int]$Matches[2]
        $HasPatch = ($Matches.Count -gt 3 -and -not [string]::IsNullOrWhiteSpace($Matches[3]))
        $Pat = if ($HasPatch) { [int]$Matches[3] } else { 0 }
        return [PSCustomObject]@{
            Version    = if ($HasPatch) { "$Maj.$Min.$Pat" } else { "$Maj.$Min" }
            MajorMinor = "$Maj.$Min"
            Major      = $Maj
            Minor      = $Min
            Patch      = $Pat
            HasVersion = $true
            Source     = "folder"
        }
    }

    return [PSCustomObject]@{
        Version    = $FolderName
        MajorMinor = ""
        Major      = -1
        Minor      = -1
        Patch      = -1
        HasVersion = $false
        Source     = "unknown"
    }
}

function Get-UProjectEngineAssociation {
    param([string]$UProjectPath)
    if ([string]::IsNullOrWhiteSpace($UProjectPath) -or -not (Test-Path -LiteralPath $UProjectPath)) { return $null }
    try {
        $RawJson = (Get-Content -LiteralPath $UProjectPath -Raw -Encoding UTF8).TrimStart([char]0xFEFF)
        $Parsed = $RawJson | ConvertFrom-Json
        $RawAssoc = if ($null -ne $Parsed.EngineAssociation) { ([string]$Parsed.EngineAssociation).Trim() } else { "" }
        if ($RawAssoc -match '^(\d+)\.(\d+)(?:\.\d+)?$') {
            $Maj = [int]$Matches[1]
            $Min = [int]$Matches[2]
            return [PSCustomObject]@{
                Raw        = $RawAssoc
                MajorMinor = "$Maj.$Min"
                Major      = $Maj
                Minor      = $Min
                IsGuid     = $false
            }
        }
        return [PSCustomObject]@{
            Raw        = $RawAssoc
            MajorMinor = ""
            Major      = -1
            Minor      = -1
            IsGuid     = ($RawAssoc -match '^\{[0-9a-fA-F-]+\}$')
        }
    } catch {
        return $null
    }
}

function Get-DetectedUE5Installations {
    param(
        [string]$ConfiguredRoot = "",
        [string]$LauncherInstalledPath = "C:\ProgramData\Epic\UnrealEngineLauncher\LauncherInstalled.dat",
        [string]$UserProfileDir = $env:USERPROFILE,
        [string[]]$ScanDrives = @("C:", "D:", "E:", "F:"),
        [switch]$SkipRegistry
    )

    $FoundMap = New-Object 'System.Collections.Generic.Dictionary[string, object]' ([System.StringComparer]::OrdinalIgnoreCase)

    $AddCandidate = {
        param([string]$RawPath, [string]$SourceTag, [bool]$AllowAnyMajor = $false)
        if ([string]::IsNullOrWhiteSpace($RawPath)) { return }
        $Clean = $RawPath.Trim().Trim('"')
        if ([string]::IsNullOrWhiteSpace($Clean)) { return }
        $Expanded = [Environment]::ExpandEnvironmentVariables($Clean)
        try {
            $Norm = [System.IO.Path]::GetFullPath($Expanded)
            if ($Norm.Length -gt 3) { $Norm = $Norm.TrimEnd('\', '/') }
        } catch { return }

        $RunUatPath = Join-Path $Norm "Engine\Build\BatchFiles\RunUAT.bat"
        if (-not (Test-Path -LiteralPath $RunUatPath)) { return }

        $VerInfo = Get-UEEngineVersionInfo -EngineRoot $Norm
        if (-not $AllowAnyMajor -and $VerInfo.HasVersion -and $VerInfo.Major -lt 5) { return }

        if ($FoundMap.ContainsKey($Norm)) {
            $Existing = $FoundMap[$Norm]
            if ($SourceTag -and ($Existing.Sources -notcontains $SourceTag)) {
                $Existing.Sources += $SourceTag
            }
            return
        }

        $FoundMap[$Norm] = [PSCustomObject]@{
            Path          = $Norm
            Version       = $VerInfo.Version
            MajorMinor    = $VerInfo.MajorMinor
            Major         = $VerInfo.Major
            Minor         = $VerInfo.Minor
            Patch         = $VerInfo.Patch
            HasVersion    = $VerInfo.HasVersion
            VersionSource = $VerInfo.Source
            Sources       = @($SourceTag)
            RunUAT        = $RunUatPath
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($ConfiguredRoot)) {
        & $AddCandidate $ConfiguredRoot "configured" $true
    }

    if (-not $SkipRegistry) {
        # 1) HKCU\SOFTWARE\Epic Games\Unreal Engine\Builds (REG_SZ 값 전체)
        try {
            $HkcuKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("SOFTWARE\Epic Games\Unreal Engine\Builds")
            if ($null -ne $HkcuKey) {
                try {
                    foreach ($ValName in $HkcuKey.GetValueNames()) {
                        $Kind = $HkcuKey.GetValueKind($ValName)
                        if ($Kind -eq [Microsoft.Win32.RegistryValueKind]::String -or $Kind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString) {
                            $ValData = [string]$HkcuKey.GetValue($ValName, "")
                            & $AddCandidate $ValData "hkcu" $false
                        }
                    }
                } finally {
                    $HkcuKey.Dispose()
                }
            }
        } catch {}

        # 2) HKLM\SOFTWARE\EpicGames\Unreal Engine (InstalledDirectory)
        try {
            $HklmKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("SOFTWARE\EpicGames\Unreal Engine")
            if ($null -ne $HklmKey) {
                try {
                    foreach ($SubName in $HklmKey.GetSubKeyNames()) {
                        $SubKey = $HklmKey.OpenSubKey($SubName)
                        if ($null -ne $SubKey) {
                            try {
                                $InstDir = [string]$SubKey.GetValue("InstalledDirectory", "")
                                & $AddCandidate $InstDir "hklm" $false
                            } finally {
                                $SubKey.Dispose()
                            }
                        }
                    }
                } finally {
                    $HklmKey.Dispose()
                }
            }
        } catch {}
    }

    # 3) C:\ProgramData\Epic\UnrealEngineLauncher\LauncherInstalled.dat
    if (-not [string]::IsNullOrWhiteSpace($LauncherInstalledPath) -and (Test-Path -LiteralPath $LauncherInstalledPath)) {
        try {
            $RawDat = (Get-Content -LiteralPath $LauncherInstalledPath -Raw -Encoding UTF8).TrimStart([char]0xFEFF)
            $DatObj = $RawDat | ConvertFrom-Json
            if ($DatObj -and $DatObj.InstallationList) {
                foreach ($Item in @($DatObj.InstallationList)) {
                    if ($Item -and ([string]$Item.AppName -match '^UE[_-]?5') -and $Item.InstallLocation) {
                        & $AddCandidate ([string]$Item.InstallLocation) "launcher" $false
                    }
                }
            }
        } catch {}
    }

    # 4) 폴더 스캔: C:~F: 공용 폴더 + 드라이브 직하 UE_5*(및 1단계 중첩 UE_5*\UE_5*) + %USERPROFILE%\Epic Games
    $ScanUe5Parent = {
        param([string]$ParentDir, [bool]$IncludeNested = $false, [bool]$CheckSelf = $false)
        if ([string]::IsNullOrWhiteSpace($ParentDir) -or -not (Test-Path -LiteralPath $ParentDir)) { return }
        if ($CheckSelf) { & $AddCandidate $ParentDir "scan" $false }
        $ChildDirs = @(Get-ChildItem -LiteralPath $ParentDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^UE[_-]?5' })
        foreach ($Dir in $ChildDirs) {
            & $AddCandidate $Dir.FullName "scan" $false
            if ($IncludeNested) {
                $NestedDirs = @(Get-ChildItem -LiteralPath $Dir.FullName -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^UE[_-]?5' })
                foreach ($Sub in $NestedDirs) {
                    & $AddCandidate $Sub.FullName "scan" $false
                }
            }
        }
    }

    foreach ($Drive in $ScanDrives) {
        $DriveRoot = if ($Drive.EndsWith("\")) { $Drive } else { "$Drive\" }
        if (-not (Test-Path -LiteralPath $DriveRoot)) { continue }
        & $ScanUe5Parent ([System.IO.Path]::Combine($DriveRoot, "Program Files\Epic Games")) $false $false
        & $ScanUe5Parent ([System.IO.Path]::Combine($DriveRoot, "Epic Games")) $false $false
        & $ScanUe5Parent ([System.IO.Path]::Combine($DriveRoot, "UnrealEngine")) $false $true
        & $ScanUe5Parent $DriveRoot $true $false
    }

    if (-not [string]::IsNullOrWhiteSpace($UserProfileDir)) {
        & $ScanUe5Parent (Join-Path $UserProfileDir "Epic Games") $true $false
    }

    $Sorted = @($FoundMap.Values | Sort-Object `
        @{ Expression = { if ($_.HasVersion) { 1 } else { 0 } }; Descending = $true }, `
        @{ Expression = { $_.Major }; Descending = $true }, `
        @{ Expression = { $_.Minor }; Descending = $true }, `
        @{ Expression = { $_.Patch }; Descending = $true }, `
        @{ Expression = { $_.Version }; Descending = $true }, `
        @{ Expression = { $_.Path }; Descending = $false })

    return $Sorted
}

function Get-PreviousEngineMajorMinor {
    param([string]$TargetProjectDir)
    if ([string]::IsNullOrWhiteSpace($TargetProjectDir) -or -not (Test-Path -LiteralPath $TargetProjectDir)) { return $null }

    $MarkerPath = Join-Path $TargetProjectDir "Saved\.bsk_last_engine_version.json"
    if (Test-Path -LiteralPath $MarkerPath) {
        try {
            $Raw = (Get-Content -LiteralPath $MarkerPath -Raw -Encoding UTF8).TrimStart([char]0xFEFF)
            $Obj = $Raw | ConvertFrom-Json
            $Cand = if ($Obj.engineMajorMinor) { [string]$Obj.engineMajorMinor } else { [string]$Obj.engineVersion }
            if ($Cand -match '^(\d+)\.(\d+)') {
                return [PSCustomObject]@{ MajorMinor = "$($Matches[1]).$($Matches[2])"; Source = "marker" }
            }
        } catch {}
    }

    $RulesDir = Join-Path $TargetProjectDir "Intermediate\Build\BuildRules"
    if (Test-Path -LiteralPath $RulesDir) {
        $Manifests = @(Get-ChildItem -LiteralPath $RulesDir -Filter "*ModuleRulesManifest.json" -File -ErrorAction SilentlyContinue)
        foreach ($Mf in $Manifests) {
            try {
                $Raw = (Get-Content -LiteralPath $Mf.FullName -Raw -Encoding UTF8).TrimStart([char]0xFEFF)
                $Obj = $Raw | ConvertFrom-Json
                if ($Obj.EngineVersion -and ([string]$Obj.EngineVersion -match '^(\d+)\.(\d+)')) {
                    return [PSCustomObject]@{ MajorMinor = "$($Matches[1]).$($Matches[2])"; Source = "manifest" }
                }
            } catch {}
        }
    }
    return $null
}

if ([string]::IsNullOrWhiteSpace($VcsMode)) { $VcsMode = if (-not [string]::IsNullOrWhiteSpace($Changelist)) { "PerforceHybrid" } else { "Git" } }
if ([string]::IsNullOrWhiteSpace($ClientConfig)) { $ClientConfig = "Development" }
if ($null -eq $EnablePackageRetention) { $EnablePackageRetention = $true }
if ($MaxRetainedPackages -le 0) { $MaxRetainedPackages = 10 }
if ($null -eq $AutoUploadPackageToNas) { $AutoUploadPackageToNas = $false }
if ([string]::IsNullOrWhiteSpace($NasUploadMode)) { $NasUploadMode = "folder" }

if ([string]::IsNullOrWhiteSpace($ProjectDir)) {
    $FirstRepo = Get-ChildItem -Path "C:\BuildSystem\Workspace" -Directory -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($FirstRepo) { $ProjectDir = $FirstRepo.FullName }
}

$DetectedUE5List = $null
if ([string]::IsNullOrWhiteSpace($UE5Root)) {
    # 배포 호환성: 레지스트리(HKCU/HKLM) · LauncherInstalled.dat · 폴더 스캔 통합 탐지
    $DetectedUE5List = @(Get-DetectedUE5Installations)
    if ($DetectedUE5List.Count -gt 0) {
        $PreferredByProject = $null
        if (-not [string]::IsNullOrWhiteSpace($ProjectDir) -and (Test-Path -LiteralPath $ProjectDir)) {
            $PreUProj = @(Get-ChildItem -LiteralPath $ProjectDir -Filter "*.uproject" -File -ErrorAction SilentlyContinue)
            if ($PreUProj.Count -eq 1) {
                $PreAssoc = Get-UProjectEngineAssociation -UProjectPath $PreUProj[0].FullName
                if ($PreAssoc -and -not [string]::IsNullOrWhiteSpace($PreAssoc.MajorMinor)) {
                    $PreferredByProject = $DetectedUE5List | Where-Object { $_.MajorMinor -eq $PreAssoc.MajorMinor } | Select-Object -First 1
                }
            }
        }
        if ($PreferredByProject) {
            $UE5Root = $PreferredByProject.Path
            Write-Host "[UE5 자동 탐지] 프로젝트 EngineAssociation(UE $($PreferredByProject.MajorMinor)) 일치 엔진 선택: $UE5Root" -ForegroundColor DarkCyan
        } else {
            $UE5Root = $DetectedUE5List[0].Path
            Write-Host "[UE5 자동 탐지] 최신 설치 엔진 선택 (UE $($DetectedUE5List[0].Version)): $UE5Root" -ForegroundColor DarkCyan
        }
    }
}
if ([string]::IsNullOrWhiteSpace($UE5Root)) { $UE5Root = "C:\Program Files\Epic Games\UE_5.5" }

$RunUAT = "$UE5Root\Engine\Build\BatchFiles\RunUAT.bat"
if (-not (Test-Path $RunUAT)) {
    Write-Error "RunUAT.bat 경로를 찾을 수 없습니다: $RunUAT"
    exit 1
}

# 프로젝트 폴더 내 *.uproject 자동 탐색 (2개 이상 혼재 시 명확한 안내 출력)
$UProjectItems = @(Get-ChildItem -Path $ProjectDir -Filter "*.uproject" -File -ErrorAction SilentlyContinue)
if ($UProjectItems.Count -eq 0) {
    Write-Error "워크스페이스 경로에서 .uproject 파일을 찾을 수 없습니다: $ProjectDir`n  -> [알림·설정]의 프로젝트 폴더(ProjectDir)가 ws-build-full의 Root와 일치하는지 확인하고, 'p4 -p localhost:1666 -u p4bot -c ws-build-full sync -f //...#head'로 동기화하세요."
    exit 1
}
if ($UProjectItems.Count -gt 1) {
    $Names = ($UProjectItems | ForEach-Object { $_.Name }) -join ", "
    Write-Error "프로젝트 폴더($ProjectDir) 안에 .uproject 파일이 여러 개 섞여 있습니다: $Names`n  -> 이전 프로젝트 잔여 파일이 남아 있어 UAT 빌드가 충돌합니다. 폴더를 비운 뒤 'p4 -p localhost:1666 -u p4bot -c ws-build-full sync -f //...#head'로 깨끗하게 재동기화하세요."
    exit 1
}
$UProjectItem = $UProjectItems[0]
$UProjectFile = $UProjectItem.FullName
$ProjectName  = $UProjectItem.BaseName

# .uproject EngineAssociation vs UE5Root\Engine\Build\Build.version 사전 검증
$EngineVerInfo = Get-UEEngineVersionInfo -EngineRoot $UE5Root
$ProjectAssoc  = Get-UProjectEngineAssociation -UProjectPath $UProjectFile
if ($ProjectAssoc -and -not [string]::IsNullOrWhiteSpace($ProjectAssoc.MajorMinor) -and -not [string]::IsNullOrWhiteSpace($EngineVerInfo.MajorMinor)) {
    if ($ProjectAssoc.MajorMinor -ne $EngineVerInfo.MajorMinor) {
        if ($null -eq $DetectedUE5List) {
            $DetectedUE5List = @(Get-DetectedUE5Installations -ConfiguredRoot $UE5Root)
        }
        $MatchingEngines = @($DetectedUE5List | Where-Object { $_.MajorMinor -eq $ProjectAssoc.MajorMinor })
        $EngVerText = if ($EngineVerInfo.Version -and $EngineVerInfo.Version -ne $EngineVerInfo.MajorMinor) {
            "UE $($EngineVerInfo.MajorMinor) ($($EngineVerInfo.Version))"
        } else {
            "UE $($EngineVerInfo.MajorMinor)"
        }
        $MismatchLines = @(
            "엔진 버전 불일치: 프로젝트($($UProjectItem.Name))는 UE $($ProjectAssoc.MajorMinor)이지만 설정된 UE5Root는 $EngVerText 입니다.",
            "설정된 UE5Root: $UE5Root"
        )
        if ($MatchingEngines.Count -gt 0) {
            $MatchPaths = ($MatchingEngines | ForEach-Object { $_.Path }) -join ", "
            $MismatchLines += "감지된 일치 엔진(UE $($ProjectAssoc.MajorMinor)): $MatchPaths"
            $MismatchLines += "  -> build_manager_config.json 또는 -UE5Root를 일치하는 UE $($ProjectAssoc.MajorMinor) 경로로 변경한 뒤 다시 실행하세요. (강제 진행: -AllowEngineVersionMismatch)"
        } else {
            $MismatchLines += "이 PC에서 UE $($ProjectAssoc.MajorMinor) 설치 경로를 감지하지 못했습니다. UE $($ProjectAssoc.MajorMinor) 설치 여부 및 UE5Root를 확인하세요."
        }
        $MismatchMsg = $MismatchLines -join "`n"
        if (-not $AllowEngineVersionMismatch) {
            Write-Error $MismatchMsg
            exit 1
        }
        Write-Warning "[엔진 버전 불일치 우회 경고] $MismatchMsg"
    }
}

Set-Location $ProjectDir

# ==============================================================================
# 2. 현재 버전 메타데이터 수집 (Perforce CL 또는 Git + GitHub API 폴백)
# ==============================================================================
$SafeBranch = ($BranchName -replace '^origin/', '') -replace '[\\/:*?"<>|]', '_'
$CommitHash = ""

if ($VcsMode -eq "PerforceHybrid") {
    $P4Port   = if ($Cfg -and $Cfg.P4Port) { $Cfg.P4Port } else { "localhost:1666" }
    $P4User   = if ($Cfg -and $Cfg.P4User) { $Cfg.P4User } else { "p4bot" }
    $P4Stream = if ($Cfg -and $Cfg.P4Stream) { $Cfg.P4Stream.TrimEnd('/') } else { "" }

    if ([string]::IsNullOrWhiteSpace($Changelist) -and (Get-Command p4 -ErrorAction SilentlyContinue) -and -not [string]::IsNullOrWhiteSpace($P4Stream)) {
        try {
            $HeadLines = & p4 -p $P4Port -u $P4User -ztag changes -s submitted -m 1 "$P4Stream/..." 2>$null
            foreach ($L in $HeadLines) {
                if ($L -match '^\.\.\.\s+change\s+(\d+)$') { $Changelist = $Matches[1]; break }
            }
        } catch {}
    }

    if (-not [string]::IsNullOrWhiteSpace($Changelist)) {
        $CommitHash = "CL$Changelist"
        if (([string]::IsNullOrWhiteSpace($CommitAuthor) -or [string]::IsNullOrWhiteSpace($CommitMsg)) -and (Get-Command p4 -ErrorAction SilentlyContinue)) {
            try {
                $DescLines = & p4 -p $P4Port -u $P4User -ztag describe -s $Changelist 2>$null
                foreach ($L in $DescLines) {
                    if ([string]::IsNullOrWhiteSpace($CommitAuthor) -and $L -match '^\.\.\.\s+user\s+(.+)$') {
                        $CommitAuthor = $Matches[1].Trim()
                    }
                    if ([string]::IsNullOrWhiteSpace($CommitMsg) -and $L -match '^\.\.\.\s+desc\s+(.+)$') {
                        $CommitMsg = $Matches[1].Trim()
                    }
                }
            } catch {}
        }
    }
} else {
    $CommitHash = (git -c safe.directory=* -c core.quotepath=false rev-parse --short HEAD 2>$null)
    if ($CommitHash) { $CommitHash = $CommitHash.Trim() }
    if ([string]::IsNullOrWhiteSpace($CommitAuthor)) {
        $CommitAuthor = (git -c safe.directory=* -c core.quotepath=false -c i18n.logOutputEncoding=utf-8 log -1 --pretty=format:"%an" 2>$null)
        if ($CommitAuthor) { $CommitAuthor = $CommitAuthor.Trim() }
    }
    if ([string]::IsNullOrWhiteSpace($CommitMsg)) {
        $CommitMsg = (git -c safe.directory=* -c core.quotepath=false -c i18n.logOutputEncoding=utf-8 log -1 --pretty=format:"%s" 2>$null)
        if ($CommitMsg) { $CommitMsg = $CommitMsg.Trim() }
    }

    if (([string]::IsNullOrWhiteSpace($CommitHash) -or [string]::IsNullOrWhiteSpace($CommitAuthor) -or [string]::IsNullOrWhiteSpace($CommitMsg)) -and $Cfg -and $Cfg.ConnectedRepoFullName -and $Cfg.GitHubAccessToken) {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $ApiUrl = "https://api.github.com/repos/$($Cfg.ConnectedRepoFullName)/commits/$([uri]::EscapeDataString($BranchName))"
            $GhResp = Invoke-RestMethod -Uri $ApiUrl -Headers @{ Authorization = "Bearer $($Cfg.GitHubAccessToken)"; "User-Agent" = "BuildServerKit" } -ErrorAction Stop
            if ([string]::IsNullOrWhiteSpace($CommitHash) -and $GhResp.sha) {
                $CommitHash = $GhResp.sha.Substring(0, [Math]::Min(7, $GhResp.sha.Length))
            }
            if ([string]::IsNullOrWhiteSpace($CommitAuthor)) {
                $AName  = $GhResp.commit.author.name
                $ALogin = $GhResp.author.login
                if ($AName -and $ALogin -and ($AName -ne $ALogin)) { $CommitAuthor = "$AName (@$ALogin)" }
                elseif ($ALogin) { $CommitAuthor = $ALogin }
                elseif ($AName) { $CommitAuthor = $AName }
            }
            if ([string]::IsNullOrWhiteSpace($CommitMsg) -and $GhResp.commit.message) {
                $CommitMsg = ($GhResp.commit.message -split "`r?`n")[0].Trim()
            }
        } catch {}
    }
}

if ([string]::IsNullOrWhiteSpace($CommitHash))   { $CommitHash = "latest" }
if ([string]::IsNullOrWhiteSpace($CommitAuthor)) { $CommitAuthor = if ($Cfg -and $Cfg.GitHubUser) { $Cfg.GitHubUser } else { $env:USERNAME } }
if ([string]::IsNullOrWhiteSpace($CommitMsg))    { $CommitMsg = "(커밋 메시지 없음)" }
$TimeStamp = Get-Date -Format "yyyy-MM-dd_HHmmss"

# ==============================================================================
# 3. 이번 빌드의 전수 로그 아카이브 폴더 생성
# ==============================================================================
$BuildId       = "${TimeStamp}_${BuildMode}_${SafeBranch}_${CommitHash}"
$LogArchiveDir = "$ArchiveRoot\Logs\$BuildId"
New-Item -ItemType Directory -Force -Path $LogArchiveDir | Out-Null

@"
Project Name  : $ProjectName
Engine Version: $(if ($EngineVerInfo -and $EngineVerInfo.Version) { $EngineVerInfo.Version } else { "unknown" })
VCS Mode      : $VcsMode
Build ID      : $BuildId
Build Mode    : $BuildMode
Client Config : $ClientConfig
Branch        : $BranchName
Version Ref   : $CommitHash
Commit Author : $CommitAuthor
Commit Message: $CommitMsg
Start Time    : $(Get-Date -Format "yyyy-MM-dd HH:mm:ss")
"@ | Out-File -FilePath "$LogArchiveDir\Build_Info.txt" -Encoding utf8

# ==============================================================================
# 4. 에셋 연결 (Git 단독 모드일 때만 .gitignore 제외 폴더 심볼릭 링크 연결)
# ==============================================================================
if ($VcsMode -ne "PerforceHybrid") {
    $GitIgnoreFile = Join-Path $ProjectDir ".gitignore"
    if (Test-Path $GitIgnoreFile) {
        $IgnoreLines = Get-Content $GitIgnoreFile -Encoding UTF8
        foreach ($Line in $IgnoreLines) {
            $Trimmed = $Line.Trim()
            if ($Trimmed -match '^Content/(.+?)(\/\*)?$') {
                $RelSubPath = $Matches[1].TrimEnd('/') -replace '/', '\'
                $TargetLink = Join-Path "$ProjectDir\Content" $RelSubPath
                $LeafName   = Split-Path -Leaf $TargetLink
                $SourceDir  = Join-Path $SharedAssets $LeafName

                if (-not (Test-Path $SourceDir)) {
                    New-Item -ItemType Directory -Force -Path $SourceDir | Out-Null
                }
                if (-not (Test-Path $TargetLink)) {
                    $ParentDir = Split-Path -Parent $TargetLink
                    if (-not (Test-Path $ParentDir)) {
                        New-Item -ItemType Directory -Force -Path $ParentDir | Out-Null
                    }
                    cmd /c mklink /J "`"$TargetLink`"" "`"$SourceDir`"" | Out-Null
                }
            }
        }
    }
} else {
    Write-Host "[PerforceHybrid] 대용량 에셋은 로컬 Perforce 워크스페이스에서 직접 동기화되므로 .gitignore 정션 연결을 건너뜁니다." -ForegroundColor DarkCyan
}

# 이전 빌드의 Saved/Logs 정리
if (Test-Path "$ProjectDir\Saved\Logs") {
    Remove-Item "$ProjectDir\Saved\Logs\*" -Recurse -Force -ErrorAction SilentlyContinue
}

# 엔진 Major.Minor 변경 시 QuickVerify(-iterate)의 낡은 Intermediate / Saved\Cooked 캐시 감지
$SkipIterateForUpgrade = $false
if ($BuildMode -eq "QuickVerify" -and $EngineVerInfo -and -not [string]::IsNullOrWhiteSpace($EngineVerInfo.MajorMinor)) {
    $PrevEngine = Get-PreviousEngineMajorMinor -TargetProjectDir $ProjectDir
    if ($PrevEngine -and $PrevEngine.MajorMinor -ne $EngineVerInfo.MajorMinor) {
        $StaleCacheDirs = @(@("Intermediate", "Saved\Cooked") | ForEach-Object {
            $Abs = Join-Path $ProjectDir $_
            if (Test-Path -LiteralPath $Abs) { [PSCustomObject]@{ Rel = $_; Abs = $Abs } }
        })
        if ($StaleCacheDirs.Count -gt 0) {
            $StaleNames = ($StaleCacheDirs | ForEach-Object { $_.Rel }) -join ", "
            if ($AutoCleanCacheOnEngineUpgrade) {
                Write-Warning "[엔진 버전 변경 감지: UE $($PrevEngine.MajorMinor) -> UE $($EngineVerInfo.MajorMinor)] 낡은 캐시($StaleNames)를 자동 정리하고 이번 QuickVerify는 비증분(-iterate 제외)으로 실행합니다."
                foreach ($DirItem in $StaleCacheDirs) {
                    try {
                        Remove-Item -LiteralPath $DirItem.Abs -Recurse -Force -ErrorAction Stop
                        Write-Host "  [캐시 정리 완료] $($DirItem.Abs)" -ForegroundColor DarkYellow
                    } catch {
                        Write-Warning "  [캐시 정리 실패] $($DirItem.Rel): $($_.Exception.Message)"
                    }
                }
                $SkipIterateForUpgrade = $true
            } else {
                Write-Warning "[엔진 버전 변경 감지: UE $($PrevEngine.MajorMinor) -> UE $($EngineVerInfo.MajorMinor)] QuickVerify(-iterate)에 이전 엔진의 낡은 캐시($StaleNames)가 남아 있어 컴파일·쿠킹 오류가 발생할 수 있습니다.`n  -> 권장 조치: 해당 폴더를 삭제하거나 -CleanCacheOnEngineUpgrade 스위치(또는 AutoCleanCacheOnEngineUpgrade 설정)를 활성화해 실행하세요."
            }
        }
    }
}

# ==============================================================================
# 5. 빌드 모드별 RunUAT.bat 인자 구성
# ==============================================================================
$UATLogFile = "$LogArchiveDir\Full_UAT_Console.log"
$PackageOutDir = $null

if ($BuildMode -eq "QuickVerify") {
    $UATArgs = @(
        "BuildCookRun",
        "-project=`"$UProjectFile`"",
        "-noP4",
        "-platform=Win64",
        "-clientconfig=$ClientConfig",
        "-build",
        "-cook"
    )
    if (-not $SkipIterateForUpgrade) {
        $UATArgs += "-iterate"
    }
    $UATArgs += @(
        "-skipstage",
        "-utf8output"
    )
} else {
    $PackageOutDir = "$ArchiveRoot\Packages\$BuildId"
    New-Item -ItemType Directory -Force -Path $PackageOutDir | Out-Null
    $UATArgs = @(
        "BuildCookRun",
        "-project=`"$UProjectFile`"",
        "-noP4",
        "-platform=Win64",
        "-clientconfig=$ClientConfig",
        "-build",
        "-cook",
        "-allmaps",
        "-stage",
        "-pak",
        "-archive",
        "-archivedirectory=`"$PackageOutDir`"",
        "-utf8output"
    )
}

# ==============================================================================
# 6. RunUAT 실행 및 모든 실시간 콘솔 로그를 파일로 동시 저장
# ==============================================================================
$StartTime = Get-Date
"" | Out-File -FilePath $UATLogFile -Encoding utf8 -NoNewline
& $RunUAT @UATArgs 2>&1 | ForEach-Object {
    Write-Host $_
    $_ | Out-File -FilePath $UATLogFile -Encoding utf8 -Append
}
$ExitCode = $LASTEXITCODE
$Elapsed = (Get-Date) - $StartTime
$Duration = "{0:D2}분 {1:D2}초" -f [int]$Elapsed.TotalMinutes, $Elapsed.Seconds
$NasUploadedDest = ""
$NasUploadStatus = ""

if ($ExitCode -eq 0 -and $EngineVerInfo -and -not [string]::IsNullOrWhiteSpace($EngineVerInfo.MajorMinor)) {
    try {
        $MarkerPath = Join-Path $ProjectDir "Saved\.bsk_last_engine_version.json"
        $MarkerParent = Split-Path -Parent $MarkerPath
        if (-not (Test-Path -LiteralPath $MarkerParent)) { New-Item -ItemType Directory -Force -Path $MarkerParent | Out-Null }
        $MarkerObj = [PSCustomObject]@{
            engineMajorMinor = $EngineVerInfo.MajorMinor
            engineVersion    = if ($EngineVerInfo.Version) { $EngineVerInfo.Version } else { $EngineVerInfo.MajorMinor }
            ue5Root          = $UE5Root
            updatedAt        = (Get-Date).ToUniversalTime().ToString("o")
        }
        $MarkerObj | ConvertTo-Json | Out-File -FilePath $MarkerPath -Encoding utf8
    } catch {}
}

# 패키징 성공 시: 게임 옵션 런처 동봉 + 선택적 NAS 자동 업로드 + 오래된 패키징 빌드 자동 보관 개수 정리
if ($BuildMode -eq "FullPackage" -and $ExitCode -eq 0 -and $PackageOutDir -and (Test-Path $PackageOutDir)) {
    $MgrExe = Join-Path $ScriptDir "UE_BuildManager.exe"
    if (-not (Test-Path $MgrExe)) { $MgrExe = "C:\BuildSystem\Scripts\UE_BuildManager.exe" }
    if (Test-Path $MgrExe) {
        $DefPreset = if ($Cfg -and $Cfg.DefaultQualityPreset) { $Cfg.DefaultQualityPreset } else { "Epic" }
        $DefRes    = if ($Cfg -and $Cfg.DefaultResolution)    { $Cfg.DefaultResolution }    else { "1920x1080" }
        $DefWin    = if ($Cfg -and $Cfg.DefaultWindowMode)    { $Cfg.DefaultWindowMode }    else { "WindowedFullscreen" }
        $DefFps    = if ($Cfg -and ($null -ne $Cfg.DefaultFrameRateLimit)) { [int]$Cfg.DefaultFrameRateLimit } else { 0 }
        $DefVSync  = if ($Cfg -and ($null -ne $Cfg.DefaultVSync)) { [bool]$Cfg.DefaultVSync } else { $false }
        $GenLnch   = if ($Cfg -and ($null -ne $Cfg.GenerateLauncherOnPackage)) { [bool]$Cfg.GenerateLauncherOnPackage } else { $true }
        if ($GenLnch) {
            & $MgrExe --make-launcher $PackageOutDir $ProjectName $DefPreset $DefRes $DefWin $DefFps $DefVSync | Out-Null
        }
    }

    # 선택적 NAS 자동 업로드 (실패하더라도 로컬 패키징 결과 및 보관 정책은 안전 유지)
    if ($AutoUploadPackageToNas) {
        if ([string]::IsNullOrWhiteSpace($NasUploadTargetPath)) {
            Write-Warning "[NAS 자동 업로드 건너뜀] NasUploadTargetPath가 설정되지 않았습니다."
        } else {
            $NasScript = Join-Path $ScriptDir "Upload-PackageToNas.ps1"
            if (-not (Test-Path $NasScript)) { $NasScript = "C:\BuildSystem\Scripts\Upload-PackageToNas.ps1" }
            if (Test-Path $NasScript) {
                Write-Host "`n[NAS 업로드] 풀패키징 결과물을 NAS로 전송 중 ($NasUploadTargetPath)..." -ForegroundColor Cyan
                & $NasScript `
                    -PackageDir $PackageOutDir `
                    -NasTargetPath $NasUploadTargetPath `
                    -UploadMode $NasUploadMode `
                    -ConfigPath $ConfigPath 2>&1 | ForEach-Object {
                        $LineStr = "$_"
                        Write-Host $LineStr
                        if ($LineStr -match '^\[NAS_UPLOAD_DEST\]\s+(.+)$') {
                            $NasUploadedDest = $Matches[1].Trim()
                        }
                    }
                $NasCode = $LASTEXITCODE
                if ($NasCode -eq 0) {
                    if ([string]::IsNullOrWhiteSpace($NasUploadedDest)) {
                        $Leaf = Split-Path -Leaf $PackageOutDir
                        $NasUploadedDest = if ($NasUploadMode -eq "zip") { Join-Path $NasUploadTargetPath "$Leaf.zip" } else { Join-Path $NasUploadTargetPath $Leaf }
                    }
                    $NasUploadStatus = "성공"
                    Add-Content -Path "$LogArchiveDir\Build_Info.txt" -Value "NAS Upload    : $NasUploadedDest" -Encoding utf8
                } else {
                    $NasUploadedDest = ""
                    $NasUploadStatus = "실패 (ExitCode=$NasCode)"
                    Write-Warning "[NAS 자동 업로드 실패] $NasUploadStatus — 로컬 패키지는 정상 보관됩니다: $PackageOutDir"
                    Add-Content -Path "$LogArchiveDir\Build_Info.txt" -Value "NAS Upload    : FAILED (ExitCode=$NasCode)" -Encoding utf8
                }
            } else {
                Write-Warning "[NAS 자동 업로드 건너뜀] Upload-PackageToNas.ps1 스크립트를 찾을 수 없습니다."
            }
        }
    }

    # 패키징 빌드 보관 개수 제한 적용 (성공한 빌드 직후에만 오래된 순으로 안전 삭제)
    if ($EnablePackageRetention -and $MaxRetainedPackages -ge 1) {
        $PackagesRoot = Join-Path $ArchiveRoot "Packages"
        if (Test-Path $PackagesRoot) {
            $AllPkgs = @(Get-ChildItem -Path $PackagesRoot -Directory -ErrorAction SilentlyContinue |
                Sort-Object -Property @{ Expression = { $_.CreationTimeUtc }; Descending = $true }, @{ Expression = { $_.Name }; Descending = $true })

            if ($AllPkgs.Count -gt $MaxRetainedPackages) {
                $ToRemove = $AllPkgs | Select-Object -Skip $MaxRetainedPackages
                Write-Host "`n[보관 정책] 패키지 최대 ${MaxRetainedPackages}개 유지 — 오래된 빌드 $($ToRemove.Count)개 정리 중..." -ForegroundColor Yellow
                foreach ($OldDir in $ToRemove) {
                    if ($OldDir.FullName -ne $PackageOutDir) {
                        try {
                            Remove-Item -Path $OldDir.FullName -Recurse -Force -ErrorAction Stop
                            Write-Host "  [삭제 완료] $($OldDir.Name)" -ForegroundColor DarkYellow
                        } catch {
                            Write-Warning "  [삭제 실패] $($OldDir.Name): $($_.Exception.Message)"
                        }
                    }
                }
            }
        }
    }
}

# ==============================================================================
# 7. 언리얼 엔진 내부 상세 로그(Saved/Logs 및 Engine UAT 로그) 전수 복사 보관
# ==============================================================================
if (Test-Path "$ProjectDir\Saved\Logs") {
    $SavedLogDest = "$LogArchiveDir\Saved_Logs"
    New-Item -ItemType Directory -Force -Path $SavedLogDest | Out-Null
    Copy-Item "$ProjectDir\Saved\Logs\*" -Destination $SavedLogDest -Recurse -Force -ErrorAction SilentlyContinue
}

$EngineUATLogs = "$env:APPDATA\Unreal Engine\AutomationTool\Logs"
if (Test-Path $EngineUATLogs) {
    $UATDetailDest = "$LogArchiveDir\Engine_UAT_Logs"
    New-Item -ItemType Directory -Force -Path $UATDetailDest | Out-Null
    Copy-Item "$EngineUATLogs\*" -Destination $UATDetailDest -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 8. Slack & Discord 리포트 및 에러 발생 시 로그 즉시 전송 호출
# ==============================================================================
$AutoSlack   = if ($Cfg -and ($null -ne $Cfg.AutoSendSlack))   { [bool]$Cfg.AutoSendSlack }   else { $true }
$AutoDiscord = if ($Cfg -and ($null -ne $Cfg.AutoSendDiscord)) { [bool]$Cfg.AutoSendDiscord } else { $true }

if ($AutoSlack) {
    $SlackScript = Join-Path $ScriptDir "Send-SlackReport.ps1"
    if (-not (Test-Path $SlackScript)) { $SlackScript = "C:\BuildSystem\Scripts\Send-SlackReport.ps1" }
    if (Test-Path $SlackScript) {
        & $SlackScript `
            -ProjectName $ProjectName `
            -ExitCode $ExitCode `
            -BuildMode $BuildMode `
            -BranchName $SafeBranch `
            -CommitHash $CommitHash `
            -CommitAuthor $CommitAuthor `
            -CommitMsg $CommitMsg `
            -Duration $Duration `
            -LogArchiveDir $LogArchiveDir `
            -UATLogFile $UATLogFile `
            -NasUploadPath $NasUploadedDest `
            -NasUploadStatus $NasUploadStatus
    }
}

if ($AutoDiscord) {
    $DiscordScript = Join-Path $ScriptDir "Send-DiscordReport.ps1"
    if (-not (Test-Path $DiscordScript)) { $DiscordScript = "C:\BuildSystem\Scripts\Send-DiscordReport.ps1" }
    if (Test-Path $DiscordScript) {
        & $DiscordScript `
            -ProjectName $ProjectName `
            -ExitCode $ExitCode `
            -BuildMode $BuildMode `
            -BranchName $SafeBranch `
            -CommitHash $CommitHash `
            -CommitAuthor $CommitAuthor `
            -CommitMsg $CommitMsg `
            -Duration $Duration `
            -LogArchiveDir $LogArchiveDir `
            -UATLogFile $UATLogFile `
            -NasUploadPath $NasUploadedDest `
            -NasUploadStatus $NasUploadStatus
    }
}

exit $ExitCode

<#
.SYNOPSIS
    풀패키징(FullPackage) 결과물을 NAS(SMB/UNC 또는 마운트 드라이브)로 업로드하는 스크립트
.DESCRIPTION
    1) 선택적 SMB 자격증명(net use) 연결 (환경변수 BSK_NAS_USERNAME / BSK_NAS_PASSWORD 또는 설정 파일 지원)
    2) folder 모드(robocopy 고속 복사) 또는 zip 모드(.NET ZipFile ZIP64 압축 후 전송) 지원
    3) -TestConnection 스위치로 NAS 경로 연결 및 쓰기 권한 사전 진단 가능
    4) 선택적 NAS 구형 패키지 정리 (BuildServerKit 패키지 이름 패턴만 안전하게 정리)
#>
param(
    [string]$PackageDir = "",
    [string]$NasTargetPath = "",
    [ValidateSet("", "folder", "zip")]
    [string]$UploadMode = "",
    [string]$NasUsername = "",
    [string]$NasPassword = "",
    [int]$RetainCount = -1,
    [string]$ConfigPath = "",
    [string]$PackageName = "",
    [switch]$TestConnection
)

$ErrorActionPreference = "Continue"
$OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Normalize-DirPath {
    param([string]$PathStr)
    if ([string]::IsNullOrWhiteSpace($PathStr)) { return "" }
    $p = $PathStr.Trim().Trim('"').Replace('/', '\')
    if ($p -match '^[A-Za-z]:\\*$') {
        return $p.Substring(0, 2) + "\"
    }
    return $p.TrimEnd('\')
}

function Format-ByteSize {
    param([long]$Bytes)
    if ($Bytes -le 0) { return "0 B" }
    $units = @("B", "KB", "MB", "GB", "TB")
    $idx = 0
    $val = [double]$Bytes
    while ($val -ge 1024 -and $idx -lt ($units.Length - 1)) {
        $val = $val / 1024
        $idx++
    }
    if ($idx -ge 2) { return ("{0:N2} {1}" -f $val, $units[$idx]) }
    return ("{0:N0} {1}" -f $val, $units[$idx])
}

function Quote-Win32Arg {
    param([string]$Arg)
    if ($null -eq $Arg -or $Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $escaped = $Arg -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Connect-NasShareIfNeeded {
    param(
        [string]$TargetPath,
        [string]$User,
        [string]$Pass
    )
    if ($TargetPath -notmatch '^(\\\\[^\\]+\\[^\\]+)') { return }
    if ([string]::IsNullOrWhiteSpace($User)) { return }

    $ShareRoot = $Matches[1]
    Write-Host "  [NAS 인증] SMB 공유 연결 시도: $ShareRoot (계정: $User)" -ForegroundColor Cyan

    $ArgsList = @("use", $ShareRoot, "/user:$User")
    if (-not [string]::IsNullOrEmpty($Pass)) {
        $ArgsList += $Pass
    } else {
        $ArgsList += ""
    }
    $ArgsList += "/persistent:no"

    $Psi = New-Object System.Diagnostics.ProcessStartInfo
    $Psi.FileName = "net.exe"
    $Psi.Arguments = ($ArgsList | ForEach-Object { Quote-Win32Arg $_ }) -join " "
    $Psi.UseShellExecute = $false
    $Psi.CreateNoWindow = $true
    $Psi.RedirectStandardInput = $true
    $Psi.RedirectStandardOutput = $true
    $Psi.RedirectStandardError = $true

    $Proc = New-Object System.Diagnostics.Process
    $Proc.StartInfo = $Psi
    try {
        [void]$Proc.Start()
        $Proc.StandardInput.Close()
        $StdOut = $Proc.StandardOutput.ReadToEnd()
        $StdErr = $Proc.StandardError.ReadToEnd()
        $Proc.WaitForExit()
        $NetCode = $Proc.ExitCode
    } finally {
        $Proc.Dispose()
    }

    if ($NetCode -ne 0) {
        if (Test-Path -LiteralPath $ShareRoot) {
            Write-Host "  [NAS 인증] 기존 SMB 세션이 이미 연결되어 있어 계속 진행합니다: $ShareRoot" -ForegroundColor DarkCyan
            return
        }
        $ErrText = ($StdErr + " " + $StdOut).Trim()
        if (-not [string]::IsNullOrEmpty($Pass)) {
            $ErrText = $ErrText.Replace($Pass, "****")
        }
        Write-Error "SMB 공유($ShareRoot) 연결 실패 (ExitCode=$NetCode): $ErrText`n  -> NAS 주소, 공유 폴더 권한, SMB 계정/비밀번호를 확인하세요."
        exit 1
    }
    Write-Host "  [NAS 인증] SMB 공유 연결 완료: $ShareRoot" -ForegroundColor Green
}

# ==============================================================================
# 1. 설정 파일(build_manager_config.json) 및 환경변수 로드
# ==============================================================================
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $C1 = Join-Path $ScriptDir "build_manager_config.json"
    $C2 = "C:\BuildSystem\Scripts\build_manager_config.json"
    if (Test-Path -LiteralPath $C1) { $ConfigPath = $C1 }
    elseif (Test-Path -LiteralPath $C2) { $ConfigPath = $C2 }
}

$Cfg = $null
if ($ConfigPath -and (Test-Path -LiteralPath $ConfigPath)) {
    try {
        $Cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {}
}

$ArchiveRoot = if ($Cfg -and $Cfg.ArchiveRoot) { [string]$Cfg.ArchiveRoot } else { "C:\BuildArchive" }
if ([string]::IsNullOrWhiteSpace($NasTargetPath) -and $Cfg -and $Cfg.NasUploadTargetPath) {
    $NasTargetPath = [string]$Cfg.NasUploadTargetPath
}
if ([string]::IsNullOrWhiteSpace($UploadMode) -and $Cfg -and $Cfg.NasUploadMode) {
    $UploadMode = [string]$Cfg.NasUploadMode
}
if ($UploadMode -ne "folder" -and $UploadMode -ne "zip") {
    $UploadMode = "folder"
}

if ([string]::IsNullOrWhiteSpace($NasUsername)) {
    if (-not [string]::IsNullOrWhiteSpace($env:BSK_NAS_USERNAME)) {
        $NasUsername = $env:BSK_NAS_USERNAME
    } elseif ($Cfg -and $Cfg.NasUploadUsername) {
        $NasUsername = [string]$Cfg.NasUploadUsername
    }
}
if ([string]::IsNullOrEmpty($NasPassword)) {
    if (-not [string]::IsNullOrEmpty($env:BSK_NAS_PASSWORD)) {
        $NasPassword = $env:BSK_NAS_PASSWORD
    } elseif ($Cfg -and $Cfg.NasUploadPassword) {
        $NasPassword = [string]$Cfg.NasUploadPassword
    }
}
if ($RetainCount -lt 0) {
    if ($Cfg -and $null -ne $Cfg.NasUploadRetainCount) {
        $RetainCount = [int]$Cfg.NasUploadRetainCount
    } else {
        $RetainCount = 0
    }
}
if ($RetainCount -lt 0) { $RetainCount = 0 }

$NasTargetPath = Normalize-DirPath $NasTargetPath
if ([string]::IsNullOrWhiteSpace($NasTargetPath)) {
    Write-Error "NAS 업로드 대상 경로(NasTargetPath)가 지정되지 않았습니다."
    exit 1
}

# ==============================================================================
# 2. 선택적 SMB 인증 및 대상 NAS 폴더 접근/생성 확인
# ==============================================================================
Connect-NasShareIfNeeded -TargetPath $NasTargetPath -User $NasUsername -Pass $NasPassword

if (Test-Path -LiteralPath $NasTargetPath -PathType Leaf) {
    Write-Error "지정한 NAS 경로가 폴더가 아닌 파일입니다: $NasTargetPath"
    exit 1
}

if (-not (Test-Path -LiteralPath $NasTargetPath -PathType Container)) {
    try {
        New-Item -ItemType Directory -Force -Path $NasTargetPath -ErrorAction Stop | Out-Null
    } catch {
        Write-Error "NAS 대상 폴더에 접근하거나 생성할 수 없습니다: $NasTargetPath ($($_.Exception.Message))`n  -> 네트워크 연결, SMB 공유 권한, 계정 정보를 확인하세요."
        exit 1
    }
}

# 연결 및 쓰기 권한 테스트 모드
if ($TestConnection) {
    $ProbeFile = Join-Path $NasTargetPath (".bsk_nas_write_test_{0}_{1}.tmp" -f (Get-Date -Format "yyyyMMddHHmmss"), $PID)
    try {
        [System.IO.File]::WriteAllText($ProbeFile, "BuildServerKit NAS write test", [System.Text.Encoding]::UTF8)
        Remove-Item -LiteralPath $ProbeFile -Force -ErrorAction Stop
        Write-Host "✔ [NAS 연결 테스트 성공] 쓰기 권한 확인 완료: $NasTargetPath" -ForegroundColor Green
        exit 0
    } catch {
        Write-Error "NAS 쓰기 권한 테스트 실패 ($NasTargetPath): $($_.Exception.Message)"
        exit 1
    }
}

# ==============================================================================
# 3. 원본 패키징 폴더 확인 및 자기 자신/하위 경로 복사 방지
# ==============================================================================
if ([string]::IsNullOrWhiteSpace($PackageDir)) {
    $PackagesRoot = Join-Path (Normalize-DirPath $ArchiveRoot) "Packages"
    if (Test-Path -LiteralPath $PackagesRoot -PathType Container) {
        $LatestPkg = Get-ChildItem -LiteralPath $PackagesRoot -Directory -ErrorAction SilentlyContinue |
            Sort-Object -Property @{ Expression = { $_.CreationTimeUtc }; Descending = $true }, @{ Expression = { $_.Name }; Descending = $true } |
            Select-Object -First 1
        if ($LatestPkg) {
            $PackageDir = $LatestPkg.FullName
        }
    }
    if ([string]::IsNullOrWhiteSpace($PackageDir)) {
        Write-Error "업로드할 패키징 폴더가 지정되지 않았으며, '$PackagesRoot' 에서 최근 패키지를 찾을 수 없습니다."
        exit 1
    }
}

$PackageDir = Normalize-DirPath $PackageDir
if (-not (Test-Path -LiteralPath $PackageDir -PathType Container)) {
    Write-Error "업로드할 패키징 폴더를 찾을 수 없습니다: $PackageDir"
    exit 1
}

$SrcFull = [System.IO.Path]::GetFullPath($PackageDir).TrimEnd('\')
$DstFull = [System.IO.Path]::GetFullPath($NasTargetPath).TrimEnd('\')
if ($DstFull.Equals($SrcFull, [System.StringComparison]::OrdinalIgnoreCase) -or
    $DstFull.StartsWith($SrcFull + "\", [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-Error "대상 NAS 경로($NasTargetPath)가 원본 패키징 폴더($PackageDir)와 같거나 그 하위 폴더일 수 없습니다."
    exit 1
}

$FolderName = if (-not [string]::IsNullOrWhiteSpace($PackageName)) {
    ($PackageName.Trim() -replace '[\\/:*?"<>|]', '_')
} else {
    Split-Path -Leaf $PackageDir
}
if ([string]::IsNullOrWhiteSpace($FolderName)) {
    $FolderName = "UEPackage_" + (Get-Date -Format "yyyy-MM-dd_HHmmss")
}

$SourceFiles = @(Get-ChildItem -LiteralPath $PackageDir -Recurse -File -ErrorAction SilentlyContinue)
$TotalBytes = [long]0
if ($SourceFiles.Count -gt 0) {
    $SumMeasure = $SourceFiles | Measure-Object -Property Length -Sum
    if ($null -ne $SumMeasure.Sum) { $TotalBytes = [long]$SumMeasure.Sum }
}
$SizeLabel = Format-ByteSize $TotalBytes

Write-Host "=== [NAS 업로드 시작] $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ===" -ForegroundColor Cyan
Write-Host "  원본 패키지 : $PackageDir ($($SourceFiles.Count)개 파일 · $SizeLabel)"
Write-Host "  NAS 대상    : $NasTargetPath"
Write-Host "  업로드 방식 : $UploadMode"

# ==============================================================================
# 4. 업로드 실행 (folder: robocopy / zip: .NET ZipFile ZIP64 + robocopy)
# ==============================================================================
$StartTime = Get-Date
$FinalDest = ""

if ($UploadMode -eq "zip") {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $ZipFileName = "$FolderName.zip"
    $FinalDest = Join-Path $NasTargetPath $ZipFileName
    $TempZipDir = Join-Path $env:TEMP ("bsk_nas_zip_{0}_{1}" -f $PID, (Get-Date -Format "yyyyMMddHHmmss"))
    $TempZipPath = Join-Path $TempZipDir $ZipFileName

    try {
        New-Item -ItemType Directory -Force -Path $TempZipDir | Out-Null
        Write-Host "  [1/2] ZIP 아카이브 생성 중 (임시 경로: $TempZipPath)..." -ForegroundColor Cyan
        [System.IO.Compression.ZipFile]::CreateFromDirectory(
            $PackageDir,
            $TempZipPath,
            [System.IO.Compression.CompressionLevel]::Fastest,
            $true,
            [System.Text.Encoding]::UTF8
        )

        $ZipSize = Format-ByteSize ((Get-Item -LiteralPath $TempZipPath).Length)
        Write-Host "  [2/2] NAS로 ZIP 파일 전송 중 ($ZipSize -> $FinalDest)..." -ForegroundColor Cyan
        & robocopy.exe $TempZipDir $NasTargetPath $ZipFileName /R:2 /W:3 /NP /NJH
        $RoboCode = $LASTEXITCODE
        if ($RoboCode -ge 8) {
            Write-Error "robocopy NAS ZIP 업로드 실패 (ExitCode=$RoboCode)"
            exit $RoboCode
        }
    } catch {
        Write-Error "ZIP 압축 또는 NAS 전송 중 오류 발생: $($_.Exception.Message)"
        exit 1
    } finally {
        if (Test-Path -LiteralPath $TempZipDir) {
            Remove-Item -LiteralPath $TempZipDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
} else {
    $FinalDest = Join-Path $NasTargetPath $FolderName
    if (-not (Test-Path -LiteralPath $FinalDest -PathType Container)) {
        try {
            New-Item -ItemType Directory -Force -Path $FinalDest -ErrorAction Stop | Out-Null
        } catch {
            Write-Error "NAS 대상 하위 폴더를 생성할 수 없습니다: $FinalDest ($($_.Exception.Message))"
            exit 1
        }
    }

    Write-Host "  [robocopy] 폴더 고속 복사 중 (-> $FinalDest)..." -ForegroundColor Cyan
    & robocopy.exe $PackageDir $FinalDest /E /R:2 /W:3 /MT:8 /NP /NDL /NJH
    $RoboCode = $LASTEXITCODE
    if ($RoboCode -ge 8) {
        Write-Error "robocopy NAS 업로드 실패 (ExitCode=$RoboCode)"
        exit $RoboCode
    }
}

# ==============================================================================
# 5. 선택적 NAS 구형 패키지 정리 (BuildServerKit 패키지 명명 규칙 항목만 대상)
# ==============================================================================
if ($RetainCount -ge 1) {
    $BskPattern = '^\d{4}-\d{2}-\d{2}_\d{6}_(FullPackage|QuickVerify)_'
    $NasPackages = @(Get-ChildItem -LiteralPath $NasTargetPath -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -match $BskPattern -and ($_.PSIsContainer -or $_.Extension -ieq '.zip')
        } |
        Sort-Object -Property @{ Expression = { $_.CreationTimeUtc }; Descending = $true }, @{ Expression = { $_.Name }; Descending = $true })

    if ($NasPackages.Count -gt $RetainCount) {
        $FinalFull = [System.IO.Path]::GetFullPath($FinalDest).TrimEnd('\')
        $ToPrune = $NasPackages | Select-Object -Skip $RetainCount
        Write-Host "  [NAS 보관 정책] 최신 ${RetainCount}개 유지 — 구형 업로드 $($ToPrune.Count)개 정리 중..." -ForegroundColor Yellow
        foreach ($OldItem in $ToPrune) {
            $OldFull = [System.IO.Path]::GetFullPath($OldItem.FullName).TrimEnd('\')
            if ($OldFull.Equals($FinalFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                continue
            }
            try {
                Remove-Item -LiteralPath $OldItem.FullName -Recurse -Force -ErrorAction Stop
                Write-Host "    [삭제 완료] $($OldItem.Name)" -ForegroundColor DarkYellow
            } catch {
                Write-Warning "    [삭제 실패] $($OldItem.Name): $($_.Exception.Message)"
            }
        }
    }
}

$Elapsed = (Get-Date) - $StartTime
$Duration = "{0:D2}분 {1:D2}초" -f [int]$Elapsed.TotalMinutes, $Elapsed.Seconds

Write-Host "[NAS_UPLOAD_DEST] $FinalDest"
Write-Host "✔ [NAS 업로드 완료] $FinalDest (소요 시간: $Duration, 방식: $UploadMode)" -ForegroundColor Green
exit 0

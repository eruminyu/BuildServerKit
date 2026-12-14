const fs = require('fs');
const os = require('os');
const path = require('path');
const { execCapture, spawnStreamed } = require('./processRunner');
const { detectNetworkIPs, getDiskUsage } = require('./systemService');
const { SCRIPTS_DIR } = require('./configStore');

// Trusted allowlist for 1-click winget installation (prevents arbitrary package execution)
const WINGET_ALLOWLIST = {
  git: { id: 'Git.Git', label: 'Git for Windows' },
  tailscale: { id: 'Tailscale.Tailscale', label: 'Tailscale VPN' },
  gh: { id: 'GitHub.cli', label: 'GitHub CLI (gh)' },
  p4cli: { id: 'Perforce.P4V', label: 'Perforce P4V + P4 CLI' },
  vsbuildtools: { id: 'Microsoft.VisualStudio.2022.BuildTools', label: 'Visual Studio 2022 Build Tools' },
};

const DEFAULT_LAUNCHER_INSTALLED_PATH = 'C:\\ProgramData\\Epic\\UnrealEngineLauncher\\LauncherInstalled.dat';
const DEFAULT_SCAN_DRIVES = ['C:', 'D:', 'E:', 'F:'];
const UE5_DIR_REGEX = /^UE[_-]?5/i;

function stripBom(text) {
  return String(text || '').replace(/^\uFEFF/, '');
}

function expandWindowsEnvVars(rawPath) {
  return String(rawPath || '').replace(/%([^%]+)%/g, (m, name) => {
    const key = Object.keys(process.env).find((k) => k.toLowerCase() === String(name).toLowerCase());
    return key ? process.env[key] : m;
  });
}

function parseVersionParts(verStr) {
  const m = String(verStr || '').trim().match(/(\d+(?:\.\d+){1,3})/);
  if (!m) return null;
  const parts = m[1].split('.').map((n) => Number.parseInt(n, 10));
  if (parts.some((n) => !Number.isFinite(n))) return null;
  return parts;
}

function compareVersionParts(a, b) {
  const len = Math.max(a.length, b.length);
  for (let i = 0; i < len; i++) {
    const av = i < a.length ? a[i] : 0;
    const bv = i < b.length ? b[i] : 0;
    if (av !== bv) return av - bv;
  }
  return 0;
}

// Windows_SDK.json 범위("14.50.0-14.50.35722" 등)는 보통 3자리(Major.Minor.Build) 기준이므로
// 상한 비교 시 비교 대상이 4자리(.Revision)여도 상위 자릿수 기준으로 포함 여부를 판정한다.
function isVersionInRange(verParts, rangeStr) {
  if (!Array.isArray(verParts) || verParts.length === 0 || !rangeStr) return false;
  const raw = String(rangeStr).trim();
  const dashIdx = raw.indexOf('-');
  if (dashIdx === -1) {
    const exact = parseVersionParts(raw);
    if (!exact) return false;
    return compareVersionParts(verParts.slice(0, exact.length), exact) === 0;
  }
  const minParts = parseVersionParts(raw.slice(0, dashIdx));
  const maxParts = parseVersionParts(raw.slice(dashIdx + 1));
  if (!minParts || !maxParts) return false;
  if (compareVersionParts(verParts, minParts) < 0) return false;
  const verForMax = verParts.length > maxParts.length ? verParts.slice(0, maxParts.length) : verParts;
  return compareVersionParts(verForMax, maxParts) <= 0;
}

function readUEEngineVersion(ueRoot) {
  const norm = ueRoot ? path.resolve(ueRoot) : '';
  const folderName = norm ? path.basename(norm) : '';

  if (norm) {
    const verFile = path.join(norm, 'Engine', 'Build', 'Build.version');
    if (fs.existsSync(verFile)) {
      try {
        const parsed = JSON.parse(stripBom(fs.readFileSync(verFile, 'utf8')));
        const major = Number(parsed.MajorVersion);
        const minor = Number(parsed.MinorVersion);
        const patch = Number(parsed.PatchVersion);
        if (Number.isFinite(major) && Number.isFinite(minor)) {
          const hasPatch = Number.isFinite(patch);
          return {
            version: hasPatch ? `${major}.${minor}.${patch}` : `${major}.${minor}`,
            majorMinor: `${major}.${minor}`,
            major,
            minor,
            patch: hasPatch ? patch : 0,
            source: 'build.version',
          };
        }
      } catch {}
    }
  }

  const verMatch =
    folderName.match(/UE[_-]?(\d+)\.(\d+)(?:\.(\d+))?/i) ||
    folderName.match(/(\d+)\.(\d+)(?:\.(\d+))?/);
  if (verMatch) {
    const major = Number.parseInt(verMatch[1], 10);
    const minor = Number.parseInt(verMatch[2], 10);
    const hasPatch = verMatch[3] !== undefined;
    const patch = hasPatch ? Number.parseInt(verMatch[3], 10) : 0;
    return {
      version: hasPatch ? `${major}.${minor}.${patch}` : `${major}.${minor}`,
      majorMinor: `${major}.${minor}`,
      major,
      minor,
      patch,
      source: 'folder',
    };
  }

  return {
    version: folderName || '',
    majorMinor: '',
    major: null,
    minor: null,
    patch: null,
    source: 'unknown',
  };
}

function readUProjectEngineAssociation(uprojectPath) {
  if (!uprojectPath || !fs.existsSync(uprojectPath)) return null;
  try {
    const parsed = JSON.parse(stripBom(fs.readFileSync(uprojectPath, 'utf8')));
    const raw = String(parsed.EngineAssociation || '').trim();
    const isGuid = /^\{[0-9a-fA-F-]+\}$/.test(raw);
    const numMatch = raw.match(/^(\d+)\.(\d+)(?:\.\d+)?$/);
    if (numMatch) {
      const major = Number.parseInt(numMatch[1], 10);
      const minor = Number.parseInt(numMatch[2], 10);
      return {
        raw,
        majorMinor: `${major}.${minor}`,
        major,
        minor,
        isGuid: false,
      };
    }
    return {
      raw,
      majorMinor: '',
      major: null,
      minor: null,
      isGuid,
    };
  } catch {
    return null;
  }
}

function compareInstallationsDesc(a, b) {
  const aHasVer = Number.isFinite(a.major) && Number.isFinite(a.minor);
  const bHasVer = Number.isFinite(b.major) && Number.isFinite(b.minor);
  if (aHasVer && !bHasVer) return -1;
  if (!aHasVer && bHasVer) return 1;
  if (aHasVer && bHasVer) {
    if (b.major !== a.major) return b.major - a.major;
    if (b.minor !== a.minor) return b.minor - a.minor;
    const aPatch = Number.isFinite(a.patch) ? a.patch : 0;
    const bPatch = Number.isFinite(b.patch) ? b.patch : 0;
    if (bPatch !== aPatch) return bPatch - aPatch;
  }
  const byLabel = String(b.version || '').localeCompare(String(a.version || ''), undefined, { numeric: true });
  if (byLabel !== 0) return byLabel;
  return String(a.path || '').localeCompare(String(b.path || ''), undefined, { sensitivity: 'base' });
}

async function detectUE5Installations(configuredRoot = '', options = {}) {
  const runExec = options.execCapture || execCapture;
  const drives = Array.isArray(options.drives) ? options.drives : DEFAULT_SCAN_DRIVES;
  const userProfile = options.userProfile !== undefined ? options.userProfile : process.env.USERPROFILE || os.homedir();
  const launcherInstalledPath =
    options.launcherInstalledPath !== undefined ? options.launcherInstalledPath : DEFAULT_LAUNCHER_INSTALLED_PATH;
  const skipRegistry = Boolean(options.skipRegistry);

  const foundMap = new Map();

  const tryAdd = (dirPath, sourceTag = 'unknown', { allowAnyMajor = false } = {}) => {
    if (!dirPath || typeof dirPath !== 'string') return false;
    const cleaned = expandWindowsEnvVars(dirPath.trim().replace(/^"(.*)"$/, '$1'));
    if (!cleaned || /^\(value not set\)$/i.test(cleaned)) return false;

    let norm;
    try {
      norm = path.resolve(cleaned);
    } catch {
      return false;
    }

    const runUat = path.join(norm, 'Engine', 'Build', 'BatchFiles', 'RunUAT.bat');
    if (!fs.existsSync(runUat)) return false;

    const verInfo = readUEEngineVersion(norm);
    // 자동 탐색 시 UE4 구버전이 혼입되지 않도록 Major < 5는 제외 (명시적 configuredRoot는 허용)
    if (!allowAnyMajor && verInfo.major !== null && verInfo.major < 5) {
      return false;
    }

    const key = norm.toLowerCase();
    const existing = foundMap.get(key);
    if (existing) {
      if (sourceTag && !existing.sources.includes(sourceTag)) {
        existing.sources.push(sourceTag);
      }
      return true;
    }

    foundMap.set(key, {
      path: norm,
      version: verInfo.version,
      majorMinor: verInfo.majorMinor,
      major: verInfo.major,
      minor: verInfo.minor,
      patch: verInfo.patch,
      versionSource: verInfo.source,
      sources: sourceTag ? [sourceTag] : [],
      runUat,
    });
    return true;
  };

  if (configuredRoot) {
    tryAdd(configuredRoot, 'configured', { allowAnyMajor: true });
  }

  // 1) HKCU\SOFTWARE\Epic Games\Unreal Engine\Builds (커스텀/전환 엔진 REG_SZ 전체)
  if (!skipRegistry) {
    try {
      const hkcu = await runExec('reg', ['query', 'HKCU\\SOFTWARE\\Epic Games\\Unreal Engine\\Builds'], {
        timeoutMs: 5000,
      });
      if (hkcu.code === 0 && hkcu.stdout) {
        for (const line of hkcu.stdout.split(/\r?\n/)) {
          const m = line.match(/^\s+.+?\s+REG_(?:EXPAND_)?SZ\s+(.+)$/i);
          if (m) tryAdd(m[1].trim(), 'hkcu');
        }
      }
    } catch {}

    // 2) HKLM\SOFTWARE\EpicGames\Unreal Engine (InstalledDirectory)
    try {
      const hklm = await runExec(
        'reg',
        ['query', 'HKLM\\SOFTWARE\\EpicGames\\Unreal Engine', '/s', '/v', 'InstalledDirectory'],
        { timeoutMs: 5000 }
      );
      if (hklm.code === 0 && hklm.stdout) {
        for (const line of hklm.stdout.split(/\r?\n/)) {
          const m = line.match(/InstalledDirectory\s+REG_(?:EXPAND_)?SZ\s+(.+)$/i);
          if (m) tryAdd(m[1].trim(), 'hklm');
        }
      }
    } catch {}
  }

  // 3) Epic Games Launcher LauncherInstalled.dat
  if (launcherInstalledPath && fs.existsSync(launcherInstalledPath)) {
    try {
      const raw = stripBom(fs.readFileSync(launcherInstalledPath, 'utf8'));
      const parsed = JSON.parse(raw);
      const list = Array.isArray(parsed && parsed.InstallationList) ? parsed.InstallationList : [];
      for (const item of list) {
        if (!item || typeof item !== 'object') continue;
        if (UE5_DIR_REGEX.test(String(item.AppName || '').trim()) && item.InstallLocation) {
          tryAdd(String(item.InstallLocation), 'launcher');
        }
      }
    } catch {}
  }

  // 4) 폴더 스캔: C:~F: 공용 경로 + 드라이브 직하 UE_5*(및 1단계 중첩 UE_5*\UE_5*) + %USERPROFILE%\Epic Games
  const scanUe5Children = (parentDir, { includeNested = false, checkSelf = false } = {}) => {
    if (!parentDir || !fs.existsSync(parentDir)) return;
    if (checkSelf) {
      tryAdd(parentDir, 'scan');
    }
    let entries;
    try {
      entries = fs.readdirSync(parentDir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries) {
      if (!entry.isDirectory() || !UE5_DIR_REGEX.test(entry.name)) continue;
      const childPath = path.join(parentDir, entry.name);
      tryAdd(childPath, 'scan');
      if (includeNested) {
        try {
          for (const sub of fs.readdirSync(childPath, { withFileTypes: true })) {
            if (sub.isDirectory() && UE5_DIR_REGEX.test(sub.name)) {
              tryAdd(path.join(childPath, sub.name), 'scan');
            }
          }
        } catch {}
      }
    }
  };

  const baseFolders = [
    { rel: 'Program Files\\Epic Games', checkSelf: false },
    { rel: 'Epic Games', checkSelf: false },
    { rel: 'UnrealEngine', checkSelf: true },
  ];
  for (const drive of drives) {
    const driveRoot = drive.endsWith('\\') ? drive : `${drive}\\`;
    for (const { rel, checkSelf } of baseFolders) {
      scanUe5Children(path.join(driveRoot, rel), { includeNested: false, checkSelf });
    }
    // 드라이브 직하 UE_5* 및 1단계 중첩 UE_5*\UE_5* (예: C:\UE_5.9\UE_5.9)
    scanUe5Children(driveRoot, { includeNested: true, checkSelf: false });
  }

  if (userProfile) {
    scanUe5Children(path.join(userProfile, 'Epic Games'), { includeNested: true, checkSelf: false });
  }

  return Array.from(foundMap.values()).sort(compareInstallationsDesc);
}

async function checkProjectEngineCompatibility({ uprojectPath, ue5Root, installedEngines = null, detectOptions = {} }) {
  const projectAssoc = readUProjectEngineAssociation(uprojectPath);
  const engineInfo = readUEEngineVersion(ue5Root);

  const result = {
    compatible: true,
    skipped: false,
    uprojectPath: uprojectPath || '',
    projectName: uprojectPath ? path.basename(uprojectPath, '.uproject') : '',
    projectAssociationRaw: projectAssoc ? projectAssoc.raw : '',
    projectMajorMinor: projectAssoc ? projectAssoc.majorMinor : '',
    ue5Root: ue5Root ? path.resolve(ue5Root) : '',
    engineMajorMinor: engineInfo.majorMinor,
    engineVersion: engineInfo.version,
    matchingEngines: [],
    message: '',
  };

  // 소스 빌드 GUID({xxxx})나 비숫자 association은 Major.Minor 비교 차단 대상에서 제외
  if (!projectAssoc || !projectAssoc.majorMinor || !engineInfo.majorMinor) {
    result.skipped = true;
    return result;
  }

  if (projectAssoc.majorMinor === engineInfo.majorMinor) {
    return result;
  }

  result.compatible = false;
  const engines = Array.isArray(installedEngines)
    ? installedEngines
    : await detectUE5Installations(ue5Root, detectOptions);

  const matching = engines.filter((e) => {
    const mm = e.majorMinor || readUEEngineVersion(e.path).majorMinor;
    return mm === projectAssoc.majorMinor;
  });
  result.matchingEngines = matching;

  const projLabel = result.projectName ? `${result.projectName}.uproject` : '.uproject';
  const engineVerLabel =
    engineInfo.version && engineInfo.version !== engineInfo.majorMinor
      ? `UE ${engineInfo.majorMinor} (${engineInfo.version})`
      : `UE ${engineInfo.majorMinor}`;
  const lines = [
    `엔진 버전 불일치: 프로젝트(${projLabel})는 UE ${projectAssoc.majorMinor}이지만 설정된 UE5Root는 ${engineVerLabel}입니다.`,
    `설정된 UE5Root: ${result.ue5Root}`,
  ];
  if (matching.length > 0) {
    lines.push(`감지된 일치 엔진(UE ${projectAssoc.majorMinor}): ${matching.map((m) => m.path).join(', ')}`);
    lines.push(
      `-> 설정(UE5Root)을 일치하는 UE ${projectAssoc.majorMinor} 경로로 변경한 뒤 다시 빌드하세요.`
    );
  } else {
    lines.push(
      `이 PC에서 UE ${projectAssoc.majorMinor} 설치 경로를 감지하지 못했습니다. UE ${projectAssoc.majorMinor} 설치 여부 및 UE5Root 설정을 확인하세요.`
    );
  }
  result.message = lines.join('\n');
  return result;
}

function parseWindowsSdkConfig(ue5Root) {
  if (!ue5Root) return null;
  const normRoot = path.resolve(ue5Root);
  const sdkJsonPath = path.join(normRoot, 'Engine', 'Config', 'Windows', 'Windows_SDK.json');
  if (!fs.existsSync(sdkJsonPath)) return null;

  try {
    const parsed = JSON.parse(stripBom(fs.readFileSync(sdkJsonPath, 'utf8')));
    const engineInfo = readUEEngineVersion(normRoot);
    return {
      ue5Root: normRoot,
      sdkJsonPath,
      engineVersion: engineInfo.majorMinor || engineInfo.version || '',
      minimumVisualCppVersion: String(parsed.MinimumVisualCppVersion || '').trim(),
      preferredVisualCppVersions: Array.isArray(parsed.PreferredVisualCppVersions)
        ? parsed.PreferredVisualCppVersions.map((v) => String(v).trim()).filter(Boolean)
        : [],
      bannedVisualCppVersions: Array.isArray(parsed.BannedVisualCppVersions)
        ? parsed.BannedVisualCppVersions.map((v) => String(v).trim()).filter(Boolean)
        : [],
      visualStudio2022SuggestedComponents: Array.isArray(parsed.VisualStudio2022SuggestedComponents)
        ? parsed.VisualStudio2022SuggestedComponents.map((v) => String(v).trim()).filter(Boolean)
        : [],
      visualStudio2026SuggestedComponents: Array.isArray(parsed.VisualStudio2026SuggestedComponents)
        ? parsed.VisualStudio2026SuggestedComponents.map((v) => String(v).trim()).filter(Boolean)
        : [],
    };
  } catch {
    return null;
  }
}

function detectVsYearFamily(vsInst) {
  const lineVer = Number.parseInt(
    (vsInst && vsInst.catalog && vsInst.catalog.productLineVersion) ||
      String((vsInst && vsInst.installationVersion) || '').split('.')[0],
    10
  );
  const name = String((vsInst && vsInst.displayName) || '');
  if (lineVer === 18 || /2026/.test(name)) return '2026';
  if (lineVer === 17 || /2022/.test(name)) return '2022';
  return 'other';
}

// cl.exe의 FileVersion은 컴파일러 버전(19.xx.yyyyy), ProductVersion은 VS2026 기준 툴셋 버전(14.xx.yyyyy)으로 기록된다.
// 폴더명(예: 14.50.35717)은 마이너 패치 시 바뀌지 않으므로 실제 cl.exe 버전을 14.xx.yyyyy 형식으로 정규화해 판정한다.
function normalizeClVersionToMsvc(versionInfo, folderName = '') {
  const folderParts = parseVersionParts(folderName);
  const folderMajor = folderParts ? folderParts[0] : null;
  const prodParts = versionInfo ? parseVersionParts(versionInfo.productVersion || versionInfo.ProductVersion) : null;
  const fileParts = versionInfo ? parseVersionParts(versionInfo.fileVersion || versionInfo.FileVersion) : null;

  const toToolsetParts = (parts) => {
    if (!parts || parts.length < 3 || parts[0] <= 0) return null;
    if (folderMajor && parts[0] === folderMajor) return parts.slice(0, 3);
    if (parts[0] === 14) return parts.slice(0, 3);
    if (parts[0] === 19) return [14, parts[1], parts[2]];
    if (folderMajor && parts[0] - 5 === folderMajor) return [folderMajor, parts[1], parts[2]];
    return null;
  };

  const resolvedParts = toToolsetParts(prodParts) || toToolsetParts(fileParts) || (folderParts ? folderParts.slice(0, 3) : null);
  const source = toToolsetParts(prodParts) || toToolsetParts(fileParts) ? 'cl.exe' : 'folder';

  return {
    version: resolvedParts ? resolvedParts.join('.') : String(folderName || ''),
    parts: resolvedParts || [],
    fileVersion: (versionInfo && (versionInfo.fileVersion || versionInfo.FileVersion)) || '',
    productVersion: (versionInfo && (versionInfo.productVersion || versionInfo.ProductVersion)) || '',
    folderName: String(folderName || ''),
    source,
  };
}

async function readClExecutableVersions(clPaths, runExec = execCapture) {
  const resultMap = new Map();
  if (!Array.isArray(clPaths) || clPaths.length === 0) return resultMap;

  // PowerShell 5.1 ConvertFrom-Json 배열 래핑 이슈를 피하기 위해 줄바꿈/탭 구분자로 경로·버전을 직접 송수신한다.
  const psScript = [
    '[Console]::OutputEncoding = [System.Text.Encoding]::UTF8',
    '$paths = ($env:BSK_CL_PATHS -split "`r?`n")',
    'foreach ($p in $paths) {',
    '  if ($p -and (Test-Path -LiteralPath $p)) {',
    '    $v = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($p)',
    '    $fv = "$($v.FileMajorPart).$($v.FileMinorPart).$($v.FileBuildPart).$($v.FilePrivatePart)"',
    '    $pv = "$($v.ProductMajorPart).$($v.ProductMinorPart).$($v.ProductBuildPart).$($v.ProductPrivatePart)"',
    '    [Console]::Out.WriteLine("$p`t$fv`t$pv")',
    '  }',
    '}',
  ].join('\n');

  const encoded = Buffer.from(psScript, 'utf16le').toString('base64');

  try {
    const res = await runExec('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', encoded], {
      timeoutMs: 8000,
      env: { BSK_CL_PATHS: clPaths.join('\n') },
    });
    if (res.code === 0 && res.stdout && res.stdout.trim()) {
      for (const line of stripBom(res.stdout).split(/\r?\n/)) {
        if (!line.trim()) continue;
        const [rawPath, fileVersion, productVersion] = line.split('\t');
        if (rawPath && (fileVersion || productVersion)) {
          resultMap.set(path.resolve(rawPath).toLowerCase(), {
            fileVersion: (fileVersion || '').trim(),
            productVersion: (productVersion || '').trim(),
          });
        }
      }
    }
  } catch {}

  return resultMap;
}

function collectSuggestedComponents(sdkConfig, vsInstances) {
  if (!sdkConfig) return [];
  const families = new Set((vsInstances || []).map((v) => v.family || detectVsYearFamily(v)));
  const out = [];
  const pushUnique = (arr) => {
    for (const c of arr || []) {
      if (c && !out.includes(c)) out.push(c);
    }
  };

  if (families.has('2026')) pushUnique(sdkConfig.visualStudio2026SuggestedComponents);
  if (families.has('2022')) pushUnique(sdkConfig.visualStudio2022SuggestedComponents);
  if (out.length === 0) {
    pushUnique(sdkConfig.visualStudio2026SuggestedComponents);
    pushUnique(sdkConfig.visualStudio2022SuggestedComponents);
  }
  return out;
}

function evaluateMsvcToolchain(toolchains, sdkConfig, vsInstances = []) {
  const primaryVsName =
    (vsInstances && vsInstances[0] && vsInstances[0].displayName) || 'Visual Studio';
  const suggestedComponents = collectSuggestedComponents(sdkConfig, vsInstances);
  const minParts = sdkConfig && sdkConfig.minimumVisualCppVersion
    ? parseVersionParts(sdkConfig.minimumVisualCppVersion)
    : null;

  const evaluated = (toolchains || []).map((tc) => {
    const parts = Array.isArray(tc.parts) && tc.parts.length > 0 ? tc.parts : parseVersionParts(tc.version) || [];
    const belowMinimum = Boolean(minParts && parts.length > 0 && compareVersionParts(parts, minParts) < 0);
    const bannedRange =
      sdkConfig && Array.isArray(sdkConfig.bannedVisualCppVersions)
        ? sdkConfig.bannedVisualCppVersions.find((r) => isVersionInRange(parts, r)) || ''
        : '';
    const preferredRange =
      sdkConfig && Array.isArray(sdkConfig.preferredVisualCppVersions)
        ? sdkConfig.preferredVisualCppVersions.find((r) => isVersionInRange(parts, r)) || ''
        : '';
    const isValid = parts.length > 0 && !belowMinimum && !bannedRange;
    const isPreferred = isValid && Boolean(preferredRange);

    return {
      ...tc,
      parts,
      belowMinimum,
      bannedRange,
      preferredRange,
      isValid,
      isPreferred,
    };
  });

  const validToolchains = evaluated
    .filter((tc) => tc.isValid)
    .sort((a, b) => {
      if (a.isPreferred !== b.isPreferred) return a.isPreferred ? -1 : 1;
      return compareVersionParts(b.parts, a.parts);
    });
  const bannedToolchains = evaluated.filter((tc) => Boolean(tc.bannedRange));
  const belowMinToolchains = evaluated.filter((tc) => tc.belowMinimum && !tc.bannedRange);

  const engineLabel = sdkConfig && sdkConfig.engineVersion ? `UE ${sdkConfig.engineVersion}` : 'UE5';

  if (evaluated.length === 0) {
    const compHint =
      suggestedComponents.length > 0
        ? ` 권장 컴포넌트: ${suggestedComponents.join(', ')}`
        : '';
    return {
      installed: false,
      partial: true,
      status: 'warn',
      reason: 'cl_not_found',
      summary: 'MSVC 컴파일러(cl.exe) 미감지',
      detail: `${primaryVsName}에 C++ 구성요소가 등록되어 있으나 VC\\Tools\\MSVC\\*\\bin\\Hostx64\\x64\\cl.exe를 찾지 못했습니다.${compHint}`,
      vsInstances,
      toolchains: evaluated,
      validToolchains,
      bannedToolchains,
      belowMinToolchains,
      suggestedComponents,
      sdkConfigPath: sdkConfig ? sdkConfig.sdkJsonPath : '',
      engineVersion: sdkConfig ? sdkConfig.engineVersion : '',
    };
  }

  // Windows_SDK.json 미존재 시 설치된 실제 cl.exe 버전 목록을 표시하며 기존 호환 통과
  if (!sdkConfig) {
    const verList = evaluated.map((t) => t.version).join(', ');
    return {
      installed: true,
      partial: false,
      status: 'ok',
      reason: 'ok_no_sdk_json',
      summary: `MSVC ${evaluated[0].version} 확인됨`,
      detail: `${primaryVsName} (MSVC ${verList} 확인됨 — Windows_SDK.json 미감지로 UE 버전별 차단 규칙 미적용)`,
      vsInstances,
      toolchains: evaluated,
      validToolchains: evaluated,
      bannedToolchains: [],
      belowMinToolchains: [],
      suggestedComponents: [],
      sdkConfigPath: '',
      engineVersion: '',
    };
  }

  if (validToolchains.length > 0) {
    const best = validToolchains[0];
    const prefText = best.isPreferred ? '권장 범위 일치' : `최소 ${sdkConfig.minimumVisualCppVersion} 이상`;
    const bannedNote =
      bannedToolchains.length > 0
        ? ` · 참고: 차단 버전(${bannedToolchains.map((b) => b.version).join(', ')}) 병존 중이나 UBT가 유효 버전(${best.version})을 선택합니다.`
        : '';
    return {
      installed: true,
      partial: false,
      status: 'ok',
      reason: 'ok',
      summary:
        bannedToolchains.length > 0
          ? `유효 MSVC ${best.version} 확인됨 (차단 버전 병존)`
          : `유효 MSVC ${best.version} 확인됨`,
      detail: `${best.vsDisplayName || primaryVsName} — 유효 MSVC ${best.version} (${prefText}, 기준: ${engineLabel} Windows_SDK.json)${bannedNote}`,
      vsInstances,
      toolchains: evaluated,
      validToolchains,
      bannedToolchains,
      belowMinToolchains,
      suggestedComponents,
      sdkConfigPath: sdkConfig.sdkJsonPath,
      engineVersion: sdkConfig.engineVersion,
    };
  }

  // 유효 툴체인 없음: Banned만 존재하거나 최소 버전 미달 -> partial: true / 경고 상태 + 권장 컴포넌트 안내
  const onlyBanned = bannedToolchains.length > 0;
  const issueParts = [];
  if (bannedToolchains.length > 0) {
    issueParts.push(
      `차단됨(Banned): ${bannedToolchains.map((b) => `${b.version} [차단범위 ${b.bannedRange}]`).join(', ')}`
    );
  }
  if (belowMinToolchains.length > 0) {
    issueParts.push(
      `최소 버전(${sdkConfig.minimumVisualCppVersion}) 미달: ${belowMinToolchains.map((b) => b.version).join(', ')}`
    );
  }

  const vsNames = Array.from(new Set((vsInstances || []).map((v) => v.displayName).filter(Boolean))).join(', ') || primaryVsName;
  const compGuide =
    suggestedComponents.length > 0
      ? ` Visual Studio Installer → 수정 → 개별 구성 요소에서 권장 컴포넌트 설치 필요: ${suggestedComponents.join(', ')}`
      : ' Visual Studio Installer에서 호환되는 LTSC MSVC 툴체인(x86/x64 + ATL)을 추가로 설치하세요.';

  return {
    installed: false,
    partial: true,
    status: 'warn',
    reason: onlyBanned ? 'banned_only' : 'below_minimum',
    summary: onlyBanned ? '호환 MSVC 없음 (차단된 버전만 설치됨)' : 'MSVC 최소 버전 미달',
    detail: `${vsNames} — ${engineLabel} 기준 유효한 MSVC 툴체인이 없습니다 (${issueParts.join(' / ')}).${compGuide}`,
    vsInstances,
    toolchains: evaluated,
    validToolchains,
    bannedToolchains,
    belowMinToolchains,
    suggestedComponents,
    sdkConfigPath: sdkConfig.sdkJsonPath,
    engineVersion: sdkConfig.engineVersion,
  };
}

function resolveSelectedUeRoot(configuredRoot, ueList) {
  if (configuredRoot) {
    try {
      const norm = path.resolve(configuredRoot);
      if (fs.existsSync(path.join(norm, 'Engine', 'Config', 'Windows', 'Windows_SDK.json'))) {
        return norm;
      }
      const matched = (ueList || []).find((item) => item.path.toLowerCase() === norm.toLowerCase());
      if (matched) return matched.path;
    } catch {}
  }
  const withSdk = (ueList || []).find((item) =>
    fs.existsSync(path.join(item.path, 'Engine', 'Config', 'Windows', 'Windows_SDK.json'))
  );
  return (withSdk && withSdk.path) || (ueList && ueList[0] && ueList[0].path) || '';
}

async function detectVisualStudioCpp(ue5RootOrOptions = '', extraOptions = {}) {
  const opts =
    ue5RootOrOptions && typeof ue5RootOrOptions === 'object'
      ? { ...ue5RootOrOptions }
      : { ...extraOptions, ue5Root: typeof ue5RootOrOptions === 'string' ? ue5RootOrOptions : '' };

  const runExec = opts.execCapture || execCapture;
  const vswherePaths = opts.vswherePaths || [
    'C:\\Program Files (x86)\\Microsoft Visual Studio\\Installer\\vswhere.exe',
    'C:\\Program Files\\Microsoft Visual Studio\\Installer\\vswhere.exe',
  ];

  // 1) Windows_SDK.json 로드 (명시적 sdkConfig > 지정 ue5Root > 자동 탐지 최신 UE5Root)
  let sdkConfig = opts.sdkConfig !== undefined ? opts.sdkConfig : null;
  if (sdkConfig === null && opts.sdkConfig === undefined) {
    let targetUeRoot = opts.ue5Root || '';
    if (!targetUeRoot && opts.ue5Root !== null && !opts.skipAutoDetectUe) {
      const installs = await detectUE5Installations('', opts.detectUeOptions || {});
      targetUeRoot = resolveSelectedUeRoot('', installs);
    }
    if (targetUeRoot) {
      sdkConfig = parseWindowsSdkConfig(targetUeRoot);
    }
  }

  let vsInstances = Array.isArray(opts.vsInstances) ? opts.vsInstances : null;
  if (!vsInstances) {
    const vswhere = vswherePaths.find((p) => fs.existsSync(p));
    if (!vswhere) {
      return {
        installed: false,
        partial: false,
        status: 'missing',
        reason: 'vswhere_missing',
        summary: '미설치',
        detail: 'Visual Studio / C++ Build Tools 미감지 (UE5 C++ 컴파일에 필수)',
        vsInstances: [],
        toolchains: [],
        validToolchains: [],
        bannedToolchains: [],
        belowMinToolchains: [],
        suggestedComponents: collectSuggestedComponents(sdkConfig, []),
        sdkConfigPath: sdkConfig ? sdkConfig.sdkJsonPath : '',
        engineVersion: sdkConfig ? sdkConfig.engineVersion : '',
      };
    }

    const res = await runExec(
      vswhere,
      [
        '-all',
        '-products',
        '*',
        '-requires',
        'Microsoft.VisualStudio.Component.VC.Tools.x86.x64',
        '-utf8',
        '-format',
        'json',
      ],
      { timeoutMs: 6000 }
    );

    let parsed = [];
    if (res.code === 0 && res.stdout && res.stdout.trim()) {
      try {
        const json = JSON.parse(stripBom(res.stdout));
        parsed = Array.isArray(json) ? json : json ? [json] : [];
      } catch {}
    }

    if (parsed.length === 0) {
      // C++ 워크로드 없이 VS만 설치된 상태 점검
      const anyVs = await runExec(vswhere, ['-all', '-products', '*', '-utf8', '-format', 'json'], { timeoutMs: 5000 });
      let anyParsed = [];
      if (anyVs.code === 0 && anyVs.stdout && anyVs.stdout.trim()) {
        try {
          const j = JSON.parse(stripBom(anyVs.stdout));
          anyParsed = Array.isArray(j) ? j : j ? [j] : [];
        } catch {}
      }
      const anyName = (anyParsed[0] && anyParsed[0].displayName) || '';
      if (anyName) {
        const mappedAny = anyParsed.map((inst) => ({
          displayName: inst.displayName || '',
          installationPath: inst.installationPath || '',
          installationVersion: inst.installationVersion || '',
          family: detectVsYearFamily(inst),
        }));
        const suggested = collectSuggestedComponents(sdkConfig, mappedAny);
        const compHint = suggested.length > 0 ? ` (권장 컴포넌트: ${suggested.join(', ')})` : '';
        return {
          installed: false,
          partial: true,
          status: 'missing',
          reason: 'missing_cpp_workload',
          summary: 'C++ 워크로드 누락',
          detail: `${anyName} 설치됨 — 단, 'C++를 사용한 게임/데스크톱 개발' 워크로드(MSVC) 누락${compHint}`,
          vsInstances: mappedAny,
          toolchains: [],
          validToolchains: [],
          bannedToolchains: [],
          belowMinToolchains: [],
          suggestedComponents: suggested,
          sdkConfigPath: sdkConfig ? sdkConfig.sdkJsonPath : '',
          engineVersion: sdkConfig ? sdkConfig.engineVersion : '',
        };
      }
      return {
        installed: false,
        partial: false,
        status: 'missing',
        reason: 'not_installed',
        summary: '미설치',
        detail: 'MSVC C++ 컴파일러가 설치되어 있지 않습니다.',
        vsInstances: [],
        toolchains: [],
        validToolchains: [],
        bannedToolchains: [],
        belowMinToolchains: [],
        suggestedComponents: collectSuggestedComponents(sdkConfig, []),
        sdkConfigPath: sdkConfig ? sdkConfig.sdkJsonPath : '',
        engineVersion: sdkConfig ? sdkConfig.engineVersion : '',
      };
    }

    vsInstances = parsed.map((inst) => ({
      displayName: inst.displayName || '',
      installationPath: inst.installationPath || '',
      installationVersion: inst.installationVersion || '',
      catalog: inst.catalog || {},
      family: detectVsYearFamily(inst),
    }));
  } else {
    vsInstances = vsInstances.map((inst) => ({
      ...inst,
      family: inst.family || detectVsYearFamily(inst),
    }));
  }

  // 2) 각 VS 설치 경로의 VC\Tools\MSVC\* 아래 bin\Hostx64\x64\cl.exe 스캔
  const discoveredCl = [];
  if (Array.isArray(opts.toolchains)) {
    return evaluateMsvcToolchain(opts.toolchains, sdkConfig, vsInstances);
  }

  for (const inst of vsInstances) {
    if (!inst.installationPath) continue;
    const msvcRoot = path.join(inst.installationPath, 'VC', 'Tools', 'MSVC');
    if (!fs.existsSync(msvcRoot)) continue;
    let entries;
    try {
      entries = fs.readdirSync(msvcRoot, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const entry of entries) {
      if (!entry.isDirectory()) continue;
      const clPath = path.join(msvcRoot, entry.name, 'bin', 'Hostx64', 'x64', 'cl.exe');
      if (fs.existsSync(clPath)) {
        discoveredCl.push({
          clPath: path.resolve(clPath),
          folderName: entry.name,
          vsDisplayName: inst.displayName,
          vsFamily: inst.family,
          vsPath: inst.installationPath,
        });
      }
    }
  }

  const versionMap = opts.readClVersions
    ? await opts.readClVersions(discoveredCl.map((d) => d.clPath))
    : await readClExecutableVersions(
        discoveredCl.map((d) => d.clPath),
        runExec
      );

  const toolchains = discoveredCl.map((item) => {
    const verInfo = versionMap instanceof Map
      ? versionMap.get(item.clPath.toLowerCase()) || versionMap.get(item.clPath)
      : versionMap && (versionMap[item.clPath] || versionMap[item.clPath.toLowerCase()]);
    const normalized = normalizeClVersionToMsvc(verInfo, item.folderName);
    return {
      ...normalized,
      clPath: item.clPath,
      vsDisplayName: item.vsDisplayName,
      vsFamily: item.vsFamily,
      vsPath: item.vsPath,
    };
  });

  return evaluateMsvcToolchain(toolchains, sdkConfig, vsInstances);
}

async function detectGit() {
  const res = await execCapture('git', ['--version'], { timeoutMs: 5000 });
  if (res.code === 0 && res.stdout.trim()) {
    return { installed: true, version: res.stdout.trim() };
  }
  const fallback = 'C:\\Program Files\\Git\\cmd\\git.exe';
  if (fs.existsSync(fallback)) {
    const r2 = await execCapture(fallback, ['--version'], { timeoutMs: 5000 });
    if (r2.code === 0) return { installed: true, version: `${r2.stdout.trim()} (PATH 확인 권장)` };
  }
  return { installed: false, version: '' };
}

async function detectPerforce(cfg) {
  const cliRes = await execCapture('p4', ['-V'], { timeoutMs: 5000 });
  const cliInstalled = cliRes.code === 0;
  let cliVer = '';
  if (cliInstalled) {
    const m = (cliRes.stdout || '').match(/Rev\.\s+(.+)/);
    cliVer = m ? m[1].trim() : 'p4 CLI 설치됨';
  }

  // Check Windows Helix Core (P4D) Service
  let serviceInstalled = false;
  let serviceRunning = false;
  let serviceName = '';
  for (const svc of ['Perforce', 'HelixCore', 'p4d']) {
    const q = await execCapture('sc', ['query', svc], { timeoutMs: 4000 });
    if (q.code === 0 && /STATE/i.test(q.stdout || '')) {
      serviceInstalled = true;
      serviceName = svc;
      serviceRunning = /RUNNING/i.test(q.stdout);
      break;
    }
  }

  let serverReachable = false;
  let unicodeMode = false;
  let ticketOk = false;
  let activeSystemUser = '';
  let activeSystemTicketOk = false;
  const configuredUser = cfg.P4User || 'p4bot';
  const port = cfg.P4Port || 'localhost:1666';

  if (cliInstalled) {
    // Use `p4 -ztag info` without forcing -u so we get BOTH exact `... unicode enabled` AND default OS P4USER
    const info = await execCapture('p4', ['-p', port, '-ztag', 'info'], { timeoutMs: 5000 });
    if (info.code === 0) {
      serverReachable = true;
      for (const line of (info.stdout || '').split(/\r?\n/)) {
        const m = line.match(/^\.\.\.\s+([A-Za-z0-9_]+)\s+(.*)$/);
        if (!m) continue;
        const [, key, val] = m;
        if (key === 'unicode' && val.trim().toLowerCase() === 'enabled') unicodeMode = true;
        if (key === 'userName') activeSystemUser = val.trim();
      }

      const login = await execCapture('p4', ['-p', port, '-u', configuredUser, 'login', '-s'], { timeoutMs: 4000 });
      ticketOk = login.code === 0;

      // If configured user (e.g. p4bot) has no ticket yet, check if the PC's current default P4USER is logged in
      if (!ticketOk && activeSystemUser && activeSystemUser.toLowerCase() !== configuredUser.toLowerCase()) {
        const sysLogin = await execCapture('p4', ['-p', port, '-u', activeSystemUser, 'login', '-s'], { timeoutMs: 4000 });
        activeSystemTicketOk = sysLogin.code === 0;
      }
    }
  }

  return {
    cliInstalled,
    cliVer,
    serviceInstalled,
    serviceRunning,
    serviceName,
    serverReachable,
    unicodeMode,
    ticketOk,
    configuredUser,
    activeSystemUser,
    activeSystemTicketOk,
  };
}

async function detectTailscale() {
  const net = detectNetworkIPs();
  let cliInstalled = false;
  const r = await execCapture('tailscale', ['version'], { timeoutMs: 4000 });
  if (r.code === 0) cliInstalled = true;
  else if (fs.existsSync('C:\\Program Files\\Tailscale\\tailscale.exe')) cliInstalled = true;

  return {
    installed: cliInstalled || Boolean(net.tailscaleIp),
    connected: Boolean(net.tailscaleIp),
    ip: net.tailscaleIp || '',
    lanIp: net.lanIp || '',
  };
}

async function detectGhCli() {
  const r = await execCapture('gh', ['--version'], { timeoutMs: 4000 });
  if (r.code !== 0) return { installed: false, loggedIn: false, version: '' };
  const ver = (r.stdout || '').trim().split(/\r?\n/)[0] || 'gh CLI';
  const auth = await execCapture('gh', ['auth', 'status'], { timeoutMs: 4000 });
  return { installed: true, loggedIn: auth.code === 0, version: ver };
}

async function detectWinget() {
  const r = await execCapture('winget', ['--version'], { timeoutMs: 4000 });
  return r.code === 0;
}

async function runFullDiagnostics(configStore, modeOverride = '') {
  const cfg = configStore.get();
  const vcsMode = modeOverride || cfg.VcsMode || 'PerforceHybrid';
  const isP4 = vcsMode === 'PerforceHybrid';

  const uePromise = detectUE5Installations(cfg.UE5Root);
  const vsPromise = uePromise.then((list) => detectVisualStudioCpp(resolveSelectedUeRoot(cfg.UE5Root, list)));

  const [ueList, vsCpp, git, p4, tailscale, gh, hasWinget] = await Promise.all([
    uePromise,
    vsPromise,
    detectGit(),
    detectPerforce(cfg),
    detectTailscale(),
    detectGhCli(),
    detectWinget(),
  ]);

  const totalRamGb = Math.round((os.totalmem() / (1024 ** 3)) * 10) / 10;
  const disk = getDiskUsage(cfg.ArchiveRoot || 'C:\\BuildArchive');
  const freeGb = Math.round((disk.freeBytes / (1024 ** 3)) * 10) / 10;

  const scriptsReady =
    fs.existsSync(path.join(SCRIPTS_DIR, 'Run-UEBuild.ps1')) &&
    fs.existsSync(path.join(SCRIPTS_DIR, 'Sync-P4ToGitHub.ps1'));
  const runnerInstalled = fs.existsSync(path.join(cfg.RunnerDir || 'C:\\actions-runner', 'config.cmd'));
  const runnerConfigured = fs.existsSync(path.join(cfg.RunnerDir || 'C:\\actions-runner', '.runner'));

  const checks = [];

  // 1. Hardware (RAM & SSD)
  const hwStatus = totalRamGb < 16 || freeGb < 80 ? 'warn' : 'ok';
  checks.push({
    id: 'hardware',
    category: 'system',
    name: 'PC 하드웨어 (RAM · SSD 여유 공간)',
    required: true,
    status: hwStatus,
    summary: `RAM ${totalRamGb} GB · ${disk.drive} 여유 ${freeGb} GB`,
    detail:
      hwStatus === 'ok'
        ? 'UE5 올인원 빌드 및 패키징에 충분한 사양입니다.'
        : 'UE5 빌드·패키징에는 RAM 16GB 이상(권장 32GB), 디스크 여유 100GB 이상을 권장합니다.',
  });

  // 2. Unreal Engine 5
  const ueOk = ueList.length > 0;
  checks.push({
    id: 'ue5',
    category: 'build',
    name: 'Unreal Engine 5 (RunUAT.bat)',
    required: true,
    status: ueOk ? 'ok' : 'missing',
    summary: ueOk
      ? ueList.length > 1
        ? `UE ${ueList[0].version} 외 ${ueList.length - 1}개 자동 감지됨`
        : `UE ${ueList[0].version} 자동 감지됨`
      : '설치된 UE5를 찾을 수 없음',
    detail: ueOk
      ? `감지 경로: ${ueList[0].path}`
      : 'Epic Games Launcher에서 Unreal Engine 5를 설치하거나, 다음 단계에서 직접 엔진 폴더를 지정하세요.',
    downloadUrl: 'https://store.epicgames.com/download',
    downloadLabel: 'Epic Games Launcher 열기',
  });

  // 3. Visual Studio / MSVC C++
  const vsStatus = vsCpp.status || (vsCpp.installed ? 'ok' : vsCpp.partial ? 'warn' : 'missing');
  checks.push({
    id: 'vscpp',
    category: 'build',
    name: 'Visual Studio C++ 빌드 도구 (MSVC)',
    required: true,
    status: vsStatus,
    summary: vsCpp.summary || (vsCpp.installed ? '설치됨' : vsCpp.partial ? 'C++ 워크로드 누락' : '미설치'),
    detail: vsCpp.detail,
    suggestedComponents: vsCpp.suggestedComponents || [],
    downloadUrl: 'https://visualstudio.microsoft.com/ko/downloads/',
    downloadLabel: 'VS / Build Tools 다운로드',
    wingetKey: hasWinget && vsStatus === 'missing' ? 'vsbuildtools' : '',
  });

  // 4. Git CLI
  checks.push({
    id: 'git',
    category: 'vcs',
    name: 'Git CLI (git.exe)',
    required: true,
    status: git.installed ? 'ok' : 'missing',
    summary: git.installed ? git.version : '미설치',
    detail: git.installed
      ? 'GitHub 미러링 및 저장소 동기화를 수행할 수 있습니다.'
      : 'GitHub 연동 및 코드 미러링에 필수입니다.',
    downloadUrl: 'https://git-scm.com/download/win',
    downloadLabel: 'Git 공식 다운로드',
    wingetKey: hasWinget ? 'git' : '',
  });

  // 5. Perforce CLI (required in PerforceHybrid)
  checks.push({
    id: 'p4cli',
    category: 'vcs',
    name: 'Perforce CLI (p4.exe)',
    required: isP4,
    status: p4.cliInstalled ? 'ok' : isP4 ? 'missing' : 'optional',
    summary: p4.cliInstalled ? '설치됨' : isP4 ? '미설치 (필수)' : '미설치 (Git 모드에선 불필요)',
    detail: p4.cliInstalled
      ? p4.cliVer
      : 'Perforce 미러링과 로컬 p4 sync에 필수입니다. Helix Command-Line Client(P4)를 설치하세요.',
    downloadUrl: 'https://www.perforce.com/downloads/helix-command-line-client-p4',
    downloadLabel: 'P4 CLI 다운로드',
    wingetKey: hasWinget ? 'p4cli' : '',
  });

  // 6. Perforce Server (P4D)
  const p4dStatus = p4.serverReachable
    ? p4.unicodeMode && p4.ticketOk
      ? 'ok'
      : 'warn'
    : p4.serviceInstalled
      ? 'warn'
      : isP4
        ? 'missing'
        : 'optional';

  let p4Summary = 'Git 모드에선 불필요';
  let p4Detail = '노트북 올인원 구성 시 Windows용 Helix Core Server(P4D)를 설치하세요. 💡 최초 설치 시 생성하는 super 계정은 "관리자 + 본인 작업용" 1개로 겸용하면 무료 5유저(4인+p4bot)를 알뜰하게 쓸 수 있습니다.';
  if (p4.serverReachable) {
    const ticketTxt = p4.ticketOk
      ? `티켓:유효 (${p4.configuredUser})`
      : p4.activeSystemTicketOk
        ? `설정계정(${p4.configuredUser}) 미로그인 · PC 로그인됨(${p4.activeSystemUser})`
        : `티켓:필요 (${p4.configuredUser})`;
    p4Summary = `연결됨 (${cfg.P4Port}) · Unicode:${p4.unicodeMode ? 'ON' : 'OFF'} · ${ticketTxt}`;

    if (p4.unicodeMode && p4.ticketOk) {
      p4Detail = `로컬 Perforce 서버, Unicode 모드, 자동화 계정(${p4.configuredUser}) 티켓이 모두 준비되었습니다.`;
    } else if (!p4.unicodeMode) {
      p4Detail = '한글 깨짐 방지를 위해 Unicode 모드(p4d -xi) 활성화를 권장합니다.';
    } else if (p4.activeSystemTicketOk) {
      p4Detail = `현재 PC에는 '${p4.activeSystemUser}' 계정으로 로그인되어 있습니다. 그대로 쓰려면 우측 [${p4.activeSystemUser} 계정 적용]을 누르거나, 4단계 안내대로 Read-Only '${p4.configuredUser}' 계정을 생성하세요.`;
    } else {
      p4Detail = `서버 연결은 정상입니다! 4단계에서 자동화 계정(${p4.configuredUser})을 만들거나 현재 로그인한 계정으로 P4USER를 맞춰주세요.`;
    }
  } else if (p4.serviceInstalled) {
    p4Summary = `서비스(${p4.serviceName}) 감지됨 — ${p4.serviceRunning ? '연결 확인 필요' : '중지됨'}`;
  } else if (isP4) {
    p4Summary = '로컬 P4D 서버 미감지';
  }

  checks.push({
    id: 'p4d',
    category: 'vcs',
    name: 'Helix Core Server (P4D) 및 연결',
    required: isP4,
    status: p4dStatus,
    summary: p4Summary,
    detail: p4Detail,
    // Do NOT show P4D download button when server is already reachable!
    downloadUrl: p4.serverReachable ? '' : 'https://www.perforce.com/downloads/helix-core-p4d',
    downloadLabel: p4.serverReachable ? '' : '공식 페이지 ↗',
    autoInstallP4D: !p4.serverReachable && !p4.serviceInstalled && isP4,
    applyP4User: p4.serverReachable && !p4.ticketOk && p4.activeSystemTicketOk ? p4.activeSystemUser : '',
    jumpToStep: p4.serverReachable && p4dStatus === 'warn' ? 4 : 0,
  });

  // 7. Tailscale VPN (Recommended)
  checks.push({
    id: 'tailscale',
    category: 'network',
    name: 'Tailscale VPN (팀원 외부 접속 · 웹 대시보드)',
    required: false,
    status: tailscale.connected ? 'ok' : 'warn',
    summary: tailscale.connected
      ? `연결됨 (${tailscale.ip})`
      : tailscale.installed
        ? '설치됨 (로그인 필요)'
        : '미설치 (권장)',
    detail: tailscale.connected
      ? `포트포워딩 없이 팀원들이 ${tailscale.ip} 주소로 P4·공유폴더·웹 대시보드에 안전하게 접속할 수 있습니다.`
      : '포트포워딩 없이 팀원 PC와 내부망처럼 연결하려면 Tailscale 설치를 강력 권장합니다.',
    downloadUrl: 'https://tailscale.com/download/windows',
    downloadLabel: 'Tailscale 다운로드',
    wingetKey: hasWinget ? 'tailscale' : '',
  });

  // 8. Scripts & Directories
  checks.push({
    id: 'scripts',
    category: 'kit',
    name: '빌드 시스템 폴더 & 스크립트 배치',
    required: true,
    status: scriptsReady ? 'ok' : 'warn',
    summary: scriptsReady ? 'C:\\BuildSystem\\Scripts 배치 완료' : '초기 배치 필요 (2단계에서 원클릭 생성)',
    detail: scriptsReady
      ? '빌드·미러링·Discord/Slack·백업 스크립트가 정상 배치되어 있습니다.'
      : '2단계 [필수 폴더 & 스크립트 일괄 생성] 버튼 한 번으로 자동 생성됩니다.',
  });

  // 9. GitHub Runner & gh CLI
  checks.push({
    id: 'runner',
    category: 'ci',
    name: 'GitHub Actions Self-Hosted Runner',
    required: false,
    status: runnerConfigured ? 'ok' : runnerInstalled ? 'warn' : 'warn',
    summary: runnerConfigured
      ? '설치 및 등록 완료'
      : runnerInstalled
        ? '설치됨 (저장소 등록 필요)'
        : '미설치 (3단계에서 원클릭 설치)',
    detail: gh.installed
      ? `보조 도구 GitHub CLI(${gh.version}) 감지됨 — 3단계에서 원클릭 로그인 가능`
      : '3단계에서 GitHub 로그인 후 버튼 클릭만으로 Runner 다운로드 및 자동 등록이 가능합니다.',
    downloadUrl: 'https://cli.github.com/',
    downloadLabel: 'GitHub CLI (선택)',
    wingetKey: hasWinget && !gh.installed ? 'gh' : '',
  });

  const missingRequired = checks.filter((c) => c.required && c.status === 'missing');
  const requiredWarnings = checks.filter((c) => c.required && c.status === 'warn');
  const warnings = checks.filter((c) => c.status === 'warn');
  const passed = checks.filter((c) => c.status === 'ok');

  return {
    scannedAt: new Date().toISOString(),
    vcsMode,
    hasWinget,
    ueInstallations: ueList,
    vsToolchain: vsCpp,
    hardware: { totalRamGb, freeGb, drive: disk.drive },
    network: { tailscaleIp: tailscale.ip, lanIp: tailscale.lanIp },
    summary: {
      total: checks.length,
      passed: passed.length,
      missingRequired: missingRequired.length,
      requiredWarnings: requiredWarnings.length,
      warnings: warnings.length,
      readyToBuild: missingRequired.length === 0 && vsStatus === 'ok',
    },
    checks,
  };
}

async function installViaWinget(wingetKey, stateHub) {
  const pkg = WINGET_ALLOWLIST[wingetKey];
  if (!pkg) {
    throw new Error(`허용되지 않은 설치 패키지입니다: ${wingetKey}`);
  }
  stateHub.appendLog(`=== [winget 자동 설치] ${pkg.label} (${pkg.id}) 설치 시작 ===`, 'cyan');

  const { promise } = spawnStreamed(
    'winget',
    [
      'install',
      '--id',
      pkg.id,
      '-e',
      '--source',
      'winget',
      '--accept-package-agreements',
      '--accept-source-agreements',
    ],
    {},
    (line, stream) => {
      if (line.trim()) {
        stateHub.appendLog(`[winget] ${line}`, stream === 'stderr' ? 'warn' : 'info');
      }
    }
  );
  const code = await promise;
  if (code === 0) {
    stateHub.appendLog(`✔ [winget] ${pkg.label} 설치 완료! (PATH 반영을 위해 앱 재시작이 필요할 수 있습니다.)`, 'success');
  } else {
    stateHub.appendLog(`[winget] ${pkg.label} 설치 종료 (ExitCode=${code})`, 'warn');
  }
  return { ok: code === 0, code, label: pkg.label };
}

module.exports = {
  runFullDiagnostics,
  installViaWinget,
  detectUE5Installations,
  detectVisualStudioCpp,
  readUEEngineVersion,
  readUProjectEngineAssociation,
  checkProjectEngineCompatibility,
  parseWindowsSdkConfig,
  evaluateMsvcToolchain,
  normalizeClVersionToMsvc,
  isVersionInRange,
};

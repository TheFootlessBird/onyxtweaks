# ONYX module: storage-pro (Storage hub scanners). Returns a table that modules\storage-ui.ps1
# merges into $script:Storage. Every scriptblock is self-contained (parameters, $env:, .NET only).
@{
    # Find files >= minBytes under the given roots. Returns objects: Path, Length, LastWrite.
    # System files and cloud-only placeholders are skipped (they free nothing / must not be touched).
    ScanLargeFiles = {
        param($roots, [int64]$minBytes, $progress, $cancel)
        $res = New-Object System.Collections.ArrayList
        $maxRows = 50000
        $seen = [int64]0; $skipped = 0; $capped = $false
        if ($minBytes -lt 1) { $minBytes = 1 }
        $lastTick = [Environment]::TickCount
        foreach ($r in @($roots)) {
            if (-not $r) { continue }
            try { if (-not (Test-Path -LiteralPath $r)) { continue } } catch { continue }
            $stack = New-Object System.Collections.Stack
            $stack.Push([string]$r)
            while ($stack.Count -gt 0) {
                if ($cancel -and (& $cancel)) { break }
                $d = $stack.Pop()
                try { $di = New-Object System.IO.DirectoryInfo $d } catch { $skipped++; continue }
                try {
                    foreach ($f in $di.EnumerateFiles()) {
                        $seen++
                        if (($seen % 2048) -eq 0) {
                            if ($cancel -and (& $cancel)) { break }
                            $now = [Environment]::TickCount
                            if ($progress -and (($now - $lastTick) -ge 300)) { $lastTick = $now; & $progress ("Scanned {0:N0} files so far..." -f $seen) }
                        }
                        try {
                            if ($f.Length -ge $minBytes) {
                                $fa = [int]$f.Attributes
                                if (($fa -band 0x441004) -ne 0) { continue }   # System / Offline / RecallOnOpen / RecallOnDataAccess
                                if ($res.Count -ge $maxRows) { $capped = $true; continue }
                                [void]$res.Add([pscustomobject]@{ Path = $f.FullName; Length = [int64]$f.Length; LastWrite = $f.LastWriteTime })
                            }
                        } catch { }
                    }
                } catch { $skipped++ }
                try {
                    foreach ($sd in $di.EnumerateDirectories()) {
                        try {
                            if (($sd.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                            if ($sd.Name -eq '$Recycle.Bin' -or $sd.Name -eq 'System Volume Information') { continue }
                            $stack.Push($sd.FullName)
                        } catch { }
                    }
                } catch { }
                $now = [Environment]::TickCount
                if ($progress -and (($now - $lastTick) -ge 300)) {
                    $lastTick = $now
                    & $progress ("Scanned {0:N0} files so far..." -f $seen)
                }
            }
        }
        if ($progress) {
            $tail = ''
            if ($skipped -gt 0) { $tail += (' {0:N0} folder(s) skipped (no access or path too long).' -f $skipped) }
            if ($capped) { $tail += (' Showing the first {0:N0} matches - raise Min MB to narrow it down.' -f $maxRows) }
            & $progress (("Scan finished - {0:N0} files checked." -f $seen) + $tail)
        }
        return $res
    }

    # Content-verified duplicates: size buckets -> sampled hash (first 64 KB) -> full SHA-256.
    # Returns groups: Size, Hash, Files (paths). Never groups files that could not be read.
    # OS / program / app-data folders, VCS + package folders, system files and cloud-only
    # placeholders are excluded up front - the duplicate finder only ever offers user files.
    ScanDuplicates = {
        param($root, [int64]$minBytes, $progress, $cancel)
        $bySize = @{}
        $lastTick = [Environment]::TickCount
        $seen = [int64]0
        if ($minBytes -lt 1) { $minBytes = 1 }
        if (-not $root -or -not (Test-Path -LiteralPath $root)) { return @() }
        $skipFull = @{}
        foreach ($v in @($env:SystemRoot, $env:windir, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramData)) {
            if ($v -and $v.Length -gt 3) { $skipFull[$v.TrimEnd('\').ToLowerInvariant()] = $true }
        }
        $skipNames = @{}
        foreach ($n in @('$recycle.bin', 'system volume information', 'appdata', '$winreagent', 'recovery', 'config.msi', '$sysreset', '$windows.~bt', '$windows.~ws', 'windows.old', 'msocache', '$getcurrent', 'winsxs', 'windowsapps', 'node_modules', '.git', '.svn', '.hg')) { $skipNames[$n] = $true }
        $stack = New-Object System.Collections.Stack
        $stack.Push([string]$root)
        while ($stack.Count -gt 0) {
            if ($cancel -and (& $cancel)) { return @() }
            $d = $stack.Pop()
            try { $di = New-Object System.IO.DirectoryInfo $d } catch { continue }
            try {
                foreach ($f in $di.EnumerateFiles()) {
                    $seen++
                    if (($seen % 2048) -eq 0) {
                        if ($cancel -and (& $cancel)) { return @() }
                        $now = [Environment]::TickCount
                        if ($progress -and (($now - $lastTick) -ge 400)) { $lastTick = $now; & $progress ("Scanning: {0:N0} files checked..." -f $seen) }
                    }
                    try {
                        if ($f.Length -ge $minBytes) {
                            if (([int]$f.Attributes -band 0x441404) -ne 0) { continue }   # System / reparse / cloud placeholder
                            $k = [string]$f.Length
                            if (-not $bySize.ContainsKey($k)) { $bySize[$k] = New-Object System.Collections.ArrayList }
                            [void]$bySize[$k].Add($f.FullName)
                        }
                    } catch { }
                }
            } catch { }
            try {
                foreach ($sd in $di.EnumerateDirectories()) {
                    try {
                        if (($sd.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                        if ($skipNames.ContainsKey($sd.Name.ToLowerInvariant())) { continue }
                        if ($skipFull.ContainsKey($sd.FullName.TrimEnd('\').ToLowerInvariant())) { continue }
                        $stack.Push($sd.FullName)
                    } catch { }
                }
            } catch { }
            $now = [Environment]::TickCount
            if ($progress -and (($now - $lastTick) -ge 400)) {
                $lastTick = $now
                & $progress ("Scanning: {0:N0} files checked..." -f $seen)
            }
        }
        if ($progress) { & $progress ("Pass 1 done - hashing candidate files...") }
        $sampleMap = @{}
        $sha1 = [Security.Cryptography.SHA1]::Create()
        try {
            foreach ($k in @($bySize.Keys)) {
                $lst = $bySize[$k]
                if ($lst.Count -lt 2) { continue }
                foreach ($p in @($lst)) {
                    if ($cancel -and (& $cancel)) { return @() }
                    $h = $null
                    $fs = $null
                    try {
                        $fs = New-Object System.IO.FileStream($p, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                        $buf = New-Object byte[] 65536
                        $n = $fs.Read($buf, 0, 65536)
                        if ($n -le 0) { $n = 0 }
                        $h = [BitConverter]::ToString($sha1.ComputeHash($buf, 0, $n)).Replace('-', '')
                    } catch { $h = $null } finally { if ($fs) { try { $fs.Dispose() } catch { } } }
                    if (-not $h) { continue }   # unreadable (locked / denied) - never treat as a duplicate
                    $key = $k + '|' + $h
                    if (-not $sampleMap.ContainsKey($key)) { $sampleMap[$key] = New-Object System.Collections.ArrayList }
                    [void]$sampleMap[$key].Add($p)
                }
                $now = [Environment]::TickCount
                if ($progress -and (($now - $lastTick) -ge 400)) { $lastTick = $now; & $progress 'Hashing candidates...' }
            }
        } finally { try { $sha1.Dispose() } catch { } }
        $groups = New-Object System.Collections.ArrayList
        $chunk = New-Object byte[] 1048576
        foreach ($key in @($sampleMap.Keys)) {
            $lst = $sampleMap[$key]
            if ($lst.Count -lt 2) { continue }
            $full = @{}
            foreach ($p in @($lst)) {
                if ($cancel -and (& $cancel)) { return $groups }
                $h2 = $null
                $fs2 = $null
                $sha2 = [Security.Cryptography.SHA256]::Create()
                try {
                    $fs2 = New-Object System.IO.FileStream($p, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                    $blocks = 0
                    while (($n2 = $fs2.Read($chunk, 0, $chunk.Length)) -gt 0) {
                        [void]$sha2.TransformBlock($chunk, 0, $n2, $null, 0)
                        $blocks++
                        if (($blocks % 64) -eq 0) {
                            if ($cancel -and (& $cancel)) { return $groups }
                            $now = [Environment]::TickCount
                            if ($progress -and (($now - $lastTick) -ge 400)) { $lastTick = $now; & $progress ('Hashing ' + [IO.Path]::GetFileName($p) + '...') }
                        }
                    }
                    [void]$sha2.TransformFinalBlock($chunk, 0, 0)
                    $h2 = [BitConverter]::ToString($sha2.Hash).Replace('-', '')
                } catch { $h2 = $null } finally {
                    if ($fs2) { try { $fs2.Dispose() } catch { } }
                    try { $sha2.Dispose() } catch { }
                }
                if (-not $h2) { continue }
                if (-not $full.ContainsKey($h2)) { $full[$h2] = New-Object System.Collections.ArrayList }
                [void]$full[$h2].Add($p)
            }
            foreach ($hk in @($full.Keys)) {
                $fl = $full[$hk]
                if ($fl.Count -lt 2) { continue }
                $sz = [int64]0
                try { $sz = [int64](Get-Item -LiteralPath @($fl)[0] -Force).Length } catch { }
                [void]$groups.Add([pscustomobject]@{ Size = $sz; Hash = $hk; Files = @($fl) })
            }
        }
        if ($progress) { & $progress ("Duplicate scan finished - {0} group(s)." -f $groups.Count) }
        return $groups
    }

    # Children (folders + files) of a folder with recursive sizes for folders, direct size for files.
    # Polls cancel inside the recursion; callers must not cache a cancelled (partial) result.
    GetChildrenSizes = {
        param($path, $progress, $cancel)
        $out = New-Object System.Collections.ArrayList
        if (-not $path -or -not (Test-Path -LiteralPath $path)) { return $out }
        try { $di = New-Object System.IO.DirectoryInfo $path } catch { return $out }
        try {
            foreach ($f in $di.EnumerateFiles()) {
                try { [void]$out.Add([pscustomobject]@{ Name = $f.Name; FullPath = $f.FullName; IsDir = $false; Bytes = [int64]$f.Length; LastWrite = $f.LastWriteTime }) } catch { }
            }
        } catch { }
        try { $dirs = $di.GetDirectories() } catch { $dirs = @() }
        $i = 0
        $lastTick = [Environment]::TickCount
        foreach ($sd in @($dirs)) {
            if ($cancel -and (& $cancel)) { break }
            $i++
            if ($progress) { & $progress ("Sizing folder {0}/{1}: {2}" -f $i, @($dirs).Count, $sd.Name) }
            try { if (($sd.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue } } catch { }
            $sz = [int64]0
            $cnt = [int64]0
            $dcnt = 0
            $stopped = $false
            $stack = New-Object System.Collections.Stack
            $stack.Push($sd.FullName)
            while ($stack.Count -gt 0) {
                $dcnt++
                $d2 = $stack.Pop()
                try { $di2 = New-Object System.IO.DirectoryInfo $d2 } catch { continue }
                try {
                    foreach ($f2 in $di2.EnumerateFiles()) {
                        try { $sz += $f2.Length } catch { }
                        $cnt++
                        if (($cnt % 4096) -eq 0) {
                            if ($cancel -and (& $cancel)) { $stopped = $true; break }
                            $now = [Environment]::TickCount
                            if ($progress -and (($now - $lastTick) -ge 300)) { $lastTick = $now; & $progress ("Sizing folder {0}/{1}: {2} ({3:N0} files)" -f $i, @($dirs).Count, $sd.Name, $cnt) }
                        }
                    }
                } catch { }
                if ($stopped) { break }
                try {
                    foreach ($sd2 in $di2.EnumerateDirectories()) {
                        try { if (($sd2.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { $stack.Push($sd2.FullName) } } catch { }
                    }
                } catch { }
                if (($dcnt % 64) -eq 0 -and $cancel -and (& $cancel)) { $stopped = $true; break }
            }
            if ($stopped) { break }
            $lw = $null
            try { $lw = $sd.LastWriteTime } catch { }
            [void]$out.Add([pscustomobject]@{ Name = $sd.Name; FullPath = $sd.FullName; IsDir = $true; Bytes = $sz; LastWrite = $lw })
        }
        return $out
    }

    # Top N files (by size) directly inside a folder.
    GetTopFiles = {
        param($path, [int]$topN)
        $res = New-Object System.Collections.ArrayList
        if (-not $path -or -not (Test-Path -LiteralPath $path)) { return $res }
        try { $di = New-Object System.IO.DirectoryInfo $path } catch { return $res }
        try { $files = $di.GetFiles() } catch { $files = @() }
        foreach ($f in @($files | Sort-Object Length -Descending | Select-Object -First $topN)) {
            try { [void]$res.Add([pscustomobject]@{ Name = $f.Name; FullPath = $f.FullName; Bytes = [int64]$f.Length; LastWrite = $f.LastWriteTime }) } catch { }
        }
        return $res
    }

    # Discover project artifact dirs (opt-in cleanup). Returns rows: ProjectDir, ProjectName, ArtifactName, ArtifactPath, Bytes.
    # A folder only counts as an artifact when the project type that produces it is present
    # (node_modules needs package.json, bin/obj need a .NET project file, target needs Cargo/Maven...).
    # Generic names (dist, out, build, coverage) additionally have to be listed in the project's
    # .gitignore - many repos keep hand-written sources in folders with those names.
    ScanProjects = {
        param($root, $progress, $cancel)
        $rows = New-Object System.Collections.ArrayList
        $markers = @('package.json', 'Cargo.toml', 'pyproject.toml', 'setup.py', 'go.mod', 'build.gradle', 'build.gradle.kts', 'pom.xml', 'pubspec.yaml', 'CMakeLists.txt', 'composer.json', 'Gemfile', 'project.godot')
        $py = @('pyproject.toml', 'setup.py')
        $rules = @{
            'node_modules' = @('package.json'); '.next' = @('package.json'); '.nuxt' = @('package.json'); '.parcel-cache' = @('package.json')
            '.turbo' = @('package.json'); '.svelte-kit' = @('package.json'); '.astro' = @('package.json'); '.angular' = @('package.json')
            'target' = @('Cargo.toml', 'pom.xml'); '.gradle' = @('build.gradle', 'build.gradle.kts'); '.dart_tool' = @('pubspec.yaml')
            '.venv' = $py; 'venv' = $py; '.tox' = $py
            '__pycache__' = @('*'); '.pytest_cache' = @('*'); '.mypy_cache' = @('*'); '.ruff_cache' = @('*')
            'cmake-build-debug' = @('CMakeLists.txt'); 'cmake-build-release' = @('CMakeLists.txt')
            '.import' = @('project.godot'); '.godot' = @('project.godot')
            'bin' = @('dotnet'); 'obj' = @('dotnet')
            'build' = @('build.gradle', 'build.gradle.kts', 'pubspec.yaml', 'gitignored')
            'dist' = @('gitignored'); 'out' = @('gitignored'); 'coverage' = @('gitignored')
        }
        if (-not $root -or -not (Test-Path -LiteralPath $root)) { return $rows }
        $stack = New-Object System.Collections.Stack
        $stack.Push(@([string]$root, 0))
        while ($stack.Count -gt 0) {
            if ($cancel -and (& $cancel)) { break }
            $entry = $stack.Pop()
            $d = $entry[0]; $depth = [int]$entry[1]
            try { $di = New-Object System.IO.DirectoryInfo $d } catch { continue }
            if ($di.Name -eq '.git') { continue }
            $have = @{}
            $isDotnet = $false
            try {
                foreach ($m in $di.EnumerateFiles()) {
                    if ($markers -contains $m.Name) { $have[$m.Name] = $true }
                    if ($m.Name -match '\.(cs|vb|fs)proj$') { $isDotnet = $true }
                }
            } catch { }
            if ($isDotnet) { $have['dotnet'] = $true }
            if ($have.Count -gt 0) {
                $ignored = @{}
                try {
                    $gi = Join-Path $di.FullName '.gitignore'
                    if (Test-Path -LiteralPath $gi) {
                        foreach ($ln in @(Get-Content -LiteralPath $gi -TotalCount 2000 -ErrorAction Stop)) {
                            $t = ([string]$ln).Trim()
                            if (-not $t -or $t.StartsWith('#') -or $t.StartsWith('!')) { continue }
                            $t = $t.TrimStart('/').TrimEnd('/').TrimEnd('*').TrimEnd('/')
                            if ($t -and $t -notmatch '[/\\]') { $ignored[$t.ToLowerInvariant()] = $true }
                        }
                    }
                } catch { }
                try { $kids = $di.GetDirectories() } catch { $kids = @() }
                foreach ($k in @($kids)) {
                    if (-not $rules.ContainsKey($k.Name)) { continue }
                    try { if (([int]$k.Attributes -band 0x400) -ne 0) { continue } } catch { continue }
                    $okRule = $false
                    foreach ($need in @($rules[$k.Name])) {
                        if ($need -eq '*') { $okRule = $true; break }
                        if ($need -eq 'gitignored') { if ($ignored.ContainsKey($k.Name.ToLowerInvariant())) { $okRule = $true; break } ; continue }
                        if ($have.ContainsKey($need)) { $okRule = $true; break }
                    }
                    if (-not $okRule) { continue }
                    $sz = [int64]0
                    $cnt = 0
                    $st2 = New-Object System.Collections.Stack
                    $st2.Push($k.FullName)
                    while ($st2.Count -gt 0) {
                        $cnt++
                        if (($cnt % 256) -eq 0 -and $cancel -and (& $cancel)) { break }
                        $d3 = $st2.Pop()
                        try { $di3 = New-Object System.IO.DirectoryInfo $d3 } catch { continue }
                        try { foreach ($f3 in $di3.EnumerateFiles()) { try { $sz += $f3.Length } catch { } } } catch { }
                        try { foreach ($s3 in $di3.EnumerateDirectories()) { try { if (($s3.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { $st2.Push($s3.FullName) } } catch { } } } catch { }
                    }
                    if ($cancel -and (& $cancel)) { break }
                    [void]$rows.Add([pscustomobject]@{ ProjectDir = $di.FullName; ProjectName = $di.Name; ArtifactName = $k.Name; ArtifactPath = $k.FullName; Bytes = $sz })
                    if ($progress) { & $progress ("Found: {0}\{1} ({2})" -f $di.Name, $k.Name, ('{0:N1} MB' -f ($sz / 1MB))) }
                }
            }
            if ($depth -ge 6) { continue }
            try {
                foreach ($sd in $di.EnumerateDirectories()) {
                    try {
                        if (($sd.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                        if ($sd.Name -eq '.git' -or $sd.Name -eq 'node_modules' -or $rules.ContainsKey($sd.Name)) { continue }
                        if ($sd.Name -eq '$Recycle.Bin' -or $sd.Name -eq 'System Volume Information') { continue }
                        $stack.Push(@($sd.FullName, $depth + 1))
                    } catch { }
                }
            } catch { }
        }
        return $rows
    }

    # Export the history file as CSV.
    ExportHistory = {
        param($path, $outFile)
        if (-not (Test-Path -LiteralPath $path)) { return 0 }
        try {
            $recs = @(Get-Content -LiteralPath $path | Where-Object { $_ } | ForEach-Object { try { $_ | ConvertFrom-Json } catch { } })
            $recs | Select-Object Time, Op, Count, Bytes, Outcome | Export-Csv -LiteralPath $outFile -NoTypeInformation -Encoding UTF8 -ErrorAction Stop
            return @($recs).Count
        } catch { return -1 }
    }
}

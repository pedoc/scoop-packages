BeforeAll {
    $repositoryRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $repositoryRoot 'bin/manifest-policy.psm1') -Force
    $core = if ($env:SCOOP_HOME) { $env:SCOOP_HOME } else { Join-Path $env:USERPROFILE 'scoop/apps/scoop/current' }

    function Get-ForwardManifest([string]$App) {
        Read-StrictJsonFile -Path (Join-Path $repositoryRoot "bucket/$App.json")
    }

    # 让钩子测试可以 Mock Scoop 自己的函数（Invoke-ExternalCommand 等）。
    # core.ps1 在 StrictMode 下 dot-source 会因自己的初始化代码报错，与 bin/test.ps1 一样关掉它。
    & {
        Set-StrictMode -Off
        $env:SCOOP = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $core))) ''
        . (Join-Path $core 'lib/core.ps1')
        . (Join-Path $core 'lib/install.ps1')
    }

    function Expand-ForwardTemplate([string]$Template, [string]$Version) {
        & {
            param($Text, $NewVersion, $ScoopCore)
            Set-StrictMode -Off
            . (Join-Path $ScoopCore 'lib/core.ps1')
            . (Join-Path $ScoopCore 'lib/versions.ps1')
            . (Join-Path $ScoopCore 'lib/autoupdate.ps1')
            substitute $Text (Get-VersionSubstitution $NewVersion)
        } $Template $Version $core
    }

    # json_path 供 jsonpath hash 模板契约测试使用（例如 Devin 的 manifest.json 提取）。
    function Invoke-ForwardJsonPath([string]$Json, [string]$JsonPath) {
        & {
            param($Text, $Path, $ScoopCore)
            Set-StrictMode -Off
            . (Join-Path $ScoopCore 'lib/json.ps1')
            json_path $Text $Path $null
        } $Json $JsonPath $core
    }
}

Describe 'Verified forward payload layouts' {
    It 'ships Argus as a standalone x64 task manager without installer hooks or relocated user data' {
        $manifest = Get-ForwardManifest 'argus'
        $version = $manifest['version']

        $manifest['homepage'] | Should -BeExactly 'https://github.com/pedoc/Argus'
        $manifest['license'] | Should -BeExactly 'AGPL-3.0-or-later'
        $manifest['architecture'].Count | Should -Be 1
        $manifest['architecture'].Contains('64bit') | Should -BeTrue
        $manifest['architecture']['64bit']['url'] | Should -BeExactly "https://github.com/pedoc/Argus/releases/download/unsigned-$version/Argus_${version}_x64.exe#/argus.exe"
        $manifest['architecture']['64bit']['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        $manifest.Contains('bin') | Should -BeFalse
        $manifest['shortcuts'][0][0] | Should -BeExactly 'argus.exe'
        $manifest['shortcuts'][0][1] | Should -BeExactly 'Argus'
        $manifest['checkver']['url'] | Should -BeExactly 'https://github.com/pedoc/Argus/releases'
        $manifest['checkver']['regex'] | Should -BeExactly 'unsigned-([\d.]+)'
        foreach ($scope in @($manifest, $manifest['architecture']['64bit'])) {
            foreach ($field in @('depends', 'installer', 'uninstaller', 'pre_install', 'post_install', 'persist')) {
                $scope.Contains($field) | Should -BeFalse -Because "the portable executable needs no $field"
            }
        }
    }

    It 'binds Argus checksum selection to the portable asset rather than the setup executable' {
        $manifest = Get-ForwardManifest 'argus'
        $template = $manifest['autoupdate']['architecture']['64bit']
        $version = '9999.0.0'
        $basename = "Argus_${version}_x64.exe"
        $hashUrl = Expand-ForwardTemplate $template['hash']['url'] $version
        $regex = (Expand-ForwardTemplate $template['hash']['regex'] $version).
            Replace('$sha256', '([a-fA-F0-9]{64})').Replace('$basename', [regex]::Escape($basename))
        $checksums = ('a' * 64) + " *Argus_${version}_x64-setup.exe`n" + ('b' * 64) + " *$basename`n"

        $hashUrl | Should -BeExactly "https://github.com/pedoc/Argus/releases/download/unsigned-$version/SHA256SUMS.txt"
        $match = [regex]::Match($checksums, $regex)
        $match.Success | Should -BeTrue
        $match.Groups[1].Value | Should -BeExactly ('b' * 64)
        [regex]::IsMatch((('a' * 64) + " *Argus_${version}_x64-setup.exe`n"), $regex) | Should -BeFalse
    }

    It 'accepts a future Argus portable update through the real update policy' {
        $before = Get-ForwardManifest 'argus'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $template = $before['autoupdate']['architecture']['64bit']
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['url'] $version
        $after['architecture']['64bit']['hash'] = 'a' * 64

        $after['architecture']['64bit']['url'] | Should -BeExactly "https://github.com/pedoc/Argus/releases/download/unsigned-$version/Argus_${version}_x64.exe#/argus.exe"
        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 1
    }

    It 'flattens the published 3proxy archive root before resolving bin64' {
        $manifest = Get-ForwardManifest '3proxy'
        $template = $manifest['autoupdate']['architecture']['64bit']

        $template['extract_dir'] | Should -BeExactly '3proxy'
        ('3proxy/' + $manifest['bin']) | Should -BeExactly '3proxy/bin64/3proxy.exe'
    }

    It 'updates HackBrowserData binary layout without changing its command alias' {
        $manifest = Get-ForwardManifest 'HackBrowserData'

        $manifest['autoupdate']['bin'][0][0] | Should -BeExactly 'hack-browser-data.exe'
        $manifest['autoupdate']['bin'][0][1] | Should -BeExactly 'HackBrowserData'
    }

    It 'keeps the patchelf shim target aligned with the versioned download filename' {
        $manifest = Get-ForwardManifest 'patchelf'
        $version = '9999.0.0'
        $url = Expand-ForwardTemplate $manifest['autoupdate']['architecture']['64bit']['url'] $version
        $bin = Expand-ForwardTemplate $manifest['autoupdate']['bin'][0][0] $version

        $bin | Should -BeExactly ([IO.Path]::GetFileName(([Uri]$url).AbsolutePath))
        $manifest['autoupdate']['bin'][0][1] | Should -BeExactly 'patchelf'
    }

    It 'aliases future MVEL downloads to the unchanged launcher filename' {
        $manifest = Get-ForwardManifest 'mvel2'
        $launcher = @($manifest['pre_install']) -join "`n"
        $file = [regex]::Match($launcher, 'mvel2-\d+(?:\.\d+)*\.Final\.jar').Value
        $file | Should -Not -BeNullOrEmpty
        $url = Expand-ForwardTemplate $manifest['autoupdate']['architecture']['64bit']['url'] '9999.0.0'

        ([Uri]$url).Fragment | Should -BeExactly "#/$file"
        ([Uri]$url).AbsolutePath | Should -Match 'mvel2-9999\.0\.0\.Final\.jar$'
    }

    It 'ships capa as a standalone 64-bit Windows command from official versioned releases' {
        $manifest = Get-ForwardManifest 'capa'
        $version = $manifest['version']
        $url = "https://github.com/mandiant/capa/releases/download/v$version/capa-v$version-windows.zip"

        $manifest['architecture'].Count | Should -Be 1
        $manifest['architecture'].Contains('64bit') | Should -BeTrue
        $manifest['architecture']['64bit']['url'] | Should -BeExactly $url
        @($manifest['bin']).Count | Should -Be 1
        $manifest['bin'] | Should -BeExactly 'capa.exe'
        $manifest.Contains('depends') | Should -BeFalse
        $manifest.Contains('installer') | Should -BeFalse
        $manifest['license'] | Should -BeExactly 'Apache-2.0'
        $manifest['checkver'] | Should -BeExactly 'github'
        $expandedUrl = Expand-ForwardTemplate $manifest['autoupdate']['architecture']['64bit']['url'] $version
        $expandedUrl | Should -BeExactly $manifest['architecture']['64bit']['url']
    }

    It 'ships hcli as a standalone 64bit command from the official MIT project' {
        $manifest = Get-ForwardManifest 'hcli'

        $manifest['homepage'] | Should -BeExactly 'https://github.com/HexRaysSA/ida-hcli'
        $manifest['license'] | Should -BeExactly 'MIT'
        @($manifest['bin']).Count | Should -Be 1
        $manifest['bin'] | Should -BeExactly 'hcli.exe'
        foreach ($architectures in @($manifest['architecture'], $manifest['autoupdate']['architecture'])) {
            $architectures.Count | Should -Be 1
            $architectures.Contains('64bit') | Should -BeTrue
        }
        $manifest['checkver'] | Should -BeOfType [Collections.IDictionary]
        $manifest['checkver']['url'] | Should -BeExactly 'https://api.github.com/repos/HexRaysSA/ida-hcli/releases?per_page=100'
        foreach ($scope in @($manifest, $manifest['architecture']['64bit'])) {
            foreach ($field in @('depends', 'installer', 'pre_install', 'post_install', 'env_set', 'env_add_path')) {
                $scope.Contains($field) | Should -BeFalse -Because "hcli uses a standard Scoop shim without $field"
            }
        }
    }

    It 'selects the newest stable hcli tag while excluding dev, rc and post-tag variants' {
        $manifest = Get-ForwardManifest 'hcli'
        $manifest['checkver'] | Should -BeOfType [Collections.IDictionary]
        $regex = [regex]::new($manifest['checkver']['regex'])
        $releases = '[{"tag_name": "v0.28.0.dev1"}, {"tag_name": "v0.27.1"}, {"tag_name": "v0.27.0"}]'
        $release = $regex.Match($releases)

        $release.Success | Should -BeTrue
        $release.Groups[1].Value | Should -BeExactly '0.27.1'
        foreach ($tag in @('v0.28.0.dev1', 'v0.28.0-rc1', 'v0.28.0.post1', 'v0.28.0-post1')) {
            $regex.IsMatch('{"tag_name": "' + $tag + '"}') | Should -BeFalse -Because "$tag is not a stable release"
        }
    }

    It 'keeps hcli downloads on official versioned x86_64 releases with a stable shim filename' {
        $manifest = Get-ForwardManifest 'hcli'
        $version = $manifest['version']
        $asset = $manifest['architecture']['64bit']
        $template = $manifest['autoupdate']['architecture']['64bit']['url']
        $url = "https://github.com/HexRaysSA/ida-hcli/releases/download/v$version/hcli-windows-x86_64-$version.exe#/hcli.exe"

        $asset['url'] | Should -BeExactly $url
        $asset['hash'] | Should -BeOfType [string]
        $asset['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        (Expand-ForwardTemplate $template $version) | Should -BeExactly $url
        $futureVersion = '9999.0.0'
        $futureUrl = Expand-ForwardTemplate $template $futureVersion
        $futureUrl | Should -BeExactly "https://github.com/HexRaysSA/ida-hcli/releases/download/v$futureVersion/hcli-windows-x86_64-$futureVersion.exe#/hcli.exe"
    }

    It 'accepts a future hcli 64bit update through the real update policy' {
        $before = Get-ForwardManifest 'hcli'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $after['version'] = $version
        $template = $before['autoupdate']['architecture']['64bit']
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['url'] $version
        $after['architecture']['64bit']['hash'] = 'a' * 64

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core

        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 1
    }

    It 'accepts the reviewed <App> migration through the real update policy' -ForEach @(
        @{ App = '3proxy' },
        @{ App = 'HackBrowserData' },
        @{ App = 'patchelf' },
        @{ App = 'mvel2' },
        @{ App = 'capa' }
    ) {
        $before = Get-ForwardManifest $App
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $after['version'] = $version
        $template = $before['autoupdate']['architecture']['64bit']
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['url'] $version
        $after['architecture']['64bit']['hash'] = 'a' * 64
        if ($template.Contains('extract_dir')) {
            $after['architecture']['64bit']['extract_dir'] = Expand-ForwardTemplate $template['extract_dir'] $version
        }
        if ($before['autoupdate'].Contains('bin')) {
            $target = Expand-ForwardTemplate $before['autoupdate']['bin'][0][0] $version
            $after['bin'] = ,@($target, $before['autoupdate']['bin'][0][1])
        }

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core

        $decision.Allowed | Should -BeTrue -Because $decision.Reason
    }

    It 'does not silently remove the historical xk6ea command during a layout migration' {
        $manifest = Get-ForwardManifest 'xk6'
        $configuration = Read-StrictJsonFile -Path (Join-Path $repositoryRoot '.github/maintenance-exceptions.json')
        $exception = @($configuration['manual'] | Where-Object { $_['app'] -ceq 'xk6' })

        $manifest['bin'] | Should -Contain 'xk6ea.exe'
        $exception.Count | Should -Be 1
        $exception[0]['reason'] | Should -Match 'xk6ea'
    }

    It 'keeps Spotlight revision releases distinguishable and correctly ordered' {
        $manifest = Get-ForwardManifest 'Spotlight-Downloader'
        $regex = [regex]::new($manifest['checkver']['regex'])
        $release = $regex.Match('v2.0.0')
        $revision = $regex.Match('v2.0.0-r1')
        $release.Success | Should -BeTrue
        $revision.Success | Should -BeTrue
        $releaseVersion = $release.Result($manifest['checkver']['replace'])
        $revisionVersion = $revision.Result($manifest['checkver']['replace'])

        $revisionVersion | Should -BeExactly '2.0.0-r1'
        $ordering = & {
            param($OldVersion, $NewVersion, $ScoopCore)
            Set-StrictMode -Off
            . (Join-Path $ScoopCore 'lib/core.ps1')
            . (Join-Path $ScoopCore 'lib/versions.ps1')
            Compare-Version -ReferenceVersion $OldVersion -DifferenceVersion $NewVersion
        } $releaseVersion $revisionVersion $core
        $ordering | Should -BeGreaterThan 0
        $url = Expand-ForwardTemplate $manifest['autoupdate']['architecture']['64bit']['url'] $revisionVersion
        $url | Should -BeExactly 'https://github.com/ORelio/Spotlight-Downloader/releases/download/v2.0.0-r1/SpotlightDL-v2.0.0-r1.zip'
    }
}

Describe 'MiniMax Code portable package contracts' {
    It 'shares the official installer asset across two portable architectures with explicit update guidance' {
        $manifest = Get-ForwardManifest 'minimax-code'
        $version = $manifest['version']

        $manifest['url'] | Should -BeExactly (Expand-ForwardTemplate $manifest['autoupdate']['url'] $version)
        $manifest['hash'] | Should -BeOfType [string]
        $manifest['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        $manifest['architecture'].Count | Should -Be 2
        foreach ($architecture in @('64bit', 'arm64')) {
            $manifest['architecture'].Contains($architecture) | Should -BeTrue
            foreach ($field in @('url', 'hash', 'installer', 'uninstaller', 'persist', 'env_set')) {
                $manifest['architecture'][$architecture].Contains($field) | Should -BeFalse
            }
        }
        foreach ($field in @('installer', 'uninstaller', 'persist', 'env_set')) {
            $manifest.Contains($field) | Should -BeFalse
        }
        @($manifest['shortcuts']).Count | Should -Be 1
        @($manifest['shortcuts'][0]).Count | Should -Be 2
        $manifest['shortcuts'][0][0] | Should -BeExactly 'MiniMax Code.exe'
        $manifest['shortcuts'][0][1] | Should -BeExactly 'MiniMax Code'
        $manifest['license']['identifier'] | Should -BeExactly 'Proprietary'
        $manifest['license']['url'] | Should -BeExactly 'https://agent.minimax.cn/doc/zh/terms-of-service.html'
        $notes = @($manifest['notes']) -join "`n"
        $notes | Should -Match 'scoop update minimax-code'
        $notes | Should -Match '(?i)(native|built-in|原生|内置)'
        $notes | Should -Match '(?i)(block|disabl|prevent|阻止|禁用)'
        $notes | Should -Match '(?i)(may|might|still|仍|可能)'
        $notes | Should -Match '(?i)(update[^\r\n]*(prompt|notif)|(prompt|notif)[^\r\n]*update|更新提示|更新通知)'
    }

    It 'matches only a complete stable version line in the official production YAML feed' {
        $manifest = Get-ForwardManifest 'minimax-code'
        $manifest['checkver']['url'] | Should -BeExactly 'https://filecdn.minimax.chat/public/minimax-agent-prod/release/latest.yml'
        $regex = [regex]::new($manifest['checkver']['regex'])
        foreach ($newline in @("`n", "`r`n")) {
            $match = $regex.Match("version: 9999.0.0${newline}files:${newline}  - url: installer.exe${newline}")
            $match.Success | Should -BeTrue
            $match.Groups[1].Value | Should -BeExactly '9999.0.0'
        }
        foreach ($feed in @(
            '', 'files: []', 'version:', 'version: 3.2.0-rc.1', 'version: 3.2.0-beta',
            'version: 3.2.0+build', 'version: 3.2.0.1', 'version: 3.2', 'version: 3x2x0',
            'version: 3.2.0garbage', 'version: 3.2.0 trailing', 'notversion: 3.2.0',
            '# version: 3.2.0', "files:`n  - version: 3.2.0"
        )) {
            $regex.IsMatch($feed) | Should -BeFalse -Because "'$feed' has no top-level stable version line"
        }
    }

    It 'accepts a future shared SHA256 download through the real policy without mutating either manifest' {
        $before = Get-ForwardManifest 'minimax-code'
        $original = $before | ConvertTo-Json -Depth 100 -Compress
        $after = $original | ConvertFrom-Json -AsHashtable
        $template = $before['autoupdate']
        $template['url'] | Should -BeExactly 'https://filecdn.minimax.chat/public/minimax-agent-prod/release/MiniMax%20Code%20Setup%20$version-x64.exe#/dl.7z'
        $template['hash']['mode'] | Should -BeExactly 'download'
        $template['hash'].Contains('url') | Should -BeFalse
        $template.Contains('architecture') | Should -BeFalse
        (Expand-ForwardTemplate $template['url'] $before['version']) | Should -BeExactly "https://filecdn.minimax.chat/public/minimax-agent-prod/release/MiniMax%20Code%20Setup%20$($before['version'])-x64.exe#/dl.7z"
        $version = '9999.0.0'
        $after['version'] = $version
        $after['url'] = Expand-ForwardTemplate $template['url'] $version
        $after['hash'] = 'a' * 64
        $after['url'] | Should -BeExactly "https://filecdn.minimax.chat/public/minimax-agent-prod/release/MiniMax%20Code%20Setup%20$version-x64.exe#/dl.7z"
        $candidate = $after | ConvertTo-Json -Depth 100 -Compress

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core

        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 2
        (@($decision.Assets.Architecture | Sort-Object) -join ',') | Should -BeExactly '64bit,arm64'
        foreach ($asset in $decision.Assets) {
            $asset.Url | Should -BeExactly $after['url']
            $asset.Hash | Should -BeExactly $after['hash']
        }
        ($before | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly $original
        ($after | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly $candidate
    }

    It 'extracts <Payload> for <Architecture> and removes only installer and updater remnants' -ForEach @(
        @{ Architecture = '64bit'; Payload = 'app-64.7z' },
        @{ Architecture = 'arm64'; Payload = 'app-arm64.7z' }
    ) {
        $manifest = Get-ForwardManifest 'minimax-code'
        $dir = Join-Path $TestDrive "$Architecture/install"
        $userData = Join-Path $TestDrive "$Architecture/AppData/MiniMax Code/settings.json"
        $remnants = @('$PLUGINSDIR', '$R0', 'uninstallerIcon.ico', 'resources/app-update.yml')
        $businessFiles = @('MiniMax Code.exe', 'resources/app.asar', 'resources/business.yml', 'business.txt')
        $fixtureFiles = @('$PLUGINSDIR/app-64.7z', '$PLUGINSDIR/app-arm64.7z', '$R0/setup.bin', 'uninstallerIcon.ico', 'resources/app-update.yml') + $businessFiles
        foreach ($file in $fixtureFiles) {
            $path = Join-Path $dir $file
            New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
            Set-Content -LiteralPath $path -Value $file -NoNewline
        }
        New-Item -ItemType Directory -Path (Split-Path -Parent $userData) -Force | Out-Null
        Set-Content -LiteralPath $userData -Value '用户设置' -NoNewline
        function Expand-7zipArchive { param($Path, $DestinationPath) throw 'Archive extraction must be mocked.' }
        Mock Expand-7zipArchive { param($Path, $DestinationPath) $Path | Should -Exist }
        Mock Start-Process { throw 'Hook tests must not launch installers.' }
        Mock Invoke-WebRequest { throw 'Hook tests must not access the network.' }
        Mock Invoke-RestMethod { throw 'Hook tests must not access the network.' }
        $preInstall = @($manifest['architecture'][$Architecture]['pre_install']) -join "`n"
        $postInstall = @($manifest['post_install']) -join "`n"
        $preInstall | Should -Not -BeNullOrEmpty
        $postInstall | Should -Not -BeNullOrEmpty

        & ([scriptblock]::Create($preInstall))
        Should -Invoke Expand-7zipArchive -Times 1 -Exactly -Scope It
        Should -Invoke Expand-7zipArchive -Times 1 -Exactly -Scope It -ParameterFilter {
            $Path -eq (Join-Path $dir ('$PLUGINSDIR/' + $Payload)) -and $DestinationPath -eq $dir
        }
        & ([scriptblock]::Create($postInstall))

        foreach ($remnant in $remnants) {
            Join-Path $dir $remnant | Should -Not -Exist
        }
        foreach ($file in $businessFiles) {
            Get-Content -LiteralPath (Join-Path $dir $file) -Raw | Should -BeExactly $file
        }
        Join-Path $dir 'resources' | Should -Exist
        Get-Content -LiteralPath $userData -Raw | Should -BeExactly '用户设置'
    }
}

Describe 'DeskBox Inno Setup package contracts' {
    It 'uses distinct official installers for both architectures with Scoop-managed update guidance' {
        $manifest = Get-ForwardManifest 'deskbox'
        $version = $manifest['version']
        $platforms = @{ '64bit' = 'x64'; 'arm64' = 'arm64' }

        $manifest['homepage'] | Should -BeExactly 'https://github.com/Tianyu199509/DeskBox'
        $manifest['license'] | Should -BeExactly 'GPL-3.0-only'
        $manifest['innosetup'] | Should -BeOfType [bool]
        $manifest['innosetup'] | Should -BeTrue
        $manifest['architecture'].Count | Should -Be 2
        foreach ($architecture in @('64bit', 'arm64')) {
            $manifest['architecture'].Contains($architecture) | Should -BeTrue
            $asset = $manifest['architecture'][$architecture]
            $asset['url'] | Should -BeExactly "https://github.com/Tianyu199509/DeskBox/releases/download/v$version/DeskBox_Setup_${version}_$($platforms[$architecture]).exe"
            $asset['hash'] | Should -BeOfType [string]
            $asset['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
            $asset['extract_dir'] | Should -BeExactly '{app}'
        }
        $manifest['architecture']['64bit']['hash'] | Should -Not -Be $manifest['architecture']['arm64']['hash']
        foreach ($scope in @($manifest, $manifest['architecture']['64bit'], $manifest['architecture']['arm64'])) {
            foreach ($field in @('persist', 'installer', 'uninstaller', 'depends', 'env_set')) {
                $scope.Contains($field) | Should -BeFalse -Because "DeskBox does not require $field"
            }
        }
        @($manifest['shortcuts']).Count | Should -Be 1
        @($manifest['shortcuts'][0]).Count | Should -Be 4
        $manifest['shortcuts'][0][0] | Should -BeExactly 'DeskBox.exe'
        $manifest['shortcuts'][0][1] | Should -BeExactly 'DeskBox'
        $manifest['shortcuts'][0][2] | Should -BeExactly ''
        $manifest['shortcuts'][0][3] | Should -BeExactly 'Assets\deskbox.ico'
        $notes = @($manifest['notes']) -join "`n"
        $notes | Should -Match 'scoop update deskbox'
        $notes | Should -Match '(?i)(native|built-in|in-app|self-updat|应用内|原生|内置)'
        $notes | Should -Match '(?i)(block|disabl|prevent|remov|阻止|禁用|移除|删除)'
        $notes | Should -Match '(?i)(may|might|still|仍|可能)'
        $notes | Should -Match '(?i)(update[^\r\n]*(prompt|notif)|(prompt|notif)[^\r\n]*update|更新提示|更新通知)'
    }

    It 'checks official stable releases and validates any custom tag parsing rule' {
        $manifest = Get-ForwardManifest 'deskbox'
        $checkver = $manifest['checkver']
        $checkver | Should -BeOfType [Collections.IDictionary]
        if ($checkver.Contains('github')) {
            $checkver['github'] | Should -BeExactly 'https://github.com/Tianyu199509/DeskBox'
            $source = $checkver['github'] + '/releases/latest'
        } else {
            $source = $checkver['url']
        }
        # GitHub's latest release endpoint excludes drafts and prereleases upstream.
        @(
            'https://github.com/Tianyu199509/DeskBox/releases/latest',
            'https://api.github.com/repos/Tianyu199509/DeskBox/releases/latest'
        ) | Should -Contain $source
        if ($checkver.Contains('regex')) {
            $checkver['regex'] | Should -Not -BeNullOrEmpty
            $regex = [regex]::new($checkver['regex'])
            foreach ($tag in @('v1.5.9', '', 'v1.5.9-rc.1', 'v1.5.9-beta', 'v1.5.9+build', 'v1.5.9garbage', 'v1.5.9.0', 'v1.5', 'v1x5x9', 'not-a-version')) {
                $release = if ($source.StartsWith('https://api.github.com/')) {
                    '{"tag_name": "' + $tag + '", "prerelease": false, "draft": false}'
                } else {
                    '<a href="/Tianyu199509/DeskBox/releases/tag/' + $tag + '">' + $tag + '</a>'
                }
                $match = $regex.Match($release)
                if ($tag -ceq 'v1.5.9') {
                    $match.Success | Should -BeTrue
                    $version = if ($checkver.Contains('replace')) { $match.Result($checkver['replace']) } else { $match.Groups[1].Value }
                    $version | Should -BeExactly '1.5.9'
                } else {
                    $match.Success | Should -BeFalse -Because "'$tag' is not a complete stable version tag"
                }
            }
        }
    }

    It 'accepts two future architecture assets through the real policy without mutating either manifest' {
        $before = Get-ForwardManifest 'deskbox'
        $original = $before | ConvertTo-Json -Depth 100 -Compress
        $after = $original | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $after['version'] = $version
        $platforms = @{ '64bit' = 'x64'; 'arm64' = 'arm64' }
        $templates = $before['autoupdate']['architecture']
        $templates.Count | Should -Be 2
        foreach ($architecture in @('64bit', 'arm64')) {
            $templates.Contains($architecture) | Should -BeTrue
            $template = $templates[$architecture]
            $template.Contains('url') | Should -BeTrue
            $template.Contains('hash') | Should -BeTrue
            $template['hash'] | Should -Not -BeNullOrEmpty
            (Expand-ForwardTemplate $template['url'] $before['version']) | Should -BeExactly $before['architecture'][$architecture]['url']
            # The sidecar must belong to this architecture's installer, not the other one.
            $expandedUrl = Expand-ForwardTemplate $template['url'] $version
            $expandedHashUrl = Expand-ForwardTemplate $template['hash']['url'] $version
            $expandedHashUrl | Should -BeExactly "$expandedUrl.sha256"
            $expandedHashUrl | Should -Match "_$($platforms[$architecture])\.exe\.sha256$"
            $sidecar = '3B8FAD94B8A0E0AE136572AE8DA378C72C406C7C370F875212CB71B8CB586E4A'
            $captured = [regex]::new($template['hash']['regex']).Match($sidecar)
            $captured.Success | Should -BeTrue
            $captured.Groups[1].Value.ToLowerInvariant() | Should -BeExactly $sidecar.ToLowerInvariant()
            $after['architecture'][$architecture]['url'] = $expandedUrl
            $after['architecture'][$architecture]['hash'] = if ($architecture -ceq '64bit') { 'a' * 64 } else { 'b' * 64 }
            $after['architecture'][$architecture]['url'] | Should -BeExactly "https://github.com/Tianyu199509/DeskBox/releases/download/v$version/DeskBox_Setup_${version}_$($platforms[$architecture]).exe"
        }
        $candidate = $after | ConvertTo-Json -Depth 100 -Compress

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core

        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 2
        (@($decision.Assets.Architecture | Sort-Object) -join ',') | Should -BeExactly '64bit,arm64'
        foreach ($asset in $decision.Assets) {
            $asset.Url | Should -BeExactly $after['architecture'][$asset.Architecture]['url']
            $asset.Hash | Should -BeExactly $after['architecture'][$asset.Architecture]['hash']
        }
        ($before | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly $original
        ($after | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly $candidate
    }

    It 'removes only the native updater while preserving application files and external user settings' {
        $manifest = Get-ForwardManifest 'deskbox'
        $dir = Join-Path $TestDrive 'install'
        $businessFiles = @('DeskBox.exe', 'Assets\deskbox.ico', 'Microsoft.WindowsAppRuntime.Bootstrap.dll')
        foreach ($file in @('DeskBox.Updater.exe') + $businessFiles) {
            $path = Join-Path $dir $file
            New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
            Set-Content -LiteralPath $path -Value $file -NoNewline
        }
        $localAppData = Join-Path $TestDrive 'AppData/Local'
        $userData = Join-Path $localAppData 'DeskBox/settings.json'
        $settings = '{"theme":"dark","label":"用户设置"}'
        New-Item -ItemType Directory -Path (Split-Path -Parent $userData) -Force | Out-Null
        Set-Content -LiteralPath $userData -Value $settings -NoNewline
        function Expand-7zipArchive { param($Path, $DestinationPath) throw 'DeskBox hooks must not extract archives.' }
        Mock Expand-7zipArchive { throw 'DeskBox hooks must not extract archives.' }
        Mock Start-Process { throw 'Hook tests must not launch installers.' }
        Mock Invoke-WebRequest { throw 'Hook tests must not access the network.' }
        Mock Invoke-RestMethod { throw 'Hook tests must not access the network.' }
        $postInstall = @($manifest['post_install']) -join "`n"
        $postInstall | Should -Not -BeNullOrEmpty
        $postInstall | Should -Match 'DeskBox\.Updater\.exe'
        $originalLocalAppData = $env:LOCALAPPDATA

        try {
            $env:LOCALAPPDATA = $localAppData
            & ([scriptblock]::Create($postInstall))

            Join-Path $dir 'DeskBox.Updater.exe' | Should -Not -Exist
            foreach ($file in $businessFiles) {
                Get-Content -LiteralPath (Join-Path $dir $file) -Raw | Should -BeExactly $file
            }
            Get-Content -LiteralPath $userData -Raw | Should -BeExactly $settings
            Should -Invoke Expand-7zipArchive -Times 0 -Exactly -Scope It
            Should -Invoke Start-Process -Times 0 -Exactly -Scope It
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly -Scope It
            Should -Invoke Invoke-RestMethod -Times 0 -Exactly -Scope It
        } finally {
            $env:LOCALAPPDATA = $originalLocalAppData
        }
    }
}

Describe 'NSSM fork release package contracts' {
    It 'uses verified fork release archives while exposing only the nssm command' {
        $manifest = Get-ForwardManifest 'nssm'
        $version = $manifest['version']
        $platforms = @{ '64bit' = 'win64'; '32bit' = 'win32' }

        $manifest['homepage'] | Should -BeExactly 'https://github.com/pedoc/nssm'
        $manifest['license'] | Should -BeExactly 'Public Domain'
        $manifest['checkver']['github'] | Should -BeExactly 'https://github.com/pedoc/nssm'
        $manifest['architecture'].Count | Should -Be 2
        @($manifest['bin']).Count | Should -Be 1
        $manifest['bin'] | Should -BeExactly 'nssm.exe'
        foreach ($architecture in @('64bit', '32bit')) {
            $asset = $manifest['architecture'][$architecture]
            $asset['url'] | Should -BeExactly "https://github.com/pedoc/nssm/releases/download/v$version/nssm-$($platforms[$architecture]).zip"
            $asset['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
            foreach ($scope in @($manifest, $asset)) {
                foreach ($field in @('extract_dir', 'installer', 'pre_install', 'post_install', 'persist', 'depends')) {
                    $scope.Contains($field) | Should -BeFalse -Because "NSSM is a standalone root-level executable without $field"
                }
            }
        }
    }

    It 'binds the future <Architecture> payload and checksum to <Platform>' -ForEach @(
        @{ Architecture = '64bit'; Platform = 'win64'; HashCharacter = 'b'; OtherPlatform = 'win32' },
        @{ Architecture = '32bit'; Platform = 'win32'; HashCharacter = 'a'; OtherPlatform = 'win64' }
    ) {
        $manifest = Get-ForwardManifest 'nssm'
        $version = '9999.0.0'
        $template = $manifest['autoupdate']['architecture'][$Architecture]
        $url = Expand-ForwardTemplate $template['url'] $version
        $hashUrl = Expand-ForwardTemplate $template['hash']['url'] $version

        $url | Should -BeExactly "https://github.com/pedoc/nssm/releases/download/v$version/nssm-$Platform.zip"
        $hashUrl | Should -BeExactly ([Uri]::new([Uri]$url, 'SHA256SUMS.txt').AbsoluteUri)
        $checksums = ('a' * 64) + "  nssm-win32.zip`r`n" + ('b' * 64) + "  nssm-win64.zip`r`n"
        $regex = [regex]::new($template['hash']['regex'])
        $match = $regex.Match($checksums)
        $match.Success | Should -BeTrue
        $match.Groups[1].Value | Should -BeExactly ($HashCharacter * 64)
        $regex.IsMatch(('c' * 64) + "  nssm-$OtherPlatform.zip`n") | Should -BeFalse
    }

    It 'accepts a real future NSSM update but rejects swapped architecture URLs' {
        $before = Get-ForwardManifest 'nssm'
        $original = $before | ConvertTo-Json -Depth 100 -Compress
        $after = $original | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $after['version'] = $version
        foreach ($architecture in @('64bit', '32bit')) {
            $template = $before['autoupdate']['architecture'][$architecture]
            $after['architecture'][$architecture]['url'] = Expand-ForwardTemplate $template['url'] $version
            $after['architecture'][$architecture]['hash'] = if ($architecture -ceq '64bit') { 'b' * 64 } else { 'a' * 64 }
        }

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 2
        ($before | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly $original
        $swapped = $after | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $swapped['architecture']['64bit']['url'] = $after['architecture']['32bit']['url']
        $swapped['architecture']['32bit']['url'] = $after['architecture']['64bit']['url']
        $rejected = Get-ManifestUpdateDecision -Before $before -After $swapped -ScoopHome $core
        $rejected.Allowed | Should -BeFalse
    }
}

Describe 'Independent NSSM Next GUI package contracts' {
    It 'installs the complete x64 Next runtime without replacing the legacy nssm command' {
        $manifest = Get-ForwardManifest 'nssmnext'
        $version = $manifest['version']

        $manifest['homepage'] | Should -BeExactly 'https://github.com/pedoc/nssm/tree/main/next'
        $manifest['license'] | Should -BeExactly 'Public Domain'
        $manifest['architecture'].Count | Should -Be 1
        $manifest['architecture'].Contains('64bit') | Should -BeTrue
        $manifest['architecture']['64bit']['url'] | Should -BeExactly "https://github.com/pedoc/nssm/releases/download/next-v$version/NssmNext-$version-win-x64.zip"
        $manifest['architecture']['64bit']['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        $manifest['extract_dir'] | Should -BeExactly 'NssmNext'
        @($manifest['bin']).Count | Should -Be 1
        $manifest['bin'][0][0] | Should -BeExactly 'NssmNext.exe'
        $manifest['bin'][0][1] | Should -BeExactly 'nssmnext'
        $manifest['shortcuts'][0][0] | Should -BeExactly 'NssmNext.exe'
        $manifest['shortcuts'][0][1] | Should -BeExactly 'NSSM Next'
        $manifest['pre_install'] | Should -Match 'Version\.Build -lt 19041'
        foreach ($field in @('installer', 'post_install', 'uninstaller', 'pre_uninstall', 'post_uninstall', 'persist', 'depends')) {
            $manifest.Contains($field) | Should -BeFalse -Because "the portable GUI must not add $field side effects or move service data"
        }
        (Get-ForwardManifest 'nssm')['bin'] | Should -BeExactly 'nssm.exe'
    }

    It 'detects only stable Next tags from <Case> public release feeds' -ForEach @(
        @{
            Case = 'mixed'
            Payload = '<feed><entry><id>tag:github.com,2008:Repository/42/v9999.0.0</id></entry><entry><id>tag:github.com,2008:Repository/42/next-v9999.0.0-preview.1</id></entry><entry><id>tag:github.com,2008:Repository/42/next-v9999.0.0-rc.1</id></entry><entry><id>tag:github.com,2008:Repository/42/next-v9999.0.0+build.1</id></entry><entry><id>tag:github.com,2008:Repository/42/next-v9.8.7</id></entry><entry><id>tag:github.com,2008:Repository/42/next-v9.8.6</id></entry></feed>'
            Expected = '9.8.7'
        },
        @{
            Case = 'single'
            Payload = '<feed><entry><id>tag:github.com,2008:Repository/42/next-v9.8.7</id></entry></feed>'
            Expected = '9.8.7'
        },
        @{
            Case = 'legacy-only'
            Payload = '<feed><entry><id>tag:github.com,2008:Repository/42/v9999.0.0</id></entry></feed>'
            Expected = ''
        }
    ) {
        $manifest = Get-ForwardManifest 'nssmnext'
        $manifest['checkver']['url'] | Should -BeExactly 'https://github.com/pedoc/nssm/releases.atom'
        $manifest['checkver'].Contains('github') | Should -BeFalse
        $match = [regex]::Match($Payload, $manifest['checkver']['regex'])
        if ($Expected) {
            $match.Success | Should -BeTrue
            $match.Groups[1].Value | Should -BeExactly $Expected
        } else {
            $match.Success | Should -BeFalse
        }
    }

    It 'binds future checksums to the exact Next asset name and version' {
        $manifest = Get-ForwardManifest 'nssmnext'
        $version = '9999.0.0'
        $template = $manifest['autoupdate']['architecture']['64bit']
        $url = Expand-ForwardTemplate $template['url'] $version
        $hashUrl = Expand-ForwardTemplate $template['hash']['url'] $version
        $url | Should -BeExactly "https://github.com/pedoc/nssm/releases/download/next-v$version/NssmNext-$version-win-x64.zip"
        $hashUrl | Should -BeExactly ([Uri]::new([Uri]$url, 'SHA256SUMS.txt').AbsoluteUri)
        $basename = [IO.Path]::GetFileName(([Uri]$url).AbsolutePath)
        $pattern = & {
            param($Text, $Name, $ScoopCore)
            Set-StrictMode -Off
            . (Join-Path $ScoopCore 'lib/core.ps1')
            substitute $Text @{ '$basename' = $Name } $true
        } $template['hash']['regex'] $basename $core
        $regex = [regex]::new($pattern)
        $checksums = ('a' * 64) + "  nssm-win64.zip`r`n" + ('b' * 64) + "  $basename`r`n"
        $regex.Match($checksums).Groups[1].Value | Should -BeExactly ('b' * 64)
        foreach ($other in @('nssm-win64.zip', "NssmNext-$version-win-arm64.zip", 'NssmNext-9998.0.0-win-x64.zip', 'NssmNext-9999x0x0-win-x64.zip')) {
            $regex.IsMatch(('c' * 64) + "  $other`n") | Should -BeFalse
        }
    }

    It 'accepts a future Next update but rejects legacy payload or command substitution' {
        $before = Get-ForwardManifest 'nssmnext'
        $original = $before | ConvertTo-Json -Depth 100 -Compress
        $after = $original | ConvertFrom-Json -AsHashtable
        $after['version'] = '9999.0.0'
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $before['autoupdate']['architecture']['64bit']['url'] $after['version']
        $after['architecture']['64bit']['hash'] = 'b' * 64
        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 1
        $decision.Assets[0].Architecture | Should -BeExactly '64bit'
        $wrong = $after | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $wrong['architecture']['64bit']['url'] = 'https://github.com/pedoc/nssm/releases/download/v9999.0.0/nssm-win64.zip'
        (Get-ManifestUpdateDecision -Before $before -After $wrong -ScoopHome $core).Allowed | Should -BeFalse
        $wrong = $after | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $wrong['bin'][0][1] = 'nssm'
        (Get-ManifestUpdateDecision -Before $before -After $wrong -ScoopHome $core).Allowed | Should -BeFalse
        ($before | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly $original
    }
}

Describe 'WinShun portable package contracts' {
    It 'installs the official x64 portable archive with persistent in-folder data' {
        $manifest = Get-ForwardManifest 'winshun'
        $version = $manifest['version']

        $manifest['homepage'] | Should -BeExactly 'https://github.com/LingCore/WinShun'
        $manifest['license'] | Should -BeExactly 'MIT'
        $manifest['checkver'] | Should -BeExactly 'github'
        $manifest['url'] | Should -BeExactly "https://github.com/LingCore/WinShun/releases/download/v$version/WinShun-$version-x64-portable.zip"
        $manifest['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        $manifest['extract_dir'] | Should -BeExactly 'WinShun'
        $manifest['bin'] | Should -BeExactly 'bin\ws.exe'
        $manifest['persist'] | Should -BeExactly 'data'
        @($manifest['shortcuts']).Count | Should -Be 1
        $manifest['shortcuts'][0][0] | Should -BeExactly 'WinShun.exe'
        $manifest['shortcuts'][0][1] | Should -BeExactly 'WinShun'
        foreach ($field in @('architecture', 'installer', 'uninstaller', 'pre_install', 'post_install', 'depends')) {
            $manifest.Contains($field) | Should -BeFalse -Because "the portable archive needs no $field"
        }
    }

    It 'binds future checksums to the portable zip rather than the setup executables' {
        $manifest = Get-ForwardManifest 'winshun'
        $version = '9999.0.0'
        $template = $manifest['autoupdate']
        $url = Expand-ForwardTemplate $template['url'] $version
        $basename = [IO.Path]::GetFileName(([Uri]$url).AbsolutePath)

        $url | Should -BeExactly "https://github.com/LingCore/WinShun/releases/download/v$version/WinShun-$version-x64-portable.zip"
        # Scoop resolves $baseurl from the asset URL, keeping checksums in the same release.
        $template['hash']['url'] | Should -BeExactly '$baseurl/SHA256SUMS.txt'
        ([Uri]::new([Uri]$url, 'SHA256SUMS.txt')).AbsoluteUri | Should -BeExactly "https://github.com/LingCore/WinShun/releases/download/v$version/SHA256SUMS.txt"
        $pattern = & {
            param($Text, $Name, $ScoopCore)
            Set-StrictMode -Off
            . (Join-Path $ScoopCore 'lib/core.ps1')
            $pattern = substitute $Text @{ '$sha256' = '([a-fA-F0-9]{64})' }
            substitute $pattern @{ '$basename' = $Name } $true
        } $template['hash']['regex'] $basename $core
        $regex = [regex]::new($pattern)
        $checksums = ('a' * 64) + "  WinShun-$version-x64-setup.exe`r`n" + ('b' * 64) + "  $basename`r`n"
        $regex.Match($checksums).Groups[1].Value | Should -BeExactly ('b' * 64)
        foreach ($other in @("WinShun-$version-x64-setup.exe", "WinShun-$version-x64-offline-setup.exe", 'WinShun-9998.0.0-x64-portable.zip', "WinShun-$version-arm64-portable.zip")) {
            $regex.IsMatch(('c' * 64) + "  $other`n") | Should -BeFalse
        }
    }

    It 'accepts a future WinShun portable update and rejects payload or persist changes' {
        $before = Get-ForwardManifest 'winshun'
        $original = $before | ConvertTo-Json -Depth 100 -Compress
        $after = $original | ConvertFrom-Json -AsHashtable
        $after['version'] = '9999.0.0'
        $after['url'] = Expand-ForwardTemplate $before['autoupdate']['url'] $after['version']
        $after['hash'] = 'b' * 64

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 1
        $decision.Assets[0].Url | Should -BeExactly $after['url']
        $decision.Assets[0].Hash | Should -BeExactly ('b' * 64)

        $wrong = $after | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $wrong['url'] = 'https://github.com/LingCore/WinShun/releases/download/v9999.0.0/WinShun-9999.0.0-x64-setup.exe'
        (Get-ManifestUpdateDecision -Before $before -After $wrong -ScoopHome $core).Allowed | Should -BeFalse
        $wrong = $after | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $wrong['persist'] = 'other'
        (Get-ManifestUpdateDecision -Before $before -After $wrong -ScoopHome $core).Allowed | Should -BeFalse
        ($before | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly $original
    }

    It 'runs its registration cleanup only on uninstall, never during scoop update' {
        $manifest = Get-ForwardManifest 'winshun'
        $hook = @($manifest['pre_uninstall']) -join "`n"

        $manifest.Contains('post_install') | Should -BeFalse -Because 'installation must not change the portable payload'
        $hook | Should -Match '\$cmd -eq ''uninstall'''
        $hook | Should -Match '--uninstall-cleanup'
        $hook.IndexOf('$cmd -eq') | Should -BeLessThan $hook.IndexOf('--uninstall-cleanup')

        Mock Start-Process { throw 'pre_uninstall must not run during scoop update.' }
        $cmd = 'update'
        $dir = Join-Path $TestDrive 'install'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'WinShun.exe') -Value 'stub' -NoNewline

        & ([scriptblock]::Create($hook))

        Should -Invoke Start-Process -Times 0 -Exactly -Scope It
    }
}

Describe 'Airhand service package contracts' {
    It 'ships the official x64 installer asset unpacked, with the service driven by Scoop' {
        $manifest = Get-ForwardManifest 'airhand'
        $version = $manifest['version']

        $manifest['homepage'] | Should -BeExactly 'https://github.com/sqlpxc/airhand'
        $manifest['license'] | Should -BeExactly 'MIT'
        $manifest['checkver'] | Should -BeOfType [Collections.IDictionary]
        $manifest['checkver']['github'] | Should -BeExactly 'https://github.com/sqlpxc/airhand'
        $manifest['url'] | Should -BeExactly (Expand-ForwardTemplate $manifest['autoupdate']['url'] $version)
        $manifest['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        $manifest['persist'] | Should -BeExactly 'config.toml'
        @($manifest['shortcuts']).Count | Should -Be 1
        $manifest['shortcuts'][0][0] | Should -BeExactly 'airhand.exe'
        $manifest['shortcuts'][0][1] | Should -BeExactly 'Airhand'
        $manifest['architecture'] | Should -BeNullOrEmpty -Because 'Airhand ships one x64 installer'
        $notes = @($manifest['notes']) -join "`n"
        $notes | Should -Match '(?i)admin'
        $notes | Should -Match '(?i)service'
    }

    It 'unpacks the NSIS payload in pre_install and restores the persisted config before --install' {
        $manifest = Get-ForwardManifest 'airhand'
        $preInstall = @($manifest['pre_install']) -join "`n"
        $installer = @($manifest['installer']['script']) -join "`n"
        $postInstall = @($manifest['post_install']) -join "`n"

        $preInstall | Should -Match 'Expand-7zipArchive'
        $preInstall | Should -Match 'config\.toml'
        # Scoop runs "installer" before persist_data, so the config must be in place by then.
        $configLiteral = [regex]::Escape('config.toml').Replace('\.', '.')
        $preInstall.IndexOf($configLiteral) | Should -BeGreaterThan -1
        $installer | Should -Match '--install'
        $installer | Should -Match 'is_admin'
        $installer | Should -Match 'throw'
        $installer.IndexOf('is_admin') | Should -BeLessThan $installer.IndexOf('--install')
        $installer | Should -Match '(?i)RunAs|Invoke-ExternalCommand'
        $postInstall | Should -Match 'PLUGINSDIR'
        $postInstall | Should -Match 'uninstall\.exe'
        $postInstall | Should -Not -Match 'airhand\.exe'
    }

    It 'removes the service through --uninstall and never through --install' {
        $manifest = Get-ForwardManifest 'airhand'
        $uninstaller = @($manifest['uninstaller']['script']) -join "`n"

        $uninstaller | Should -Match '--uninstall'
        $uninstaller | Should -Match 'is_admin'
        $uninstaller | Should -Match 'throw'
        $uninstaller.IndexOf('is_admin') | Should -BeLessThan $uninstaller.IndexOf('--uninstall')
        $uninstaller | Should -Not -Match '--install'
    }

    It 'accepts a future Airhand update but rejects a wrong-architecture payload' {
        $before = Get-ForwardManifest 'airhand'
        $original = $before | ConvertTo-Json -Depth 100 -Compress
        $after = $original | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $futureUrl = Expand-ForwardTemplate $before['autoupdate']['url'] $version
        $after['version'] = $version
        $after['url'] = $futureUrl
        $after['hash'] = 'b' * 64

        $futureUrl | Should -BeExactly "https://github.com/sqlpxc/airhand/releases/download/v$version/Airhand_${version}_windows-x64-setup.exe#/dl.7z"
        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 1
        $decision.Assets[0].Url | Should -BeExactly $futureUrl
        $decision.Assets[0].Hash | Should -BeExactly ('b' * 64)
        ($before | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly $original

        $wrong = $after | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $wrong['url'] = "https://github.com/sqlpxc/airhand/releases/download/v$version/Airhand_${version}_windows-arm64-setup.exe#/dl.7z"
        (Get-ManifestUpdateDecision -Before $before -After $wrong -ScoopHome $core).Allowed | Should -BeFalse
        $wrong = $after | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $wrong['persist'] = 'config'
        (Get-ManifestUpdateDecision -Before $before -After $wrong -ScoopHome $core).Allowed | Should -BeFalse
        $wrong = $after | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $wrong['installer']['script'] = @('Invoke-ExternalCommand "$dir\airhand.exe" -ArgumentList @(''--uninstall'')')
        (Get-ManifestUpdateDecision -Before $before -After $wrong -ScoopHome $core).Allowed | Should -BeFalse
    }

    It 'restores config.toml and keeps the program when the pre_install and post_install hooks run' {
        $manifest = Get-ForwardManifest 'airhand'
        $dir = Join-Path $TestDrive 'install'
        $persistDir = Join-Path $TestDrive 'persist'
        New-Item -ItemType Directory -Path $dir, $persistDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $persistDir 'config.toml') -Value '# control code' -NoNewline
        foreach ($file in @('airhand.exe', '$PLUGINSDIR/System.dll', 'uninstall.exe')) {
            $path = Join-Path $dir $file
            New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
            Set-Content -LiteralPath $path -Value $file -NoNewline
        }
        $preInstall = @($manifest['pre_install']) -join "`n"
        $postInstall = @($manifest['post_install']) -join "`n"

        $dir = $dir; $persist_dir = $persistDir
        # 这里只验证 config.toml 还原与脚手架清理，不解包真实资产、不运行安装器。
        $withoutExtraction = $preInstall -replace 'Expand-7zipArchive[^\r\n]*', 'Write-Output "extraction skipped for this test"'
        & ([scriptblock]::Create($withoutExtraction))
        & ([scriptblock]::Create($postInstall))

        Get-Content -LiteralPath (Join-Path $dir 'config.toml') -Raw | Should -BeExactly '# control code'
        Join-Path $dir 'airhand.exe' | Should -Exist
        Join-Path $dir '$PLUGINSDIR' | Should -Not -Exist
        Join-Path $dir 'uninstall.exe' | Should -Not -Exist
    }
}

Describe 'Airhand relay server package contracts' {
    It 'ships the official x64 server binary as a plain command' {
        $manifest = Get-ForwardManifest 'airhand-server'
        $version = $manifest['version']

        $manifest['homepage'] | Should -BeExactly 'https://github.com/sqlpxc/airhand'
        $manifest['license'] | Should -BeExactly 'MIT'
        $manifest['checkver'] | Should -BeOfType [Collections.IDictionary]
        $manifest['checkver']['github'] | Should -BeExactly 'https://github.com/sqlpxc/airhand'
        $manifest['url'] | Should -BeExactly (Expand-ForwardTemplate $manifest['autoupdate']['url'] $version)
        $manifest['extract_dir'] | Should -BeExactly (Expand-ForwardTemplate $manifest['autoupdate']['extract_dir'] $version)
        $manifest['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        @($manifest['bin']).Count | Should -Be 1
        $manifest['bin'][0][0] | Should -BeExactly 'airhand-server.exe'
        $manifest['bin'][0][1] | Should -BeExactly 'airhand-server'
        foreach ($field in @('architecture', 'installer', 'uninstaller', 'pre_install', 'post_install', 'persist', 'shortcuts', 'depends')) {
            $manifest.Contains($field) | Should -BeFalse -Because "the relay binary needs no $field"
        }
    }

    It 'accepts a future server update through the real policy' {
        $before = Get-ForwardManifest 'airhand-server'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $after['version'] = $version
        $after['url'] = Expand-ForwardTemplate $before['autoupdate']['url'] $version
        $after['extract_dir'] = Expand-ForwardTemplate $before['autoupdate']['extract_dir'] $version
        $after['hash'] = 'c' * 64

        $after['url'] | Should -BeExactly "https://github.com/sqlpxc/airhand/releases/download/v$version/airhand-server_${version}_windows-x64.zip"
        $after['extract_dir'] | Should -BeExactly "airhand-server_${version}_windows-x64"
        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 1
    }
}

Describe 'Weave merge driver package contracts' {
    It 'ships the CLI, merge driver and MCP server from one official Windows release' {
        $manifest = Get-ForwardManifest 'weave'
        $version = $manifest['version']

        $manifest['homepage'] | Should -BeExactly 'https://github.com/Ataraxy-Labs/weave'
        $manifest['license'] | Should -BeExactly 'MIT OR Apache-2.0'
        $manifest['checkver']['github'] | Should -BeExactly 'https://github.com/Ataraxy-Labs/weave'
        $manifest['architecture'].Count | Should -Be 1
        $urls = @($manifest['architecture']['64bit']['url'])
        $urls.Count | Should -Be 3
        $urls[0] | Should -BeExactly "https://github.com/Ataraxy-Labs/weave/releases/download/v$version/weave-cli-x86_64-pc-windows-msvc.zip"
        $urls[1] | Should -BeExactly "https://github.com/Ataraxy-Labs/weave/releases/download/v$version/weave-driver-x86_64-pc-windows-msvc.zip"
        $urls[2] | Should -BeExactly "https://github.com/Ataraxy-Labs/weave/releases/download/v$version/weave-mcp-x86_64-pc-windows-msvc.zip"
        $hashes = @($manifest['architecture']['64bit']['hash'])
        $hashes.Count | Should -Be 3
        foreach ($hash in $hashes) { $hash | Should -Match '^[a-fA-F0-9]{64}$' }
        $bins = @($manifest['bin'])
        $bins.Count | Should -Be 3
        $bins[0] | Should -BeExactly 'weave.exe'
        $bins[1] | Should -BeExactly 'weave-driver.exe'
        $bins[2] | Should -BeExactly 'weave-mcp.exe'
        foreach ($field in @('installer', 'uninstaller', 'pre_install', 'post_install', 'persist', 'shortcuts', 'depends')) {
            $manifest.Contains($field) | Should -BeFalse -Because "the release archives are plain binaries and need no $field"
        }
    }

    It 'binds each future artifact to its own checksums.txt line' {
        $manifest = Get-ForwardManifest 'weave'
        $template = $manifest['autoupdate']['architecture']['64bit']
        $version = '9999.0.0'
        $urls = @($template['url'] | ForEach-Object { Expand-ForwardTemplate $_ $version })
        $hashes = @($template['hash'])
        $expected = @(('a' * 64), ('b' * 64), ('c' * 64))
        $lines = @(
            $expected[0] + '  weave-cli-x86_64-pc-windows-msvc.zip',
            $expected[1] + '  weave-driver-x86_64-pc-windows-msvc.zip',
            $expected[2] + '  weave-mcp-x86_64-pc-windows-msvc.zip'
        ) -join "`n"

        $urls.Count | Should -Be 3
        $hashes.Count | Should -Be 3
        for ($i = 0; $i -lt $urls.Count; $i++) {
            $hashUrl = Expand-ForwardTemplate $hashes[$i]['url'] $version
            $basename = [IO.Path]::GetFileName(([Uri]$urls[$i]).AbsolutePath)
            $regex = (Expand-ForwardTemplate $hashes[$i]['regex'] $version).Replace('$basename', [regex]::Escape($basename))
            $hashUrl | Should -BeExactly "https://github.com/Ataraxy-Labs/weave/releases/download/v$version/checksums.txt"
            $match = [regex]::Match($lines, $regex)
            $match.Success | Should -BeTrue -Because "the template must find $basename in checksums.txt"
            $match.Groups[1].Value | Should -BeExactly $expected[$i]
        }
    }

    It 'accepts a future three-artifact update through the real policy' {
        $before = Get-ForwardManifest 'weave'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $template = $before['autoupdate']['architecture']['64bit']
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = @($template['url'] | ForEach-Object { Expand-ForwardTemplate $_ $version })
        $after['architecture']['64bit']['hash'] = @(('d' * 64), ('e' * 64), ('f' * 64))

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 3
        for ($i = 0; $i -lt 3; $i++) {
            $decision.Assets[$i].Architecture | Should -BeExactly '64bit'
            $decision.Assets[$i].Url | Should -BeExactly $after['architecture']['64bit']['url'][$i]
            $decision.Assets[$i].Hash | Should -BeExactly $after['architecture']['64bit']['hash'][$i]
        }
    }

    It 'rejects a future update that swaps the CLI and driver artifacts' {
        $before = Get-ForwardManifest 'weave'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $template = $before['autoupdate']['architecture']['64bit']
        $after['version'] = $version
        $urls = @($template['url'] | ForEach-Object { Expand-ForwardTemplate $_ $version })
        $urls[0], $urls[1] = $urls[1], $urls[0]
        $after['architecture']['64bit']['url'] = $urls
        $after['architecture']['64bit']['hash'] = @(('d' * 64), ('e' * 64), ('f' * 64))

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeFalse
        $decision.Reason | Should -Match 'url'
    }
}

Describe 'Magpie AI latest channel package contracts' {
    It 'ships one renamed portable exe per architecture with a distinct latest shortcut' {
        $manifest = Get-ForwardManifest 'magpie-ai-latest'
        $version = $manifest['version']

        $manifest['homepage'] | Should -BeExactly 'https://usemagpie.ai'
        $manifest['license'] | Should -BeExactly 'MIT'
        $manifest['checkver']['url'] | Should -BeExactly 'https://usemagpie.ai/api/latest?channel=latest'
        $manifest['checkver']['jsonpath'] | Should -BeExactly '$.version'
        $manifest['architecture'].Count | Should -Be 2
        foreach ($arch in @('64bit', 'arm64')) {
            $manifest['architecture'].Contains($arch) | Should -BeTrue
            $manifest['architecture'][$arch]['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        }
        $manifest['architecture']['64bit']['url'] | Should -BeExactly "https://github.com/yetone/magpie-releases/releases/download/v$version/magpie-windows-amd64.exe#/magpie.exe"
        $manifest['architecture']['arm64']['url'] | Should -BeExactly "https://github.com/yetone/magpie-releases/releases/download/v$version/magpie-windows-arm64.exe#/magpie.exe"
        $manifest['bin'] | Should -BeExactly 'magpie.exe' -Because 'the exe answers full CLI subcommands and must be reachable from PATH'
        $manifest['shortcuts'].Count | Should -Be 1
        $manifest['shortcuts'][0][0] | Should -BeExactly 'magpie.exe'
        $manifest['shortcuts'][0][1] | Should -BeExactly 'Magpie (Latest)'
        foreach ($scope in @($manifest, $manifest['architecture']['64bit'], $manifest['architecture']['arm64'])) {
            foreach ($field in @('installer', 'uninstaller', 'pre_install', 'post_install', 'persist', 'depends')) {
                $scope.Contains($field) | Should -BeFalse -Because "the portable executable needs no $field"
            }
        }
    }

    It 'keeps the stable-channel sibling on its own channel with the same CLI entry' {
        $manifest = Get-ForwardManifest 'magpie-ai'
        $version = $manifest['version']

        $manifest['checkver']['url'] | Should -BeExactly 'https://usemagpie.ai/api/latest?channel=stable'
        $manifest['checkver']['jsonpath'] | Should -BeExactly '$.version'
        $manifest['architecture']['64bit']['url'] | Should -BeExactly "https://github.com/yetone/magpie-releases/releases/download/v$version/magpie-windows-amd64.exe#/magpie.exe"
        $manifest['architecture']['arm64']['url'] | Should -BeExactly "https://github.com/yetone/magpie-releases/releases/download/v$version/magpie-windows-arm64.exe#/magpie.exe"
        $manifest['bin'] | Should -BeExactly 'magpie.exe' -Because 'the exe answers full CLI subcommands and must be reachable from PATH'
        $manifest['shortcuts'][0][1] | Should -BeExactly 'Magpie' -Because 'the stable shortcut keeps the plain name; the latest package uses Magpie (Latest)'
    }

    It 'binds each architecture hash to its own SHA256SUMS line by asset name' {
        $manifest = Get-ForwardManifest 'magpie-ai-latest'
        $template = $manifest['autoupdate']
        $version = '9999.0.0'
        $hashUrl = Expand-ForwardTemplate $template['hash']['url'] $version
        $hashUrl | Should -BeExactly '$baseurl/SHA256SUMS'
        $template['architecture']['64bit'].Contains('hash') | Should -BeFalse -Because 'the shared SHA256SUMS template serves both architectures'
        $template['architecture']['arm64'].Contains('hash') | Should -BeFalse -Because 'the shared SHA256SUMS template serves both architectures'

        # A shuffled SHA256SUMS with decoy magpie-cli lines: name binding must win over position.
        $expected = @{ '64bit' = 'a' * 64; 'arm64' = 'b' * 64 }
        $lines = @(
            ('c' * 64) + '  magpie-cli-windows-arm64.exe',
            $expected['arm64'] + '  magpie-windows-arm64.exe',
            ('d' * 64) + '  magpie-cli-windows-amd64.exe',
            $expected['64bit'] + '  magpie-windows-amd64.exe'
        ) -join "`n"

        foreach ($arch in @('64bit', 'arm64')) {
            $url = Expand-ForwardTemplate $template['architecture'][$arch]['url'] $version
            $clean = $url.Split('#')[0]
            $baseurl = $clean.Substring(0, $clean.LastIndexOf('/'))
            $basename = [IO.Path]::GetFileName(([Uri]$url).AbsolutePath)
            $resolvedHashUrl = $hashUrl.Replace('$baseurl', $baseurl)
            $regex = (Expand-ForwardTemplate $template['hash']['regex'] $version).Replace('$basename', [regex]::Escape($basename))
            $resolvedHashUrl | Should -BeExactly "https://github.com/yetone/magpie-releases/releases/download/v$version/SHA256SUMS"
            $match = [regex]::Match($lines, $regex)
            $match.Success | Should -BeTrue -Because "the template must find $basename in SHA256SUMS"
            $match.Groups[1].Value | Should -BeExactly $expected[$arch]
        }
    }

    It 'accepts a future two-architecture update through the real policy' {
        $before = Get-ForwardManifest 'magpie-ai-latest'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $template = $before['autoupdate']['architecture']
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['64bit']['url'] $version
        $after['architecture']['64bit']['hash'] = 'd' * 64
        $after['architecture']['arm64']['url'] = Expand-ForwardTemplate $template['arm64']['url'] $version
        $after['architecture']['arm64']['hash'] = 'e' * 64

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 2
        foreach ($arch in @('64bit', 'arm64')) {
            $asset = @($decision.Assets | Where-Object Architecture -eq $arch)
            $asset.Count | Should -Be 1
            $asset[0].Url | Should -BeExactly $after['architecture'][$arch]['url']
            $asset[0].Hash | Should -BeExactly $after['architecture'][$arch]['hash']
        }
    }

    It 'rejects a future update that swaps the amd64 and arm64 artifacts' {
        $before = Get-ForwardManifest 'magpie-ai-latest'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $template = $before['autoupdate']['architecture']
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['arm64']['url'] $version
        $after['architecture']['64bit']['hash'] = 'd' * 64
        $after['architecture']['arm64']['url'] = Expand-ForwardTemplate $template['64bit']['url'] $version
        $after['architecture']['arm64']['hash'] = 'e' * 64

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeFalse
        $decision.Reason | Should -Match 'url'
    }
}

Describe 'CodexPlusPlus portable package contracts' {
    It 'tracks the pedoc fork release and its single x64 portable exe' {
        $manifest = Get-ForwardManifest 'CodexPlusPlus'
        $version = $manifest['version']

        $manifest['homepage'] | Should -BeExactly 'https://github.com/pedoc/CodexPlusPlus'
        $manifest['license'] | Should -BeExactly 'AGPL-3.0'
        $manifest['checkver']['github'] | Should -BeExactly 'https://github.com/pedoc/CodexPlusPlus'
        $manifest['architecture'].Count | Should -Be 1
        $manifest['architecture'].Contains('64bit') | Should -BeTrue
        $manifest['architecture']['64bit']['url'] | Should -BeExactly "https://github.com/pedoc/CodexPlusPlus/releases/download/v$version/CodexPlusPlus-$version-windows-x64.zip"
        $manifest['architecture']['64bit']['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        $manifest['shortcuts'].Count | Should -Be 1 -Because 'upstream 2.x ships only codex-plus-plus.exe'
        $manifest['shortcuts'][0][0] | Should -BeExactly 'codex-plus-plus.exe'
        $manifest['shortcuts'][0][1] | Should -BeExactly 'CodexPlusPlus'
        foreach ($scope in @($manifest, $manifest['architecture']['64bit'])) {
            foreach ($field in @('installer', 'uninstaller', 'pre_install', 'post_install', 'persist', 'depends')) {
                $scope.Contains($field) | Should -BeFalse -Because "the portable package needs no $field"
            }
        }
    }

    It 'binds the autoupdate hash to the x64 archive line in SHA256SUMS.txt' {
        $manifest = Get-ForwardManifest 'CodexPlusPlus'
        $template = $manifest['autoupdate']
        $version = '9999.0.0'
        $hashUrl = Expand-ForwardTemplate $template['hash']['url'] $version
        $hashUrl | Should -BeExactly '$baseurl/SHA256SUMS.txt'
        $template['architecture']['64bit'].Contains('hash') | Should -BeFalse -Because 'the checksum template is shared by the manifest'

        $url = Expand-ForwardTemplate $template['architecture']['64bit']['url'] $version
        $clean = $url.Split('#')[0]
        $baseurl = $clean.Substring(0, $clean.LastIndexOf('/'))
        $basename = [IO.Path]::GetFileName(([Uri]$url).AbsolutePath)
        $regex = (Expand-ForwardTemplate $template['hash']['regex'] $version).Replace('$basename', [regex]::Escape($basename))
        $lines = @(
            ('a' * 64) + '  CodexPlusPlus-9999.0.0-windows-arm64.zip',
            ('b' * 64) + '  CodexPlusPlus-9999.0.0-windows-x64-setup.exe',
            ('c' * 64) + "  $basename"
        ) -join "`n"
        $hashUrl.Replace('$baseurl', $baseurl) | Should -BeExactly "https://github.com/pedoc/CodexPlusPlus/releases/download/v$version/SHA256SUMS.txt"
        $match = [regex]::Match($lines, $regex)
        $match.Success | Should -BeTrue -Because "the template must find $basename in SHA256SUMS.txt"
        $match.Groups[1].Value | Should -BeExactly ('c' * 64)
    }

    It 'accepts a future x64 update through the real policy' {
        $before = Get-ForwardManifest 'CodexPlusPlus'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $before['autoupdate']['architecture']['64bit']['url'] $version
        $after['architecture']['64bit']['hash'] = 'd' * 64

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 1
        $decision.Assets[0].Url | Should -BeExactly $after['architecture']['64bit']['url']
        $decision.Assets[0].Hash | Should -BeExactly $after['architecture']['64bit']['hash']
    }
}

Describe 'ToDesk portable package contracts' {
    It 'unpacks one signed installer into two architecture payloads without installer hooks' {
        $manifest = Get-ForwardManifest 'todesk'
        $version = $manifest['version']

        $manifest['url'] | Should -BeExactly "https://update.todesk.com/irrigation/ToDesk_$version.exe#/dl.7z"
        $manifest['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        $manifest['license'] | Should -BeExactly 'Proprietary'
        $manifest['architecture'].Count | Should -Be 2
        foreach ($architecture in @('64bit', '32bit')) {
            $manifest['architecture'].Contains($architecture) | Should -BeTrue
            foreach ($field in @('url', 'hash', 'extract_dir', 'extract_to', 'installer', 'uninstaller')) {
                $manifest['architecture'][$architecture].Contains($field) | Should -BeFalse
            }
        }
        foreach ($field in @('installer', 'uninstaller')) {
            $manifest.Contains($field) | Should -BeFalse
        }
        $preInstall64 = @($manifest['architecture']['64bit']['pre_install']) -join "`n"
        $preInstall32 = @($manifest['architecture']['32bit']['pre_install']) -join "`n"
        $preInstall64 | Should -Match 'app64\.7z'
        $preInstall64 | Should -Not -Match 'app32\.7z'
        $preInstall32 | Should -Match 'app32\.7z'
        $preInstall32 | Should -Not -Match 'app64\.7z'
        $postInstall = @($manifest['post_install']) -join "`n"
        $postInstall | Should -Match 'updater\.exe'
        $postInstall | Should -Match 'PLUGINSDIR'
        @($manifest['shortcuts']).Count | Should -Be 1
        $manifest['shortcuts'][0][0] | Should -BeExactly 'ToDesk.exe'
        $manifest['shortcuts'][0][1] | Should -BeExactly 'ToDesk'
        (@($manifest['persist']) -join ',') | Should -BeExactly 'config.ini,mmkv.default,mmkv.default.crc,sentry.json'
        $notes = @($manifest['notes']) -join "`n"
        $notes | Should -Match 'scoop update todesk'
        $notes | Should -Match 'persist'
        $notes | Should -Match 'ToDesk_Service'
    }

    It 'matches only the versioned Windows installer name on the official download page' {
        $manifest = Get-ForwardManifest 'todesk'
        $manifest['checkver']['url'] | Should -BeExactly 'https://www.todesk.com/download.html'
        $regex = [regex]::new($manifest['checkver']['regex'])
        foreach ($fixture in @(
            'ToDesk_5.5.0.0.exe',
            'https://update.todesk.com/irrigation/ToDesk_6.0.1.2.exe'
        )) {
            $match = $regex.Match($fixture)
            $match.Success | Should -BeTrue -Because "'$fixture' names a versioned Windows installer"
            $match.Groups[1].Value | Should -Match '^[0-9]+(\.[0-9]+){2,3}$'
        }
        ($regex.Match('ToDesk_6.0.1.2.exe').Groups[1].Value) | Should -BeExactly '6.0.1.2'
        foreach ($fixture in @('ToDesk_Installer_1006.exe', 'ToDesk_Lite.exe', 'ToDesk_5.5.0.0.apk', 'ToDesk_TV_4.7.205.apk')) {
            $regex.IsMatch($fixture) | Should -BeFalse -Because "'$fixture' is not a versioned Windows installer"
        }
    }

    It 'accepts a future shared download through the real policy without mutating either manifest' {
        $before = Get-ForwardManifest 'todesk'
        $original = $before | ConvertTo-Json -Depth 100 -Compress
        $after = $original | ConvertFrom-Json -AsHashtable
        $template = $before['autoupdate']
        $template['url'] | Should -BeExactly 'https://update.todesk.com/irrigation/ToDesk_$version.exe#/dl.7z'
        $template['hash']['mode'] | Should -BeExactly 'download'
        $version = '9999.0.0'
        $after['version'] = $version
        $after['url'] = Expand-ForwardTemplate $template['url'] $version
        $after['hash'] = 'a' * 64
        $candidate = $after | ConvertTo-Json -Depth 100 -Compress

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core

        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 2
        (@($decision.Assets.Architecture | Sort-Object) -join ',') | Should -BeExactly '32bit,64bit'
        foreach ($asset in $decision.Assets) {
            $asset.Url | Should -BeExactly "https://update.todesk.com/irrigation/ToDesk_$version.exe#/dl.7z"
            $asset.Hash | Should -BeExactly ('a' * 64)
        }
        ($before | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly $original
        ($after | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly $candidate
    }

    It 'extracts <Payload> for <Architecture> and keeps persist placeholders while removing installer remnants' -ForEach @(
        @{ Architecture = '64bit'; Payload = 'app64.7z' },
        @{ Architecture = '32bit'; Payload = 'app32.7z' }
    ) {
        $manifest = Get-ForwardManifest 'todesk'
        $dir = Join-Path $TestDrive "$Architecture/install"
        $businessFiles = @('ToDesk.exe', 'zagent.exe', 'ToDesk_AiRecorder.dll', 'drivers/tdscreen/tdIdd.inf', 'native/zagent_shared.dll')
        $fixtureFiles = $businessFiles + @('app64.7z', 'app32.7z', 'updater.exe', '$PLUGINSDIR/skin.zip')
        foreach ($file in $fixtureFiles) {
            $path = Join-Path $dir $file
            New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
            Set-Content -LiteralPath $path -Value $file -NoNewline
        }
        function Expand-7zipArchive { param($Path, $DestinationPath) throw 'Archive extraction must be mocked.' }
        Mock Expand-7zipArchive { param($Path, $DestinationPath) $Path | Should -Exist }
        Mock Start-Process { throw 'Hook tests must not launch installers.' }
        Mock Invoke-WebRequest { throw 'Hook tests must not access the network.' }
        Mock Invoke-RestMethod { throw 'Hook tests must not access the network.' }
        $preInstall = @($manifest['architecture'][$Architecture]['pre_install']) -join "`n"
        $postInstall = @($manifest['post_install']) -join "`n"

        & ([scriptblock]::Create($preInstall))

        Should -Invoke Expand-7zipArchive -Times 1 -Exactly -Scope It -ParameterFilter {
            $Path -eq (Join-Path $dir $Payload) -and $DestinationPath -eq $dir
        }
        foreach ($file in @('config.ini', 'mmkv.default', 'mmkv.default.crc', 'sentry.json')) {
            Join-Path $dir $file | Should -Exist -Because 'Scoop persist needs a file source to create file hardlinks'
        }

        & ([scriptblock]::Create($postInstall))

        foreach ($remnant in @('$PLUGINSDIR', 'app64.7z', 'app32.7z', 'updater.exe')) {
            Join-Path $dir $remnant | Should -Not -Exist
        }
        foreach ($file in $businessFiles) {
            Get-Content -LiteralPath (Join-Path $dir $file) -Raw | Should -BeExactly $file
        }
        foreach ($file in @('config.ini', 'mmkv.default', 'mmkv.default.crc', 'sentry.json')) {
            Join-Path $dir $file | Should -Exist
        }
    }
}

Describe 'Devin CLI package contracts' {
    It 'ships both Windows architectures as plain zip bundles with an aliased CLI entry' {
        $manifest = Get-ForwardManifest 'devin'
        $version = $manifest['version']

        $manifest['homepage'] | Should -BeExactly 'https://docs.devin.ai/work-with-devin/devin-cli'
        $manifest['license'] | Should -BeExactly 'Proprietary'
        $manifest['architecture'].Count | Should -Be 2
        foreach ($architecture in @('64bit', 'arm64')) {
            $manifest['architecture'].Contains($architecture) | Should -BeTrue
            $manifest['architecture'][$architecture]['url'] | Should -BeExactly "https://static.devin.ai/cli/$version/devin-$version-$(if ($architecture -eq '64bit') { 'x86_64' } else { 'aarch64' })-pc-windows.zip"
            $manifest['architecture'][$architecture]['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        }
        @($manifest['bin']).Count | Should -Be 1
        $manifest['bin'][0][0] | Should -BeExactly 'bin\devin.exe'
        $manifest['bin'][0][1] | Should -BeExactly 'devin'
        $notes = @($manifest['notes']) -join "`n"
        $notes | Should -Match 'scoop update devin'
        $notes | Should -Match '%LOCALAPPDATA%\\devin'
        $notes | Should -Match 'devin update'
        foreach ($scope in @($manifest, $manifest['architecture']['64bit'], $manifest['architecture']['arm64'])) {
            foreach ($field in @('installer', 'uninstaller', 'pre_install', 'post_install', 'persist', 'shortcuts', 'depends', 'extract_dir')) {
                $scope.Contains($field) | Should -BeFalse -Because "the official bundle layout is already installable and needs no $field"
            }
        }
    }

    It 'tracks the promoted version through the official current manifest' {
        $manifest = Get-ForwardManifest 'devin'
        $manifest['checkver']['url'] | Should -BeExactly 'https://static.devin.ai/cli/current/manifest.json'
        $manifest['checkver']['jsonpath'] | Should -BeExactly '$.version'
    }

    It 'binds each architecture hash to its own platform entry in the versioned manifest' {
        $manifest = Get-ForwardManifest 'devin'
        $template = $manifest['autoupdate']['architecture']
        $other = @{ '64bit' = 'arm64'; 'arm64' = '64bit' }
        $version = '9999.0.0'
        $platforms = @{ '64bit' = 'x86_64-pc-windows'; 'arm64' = 'aarch64-pc-windows' }
        $hashes = @{ '64bit' = 'a' * 64; 'arm64' = 'b' * 64 }
        # A manifest with the two platform entries: jsonpath key binding must win over position.
        $fixture = @{
            version = $version
            platforms = @{
                'aarch64-pc-windows' = @{ sha256 = $hashes['arm64'] }
                'x86_64-pc-windows' = @{ sha256 = $hashes['64bit'] }
            }
        } | ConvertTo-Json -Depth 10 -Compress

        foreach ($architecture in @('64bit', 'arm64')) {
            $url = Expand-ForwardTemplate $template[$architecture]['url'] $version
            $url | Should -BeExactly "https://static.devin.ai/cli/$version/devin-$version-$($platforms[$architecture]).zip"
            $hash = $template[$architecture]['hash']
            $hashUrl = Expand-ForwardTemplate $hash['url'] $version
            $hashUrl | Should -BeExactly "https://static.devin.ai/cli/$version/manifest.json"
            # The jsonpath must address the platform by its quoted key, so Scoop's json_path picks the
            # entry bound to this architecture even if the platforms object reorders.
            $hash['jsonpath'] | Should -BeExactly ('$.platforms[''' + $platforms[$architecture] + '''].sha256')
            $extracted = Invoke-ForwardJsonPath $fixture $hash['jsonpath']
            $extracted | Should -BeExactly $hashes[$architecture] -Because "the template must pick the $($platforms[$architecture]) entry"
            # The other architecture's entry must not satisfy this template.
            $crossed = Invoke-ForwardJsonPath $fixture $template[$other[$architecture]]['hash']['jsonpath']
            $crossed | Should -Not -BeExactly $hashes[$architecture]
        }
    }

    It 'accepts a future two-architecture update through the real policy' {
        $before = Get-ForwardManifest 'devin'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $template = $before['autoupdate']['architecture']
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['64bit']['url'] $version
        $after['architecture']['64bit']['hash'] = 'd' * 64
        $after['architecture']['arm64']['url'] = Expand-ForwardTemplate $template['arm64']['url'] $version
        $after['architecture']['arm64']['hash'] = 'e' * 64

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 2
        foreach ($architecture in @('64bit', 'arm64')) {
            $asset = @($decision.Assets | Where-Object Architecture -eq $architecture)
            $asset.Count | Should -Be 1
            $asset[0].Url | Should -BeExactly $after['architecture'][$architecture]['url']
            $asset[0].Hash | Should -BeExactly $after['architecture'][$architecture]['hash']
        }
    }

    It 'rejects a future update that swaps the x86_64 and aarch64 artifacts' {
        $before = Get-ForwardManifest 'devin'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $template = $before['autoupdate']['architecture']
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['arm64']['url'] $version
        $after['architecture']['64bit']['hash'] = 'd' * 64
        $after['architecture']['arm64']['url'] = Expand-ForwardTemplate $template['64bit']['url'] $version
        $after['architecture']['arm64']['hash'] = 'e' * 64

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeFalse
        $decision.Reason | Should -Match 'url'
    }
}

Describe 'Memurai package contracts' {
    It 'unpacks the official x64 MSI into a flat portable layout without registering a service' {
        $manifest = Get-ForwardManifest 'memurai'
        $version = $manifest['version']

        $manifest['homepage'] | Should -BeExactly 'https://www.memurai.com/'
        $manifest['license'] | Should -BeExactly 'Proprietary'
        $manifest['architecture'].Count | Should -Be 1
        $manifest['architecture'].Contains('64bit') | Should -BeTrue
        $manifest['architecture']['64bit']['url'] | Should -BeExactly "https://dist.memurai.com/releases/Memurai-Developer/$version/Memurai-for-Redis-v$version.msi"
        $manifest['architecture']['64bit']['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        $manifest['extract_dir'] | Should -BeExactly 'Memurai'
        (@($manifest['bin']) -join ',') | Should -BeExactly 'memurai.exe,memurai-cli.exe,memurai-check-aof.exe,memurai-check-rdb.exe'
        (@($manifest['persist']) -join ',') | Should -BeExactly 'memurai.conf,data'
        foreach ($scope in @($manifest, $manifest['architecture']['64bit'])) {
            foreach ($field in @('installer', 'uninstaller', 'shortcuts', 'depends', 'env_add_path', 'env_set')) {
                $scope.Contains($field) | Should -BeFalse -Because "the MSI is only unpacked, with no service, firewall rule or installer ($field)"
            }
        }
        $notes = @($manifest['notes']) -join "`n"
        $notes | Should -Match 'INSTALL_SERVICE=0'
        $notes | Should -Match 'memurai\.conf'
        $notes | Should -Match '10 days'
        $notes | Should -Match 'persist'
    }

    It 'tracks the Developer release version through the official variables API' {
        $manifest = Get-ForwardManifest 'memurai'

        $manifest['checkver']['url'] | Should -BeExactly 'https://vars.memurai.com/api/variables'
        $manifest['checkver']['jsonpath'] | Should -BeExactly '$.MEMURAI_VERSION_SHORT'
        $manifest['checkver'].Contains('script') | Should -BeFalse
        $fixture = '{"MEMURAI_VERSION_SHORT":"9999.0.0","MEMURAI_VERSION":"9999.0.0 - Redis API 8.2"}'
        Invoke-ForwardJsonPath $fixture $manifest['checkver']['jsonpath'] | Should -BeExactly '9999.0.0'
    }

    It 'accepts a future Memurai MSI update through the real policy' {
        $before = Get-ForwardManifest 'memurai'
        $original = $before | ConvertTo-Json -Depth 100 -Compress
        $after = $original | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $template = $before['autoupdate']['architecture']['64bit']
        $template['hash']['mode'] | Should -BeExactly 'download'

        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['url'] $version
        $after['architecture']['64bit']['hash'] = 'a' * 64

        $after['architecture']['64bit']['url'] | Should -BeExactly "https://dist.memurai.com/releases/Memurai-Developer/$version/Memurai-for-Redis-v$version.msi"
        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 1
        $decision.Assets[0].Url | Should -BeExactly $after['architecture']['64bit']['url']
        $decision.Assets[0].Hash | Should -BeExactly ('a' * 64)
        ($before | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly $original
    }

    It 'rejects a future update that points at a different MSI filename' {
        $before = Get-ForwardManifest 'memurai'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = "https://dist.memurai.com/releases/Memurai-Developer/$version/Memurai-Developer-v$version.msi"
        $after['architecture']['64bit']['hash'] = 'a' * 64

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeFalse
        $decision.Reason | Should -Match 'url'
    }

    It 'writes a first-run memurai.conf that keeps data and logs in the persist directory' {
        $manifest = Get-ForwardManifest 'memurai'
        $preInstall = @($manifest['pre_install']) -join "`n"
        $dir = Join-Path $TestDrive 'app'
        $persist_dir = Join-Path $TestDrive 'persist dir'
        New-Item -ItemType Directory -Path (Join-Path $dir 'Samples') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'Samples/memurai.conf') -Value "port 6379`ndir ./`nlogfile `"memurai-log.txt`"" -NoNewline

        & ([scriptblock]::Create($preInstall))

        $confPath = Join-Path $dir 'memurai.conf'
        $confPath | Should -Exist
        $conf = Get-Content -LiteralPath $confPath -Raw
        $base = $persist_dir -replace '\\', '/'
        $conf | Should -Match ('(?m)^dir "' + [regex]::Escape($base) + '/data"$')
        $conf | Should -Match ('(?m)^logfile "' + [regex]::Escape($base) + '/memurai-log.txt"$')
        $conf | Should -Match '(?m)^port 6379$'
        $bytes = [IO.File]::ReadAllBytes($confPath)
        ($bytes[0] -eq 0xEF) | Should -BeFalse
    }

    It 'keeps an existing persisted memurai.conf when pre_install runs for an update' {
        $manifest = Get-ForwardManifest 'memurai'
        $preInstall = @($manifest['pre_install']) -join "`n"
        $dir = Join-Path $TestDrive 'app-update'
        $persist_dir = Join-Path $TestDrive 'persist-update'
        New-Item -ItemType Directory -Path (Join-Path $dir 'Samples'), $persist_dir -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $dir 'Samples/memurai.conf'), 'sample')
        [IO.File]::WriteAllText((Join-Path $persist_dir 'memurai.conf'), "custom`n")

        & ([scriptblock]::Create($preInstall))

        (Test-Path -LiteralPath (Join-Path $dir 'memurai.conf')) | Should -BeFalse
        (Get-Content -LiteralPath (Join-Path $persist_dir 'memurai.conf') -Raw) | Should -BeExactly "custom`n"
    }
}

Describe 'Redis Windows package contracts' {
    It 'ships the official x64 MSYS2 service archive with all Redis tools and persisted config' {
        $manifest = Get-ForwardManifest 'redis-windows'
        $version = $manifest['version']

        $manifest['homepage'] | Should -BeExactly 'https://github.com/redis-windows/redis-windows'
        $manifest['license'] | Should -Match 'Apache-2\.0'
        $manifest['license'] | Should -Match 'AGPL-3\.0-only'
        $manifest['architecture'].Count | Should -Be 1
        $manifest['architecture'].Contains('64bit') | Should -BeTrue
        $asset = $manifest['architecture']['64bit']
        $asset['url'] | Should -BeExactly "https://github.com/redis-windows/redis-windows/releases/download/$version/Redis-$version-Windows-x64-msys2-with-Service.zip"
        $asset['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        $asset['extract_dir'] | Should -BeExactly "Redis-$version-Windows-x64-msys2-with-Service"
        (@($manifest['bin']) -join ',') | Should -BeExactly 'redis-server.exe,redis-cli.exe,redis-benchmark.exe,redis-check-aof.exe,redis-check-rdb.exe,redis-sentinel.exe,RedisService.exe'
        (@($manifest['persist']) -join ',') | Should -BeExactly 'redis.conf,data'
        foreach ($scope in @($manifest, $asset)) {
            foreach ($field in @('installer', 'uninstaller', 'shortcuts', 'depends', 'env_add_path', 'env_set')) {
                $scope.Contains($field) | Should -BeFalse -Because "the official zip is unpacked directly without $field"
            }
        }
        $notes = @($manifest['notes']) -join "`n"
        $notes | Should -Match 'RedisService run --foreground'
        $notes | Should -Match 'local development'
        $notes | Should -Match 'Main bucket'
        $notes | Should -Match 'persist'
    }

    It 'tracks upstream GitHub releases and accepts a future asset update through the real policy' {
        $before = Get-ForwardManifest 'redis-windows'
        $before['checkver']['github'] | Should -BeExactly 'https://github.com/redis-windows/redis-windows'
        $original = $before | ConvertTo-Json -Depth 100 -Compress
        $after = $original | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $template = $before['autoupdate']['architecture']['64bit']
        $template['hash']['mode'] | Should -BeExactly 'download'

        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['url'] $version
        $after['architecture']['64bit']['extract_dir'] = Expand-ForwardTemplate $template['extract_dir'] $version
        $after['architecture']['64bit']['hash'] = 'a' * 64

        $after['architecture']['64bit']['url'] | Should -BeExactly "https://github.com/redis-windows/redis-windows/releases/download/$version/Redis-$version-Windows-x64-msys2-with-Service.zip"
        $after['architecture']['64bit']['extract_dir'] | Should -BeExactly "Redis-$version-Windows-x64-msys2-with-Service"
        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 1
        $decision.Assets[0].Url | Should -BeExactly $after['architecture']['64bit']['url']
        $decision.Assets[0].Hash | Should -BeExactly ('a' * 64)
        ($before | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly $original
    }

    It 'rejects a future update that switches archive variant or extract directory' {
        $before = Get-ForwardManifest 'redis-windows'
        $version = '9999.0.0'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = "https://github.com/redis-windows/redis-windows/releases/download/$version/Redis-$version-Windows-x64-cygwin-with-Service.zip"
        $after['architecture']['64bit']['extract_dir'] = Expand-ForwardTemplate $before['autoupdate']['architecture']['64bit']['extract_dir'] $version
        $after['architecture']['64bit']['hash'] = 'a' * 64
        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeFalse
        $decision.Reason | Should -Match 'url'

        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $before['autoupdate']['architecture']['64bit']['url'] $version
        $after['architecture']['64bit']['extract_dir'] = "Redis-$version-Windows-x64-cygwin-with-Service"
        $after['architecture']['64bit']['hash'] = 'a' * 64
        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeFalse
        $decision.Reason | Should -Match 'extract_dir'
    }

    It 'writes a first-run redis.conf that points data at the persist directory' {
        $manifest = Get-ForwardManifest 'redis-windows'
        $preInstall = @($manifest['pre_install']) -join "`n"
        $dir = Join-Path $TestDrive 'redis-app'
        $persist_dir = Join-Path $TestDrive 'redis persist'
        New-Item -ItemType Directory -Path $dir, $persist_dir -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $dir 'redis.conf'), "port 6379`ndir ./`n", [Text.UTF8Encoding]::new($false))

        & ([scriptblock]::Create($preInstall))

        $confPath = Join-Path $dir 'redis.conf'
        $conf = Get-Content -LiteralPath $confPath -Raw
        $base = $persist_dir -replace '\\', '/'
        $conf | Should -Match ('(?m)^dir "' + [regex]::Escape($base) + '/data"$')
        $conf | Should -Match '(?m)^port 6379$'
        $bytes = [IO.File]::ReadAllBytes($confPath)
        ($bytes[0] -eq 0xEF) | Should -BeFalse
    }

    It 'keeps an existing persisted redis.conf and leaves the fresh sample untouched on update' {
        $manifest = Get-ForwardManifest 'redis-windows'
        $preInstall = @($manifest['pre_install']) -join "`n"
        $dir = Join-Path $TestDrive 'redis-update'
        $persist_dir = Join-Path $TestDrive 'redis persist-update'
        New-Item -ItemType Directory -Path $dir, $persist_dir -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $dir 'redis.conf'), "port 6379`ndir ./`n")
        [IO.File]::WriteAllText((Join-Path $persist_dir 'redis.conf'), "custom`n")

        & ([scriptblock]::Create($preInstall))

        (Get-Content -LiteralPath (Join-Path $dir 'redis.conf') -Raw) | Should -BeExactly "port 6379`ndir ./`n"
        (Get-Content -LiteralPath (Join-Path $persist_dir 'redis.conf') -Raw) | Should -BeExactly "custom`n"
    }
}

Describe 'Ziplyn archive manager package contracts' {
    It 'ships the portable x64 bundle with the desktop app, CLI and MCP server' {
        $manifest = Get-ForwardManifest 'ziplyn'
        $version = $manifest['version']

        $manifest['homepage'] | Should -BeExactly 'https://github.com/Astral-Yang/ziplyn'
        $manifest['license'] | Should -BeExactly 'MIT'
        $manifest['checkver']['github'] | Should -BeExactly 'https://github.com/Astral-Yang/ziplyn'
        $manifest['architecture'].Count | Should -Be 1
        $manifest['architecture'].Contains('64bit') | Should -BeTrue
        $manifest['architecture']['64bit']['url'] | Should -BeExactly "https://github.com/Astral-Yang/ziplyn/releases/download/v$version/Ziplyn-$version-windows-x64-portable.zip"
        $manifest['architecture']['64bit']['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        $manifest['architecture']['64bit']['extract_dir'] | Should -BeExactly "ziplyn-$version-windows-x64"
        $bins = @($manifest['bin'])
        $bins.Count | Should -Be 3
        $bins[0] | Should -BeExactly 'ziplyn.exe'
        $bins[1] | Should -BeExactly 'ziplark.exe'
        $bins[2] | Should -BeExactly 'ziplark-mcp.exe'
        $manifest['shortcuts'].Count | Should -Be 1
        $manifest['shortcuts'][0][0] | Should -BeExactly 'ziplyn.exe'
        $manifest['shortcuts'][0][1] | Should -BeExactly 'Ziplyn'
        foreach ($scope in @($manifest, $manifest['architecture']['64bit'])) {
            foreach ($field in @('installer', 'uninstaller', 'pre_install', 'post_install', 'persist', 'depends')) {
                $scope.Contains($field) | Should -BeFalse -Because "the portable archive needs no $field"
            }
        }
    }

    It 'binds the future portable hash to its own SHA256SUMS-windows.txt line' {
        $manifest = Get-ForwardManifest 'ziplyn'
        $template = $manifest['autoupdate']['architecture']['64bit']
        $version = '9999.0.0'
        $url = Expand-ForwardTemplate $template['url'] $version
        $url | Should -BeExactly "https://github.com/Astral-Yang/ziplyn/releases/download/v$version/Ziplyn-$version-windows-x64-portable.zip"
        (Expand-ForwardTemplate $template['extract_dir'] $version) | Should -BeExactly "ziplyn-$version-windows-x64"

        $hashUrl = Expand-ForwardTemplate $template['hash']['url'] $version
        $hashUrl | Should -BeExactly "https://github.com/Astral-Yang/ziplyn/releases/download/v$version/SHA256SUMS-windows.txt"
        $basename = [IO.Path]::GetFileName(([Uri]$url).AbsolutePath)
        $template['hash']['regex'] | Should -Match '\$basename'
        $regex = (Expand-ForwardTemplate $template['hash']['regex'] $version).Replace('$basename', [regex]::Escape($basename))
        $expected = 'b' * 64
        $lines = @(
            ('a' * 64) + "  Ziplyn-$version-x64-setup.exe",
            $expected + "  Ziplyn-$version-windows-x64-portable.zip",
            ('c' * 64) + "  Ziplyn-$version-x64.msi",
            ('d' * 64) + "  Ziplyn-$version-x64.msix"
        ) -join "`n"
        $match = [regex]::Match($lines, $regex)
        $match.Success | Should -BeTrue
        $match.Groups[1].Value | Should -BeExactly $expected
        [regex]::IsMatch((('a' * 64) + "  Ziplyn-$version-x64-setup.exe`n"), $regex) | Should -BeFalse
    }

    It 'accepts a future Ziplyn update through the real update policy' {
        $before = Get-ForwardManifest 'ziplyn'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $template = $before['autoupdate']['architecture']['64bit']
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['url'] $version
        $after['architecture']['64bit']['extract_dir'] = Expand-ForwardTemplate $template['extract_dir'] $version
        $after['architecture']['64bit']['hash'] = 'a' * 64

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 1
        $decision.Assets[0].Architecture | Should -BeExactly '64bit'
        $decision.Assets[0].Url | Should -BeExactly $after['architecture']['64bit']['url']
        $decision.Assets[0].Hash | Should -BeExactly ('a' * 64)
    }

    It 'rejects a future update that switches asset variant, leaves a stale extract directory, or rewrites the hash template' {
        $before = Get-ForwardManifest 'ziplyn'
        $version = '9999.0.0'
        $template = $before['autoupdate']['architecture']['64bit']

        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = "https://github.com/Astral-Yang/ziplyn/releases/download/v$version/Ziplyn-$version-x64-setup.exe"
        $after['architecture']['64bit']['extract_dir'] = Expand-ForwardTemplate $template['extract_dir'] $version
        $after['architecture']['64bit']['hash'] = 'a' * 64
        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeFalse
        $decision.Reason | Should -Match 'url'

        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['url'] $version
        $after['architecture']['64bit']['extract_dir'] = "ziplyn-$version-windows-x64-portable"
        $after['architecture']['64bit']['hash'] = 'a' * 64
        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeFalse
        $decision.Reason | Should -Match 'extract_dir'

        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['url'] $version
        $after['architecture']['64bit']['extract_dir'] = Expand-ForwardTemplate $template['extract_dir'] $version
        $after['architecture']['64bit']['hash'] = 'a' * 64
        $after['autoupdate']['architecture']['64bit']['hash']['regex'] = '(?m)^([a-fA-F0-9]{64})\s+'
        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeFalse
        $decision.Reason | Should -Match 'autoupdate'
    }
}

Describe 'Smooth shell package contracts' {
    It 'ships the official x64 and arm64 single-file executables with matching shims and shortcuts' {
        $manifest = Get-ForwardManifest 'smooth'
        $version = $manifest['version']

        $manifest['homepage'] | Should -BeExactly 'https://github.com/fursonek/smooth'
        $manifest['license'] | Should -BeExactly 'GPL-3.0-only'
        $manifest['checkver']['github'] | Should -BeExactly 'https://github.com/fursonek/smooth'
        $manifest['architecture'].Count | Should -Be 2
        $manifest['architecture']['64bit']['url'] | Should -BeExactly "https://github.com/fursonek/smooth/releases/download/v$version/smooth.exe"
        $manifest['architecture']['64bit']['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        $manifest['architecture']['arm64']['url'] | Should -BeExactly "https://github.com/fursonek/smooth/releases/download/v$version/smooth-arm64.exe"
        $manifest['architecture']['arm64']['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        $manifest['architecture']['64bit']['bin'] | Should -BeExactly 'smooth.exe'
        $armBins = @($manifest['architecture']['arm64']['bin'])
        $armBins.Count | Should -Be 1
        $armBins[0][0] | Should -BeExactly 'smooth-arm64.exe'
        $armBins[0][1] | Should -BeExactly 'smooth'
        $manifest['architecture']['64bit']['shortcuts'][0][0] | Should -BeExactly 'smooth.exe'
        $manifest['architecture']['64bit']['shortcuts'][0][1] | Should -BeExactly 'Smooth'
        $manifest['architecture']['arm64']['shortcuts'][0][0] | Should -BeExactly 'smooth-arm64.exe'
        $manifest['architecture']['arm64']['shortcuts'][0][1] | Should -BeExactly 'Smooth'
        foreach ($scope in @($manifest, $manifest['architecture']['64bit'], $manifest['architecture']['arm64'])) {
            foreach ($field in @('installer', 'uninstaller', 'pre_install', 'post_install', 'persist', 'depends')) {
                $scope.Contains($field) | Should -BeFalse -Because "the single-file executable needs no $field"
            }
        }
    }

    It 'binds each future architecture hash to its own SHA256SUMS.txt line' {
        $manifest = Get-ForwardManifest 'smooth'
        $template = $manifest['autoupdate']
        $hash = $template['hash']
        $version = '9999.0.0'
        $hashUrl = Expand-ForwardTemplate $hash['url'] $version
        $hashUrl | Should -BeExactly "https://github.com/fursonek/smooth/releases/download/v$version/SHA256SUMS.txt"
        $hash['regex'] | Should -Match '\$basename'
        $lines = @(
            ('a' * 64) + '  smooth-arm64.exe',
            ('b' * 64) + '  smooth.exe'
        ) -join "`n"
        foreach ($arch in @('64bit', 'arm64')) {
            $url = Expand-ForwardTemplate $template['architecture'][$arch]['url'] $version
            $basename = [IO.Path]::GetFileName(([Uri]$url).AbsolutePath)
            $regex = (Expand-ForwardTemplate $hash['regex'] $version).Replace('$basename', [regex]::Escape($basename))
            $match = [regex]::Match($lines, $regex)
            $match.Success | Should -BeTrue -Because "the template must find $basename in SHA256SUMS.txt"
            $expected = if ($arch -eq '64bit') { 'b' * 64 } else { 'a' * 64 }
            $match.Groups[1].Value | Should -BeExactly $expected
        }
        $x64Regex = (Expand-ForwardTemplate $hash['regex'] $version).Replace('$basename', [regex]::Escape('smooth.exe'))
        [regex]::IsMatch((('a' * 64) + '  smooth-arm64.exe' + "`n"), $x64Regex) | Should -BeFalse
    }

    It 'accepts a future smooth update for both architectures through the real update policy' {
        $before = Get-ForwardManifest 'smooth'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $template = $before['autoupdate']
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['architecture']['64bit']['url'] $version
        $after['architecture']['64bit']['hash'] = 'd' * 64
        $after['architecture']['arm64']['url'] = Expand-ForwardTemplate $template['architecture']['arm64']['url'] $version
        $after['architecture']['arm64']['hash'] = 'e' * 64

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 2
        $decision.Assets[0].Architecture | Should -BeExactly '64bit'
        $decision.Assets[0].Url | Should -BeExactly $after['architecture']['64bit']['url']
        $decision.Assets[0].Hash | Should -BeExactly ('d' * 64)
        $decision.Assets[1].Architecture | Should -BeExactly 'arm64'
        $decision.Assets[1].Url | Should -BeExactly $after['architecture']['arm64']['url']
        $decision.Assets[1].Hash | Should -BeExactly ('e' * 64)
    }

    It 'rejects a future update that swaps the x64 and arm64 executables' {
        $before = Get-ForwardManifest 'smooth'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $template = $before['autoupdate']
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['architecture']['arm64']['url'] $version
        $after['architecture']['64bit']['hash'] = 'd' * 64
        $after['architecture']['arm64']['url'] = Expand-ForwardTemplate $template['architecture']['64bit']['url'] $version
        $after['architecture']['arm64']['hash'] = 'e' * 64

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeFalse
        $decision.Reason | Should -Match 'url'
    }
}

Describe 'icloudpd shell package contracts' {
    It 'ships upstream icloudpd as a standalone x64 CLI with a stable shim name' {
        $manifest = Get-ForwardManifest 'icloudpd'
        $version = $manifest['version']
        $manifest['homepage'] | Should -BeExactly 'https://github.com/icloud-photos-downloader/icloud_photos_downloader'
        $manifest['license'] | Should -BeExactly 'MIT'
        $manifest['checkver'] | Should -BeExactly 'github'
        $manifest['architecture'].Count | Should -Be 1
        $manifest['architecture'].Contains('64bit') | Should -BeTrue
        $asset = $manifest['architecture']['64bit']
        $asset['url'] | Should -BeExactly "https://github.com/icloud-photos-downloader/icloud_photos_downloader/releases/download/v$version/icloudpd-$version-windows-amd64.exe"
        $asset['hash'] | Should -Match '^[a-fA-F0-9]{64}$'
        @($manifest['bin']).Count | Should -Be 1
        $manifest['bin'][0][0] | Should -BeExactly "icloudpd-$version-windows-amd64.exe"
        $manifest['bin'][0][1] | Should -BeExactly 'icloudpd'
        $manifest['notes'] | Should -Match '--ignore-indexing-state'
        foreach ($field in @('depends', 'installer', 'pre_install', 'post_install')) {
            $manifest.Contains($field) | Should -BeFalse
        }
    }

    It 'keeps the icloudpd download on official versioned Windows executables' {
        $manifest = Get-ForwardManifest 'icloudpd'
        $template = $manifest['autoupdate']['architecture']['64bit']
        $futureVersion = '9999.0.0'
        $futureUrl = Expand-ForwardTemplate $template['url'] $futureVersion
        $futureUrl | Should -BeExactly "https://github.com/icloud-photos-downloader/icloud_photos_downloader/releases/download/v$futureVersion/icloudpd-$futureVersion-windows-amd64.exe"
        $template['hash']['mode'] | Should -BeExactly 'download'
        $binTemplate = $manifest['autoupdate']['bin']
        (Expand-ForwardTemplate $binTemplate[0][0] $futureVersion) | Should -BeExactly "icloudpd-$futureVersion-windows-amd64.exe"
        $binTemplate[0][1] | Should -BeExactly 'icloudpd'
    }

    It 'accepts a future icloudpd update through the real update policy' {
        $before = Get-ForwardManifest 'icloudpd'
        $after = $before | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $version = '9999.0.0'
        $template = $before['autoupdate']
        $after['version'] = $version
        $after['architecture']['64bit']['url'] = Expand-ForwardTemplate $template['architecture']['64bit']['url'] $version
        $after['architecture']['64bit']['hash'] = 'a' * 64
        $target = Expand-ForwardTemplate $template['bin'][0][0] $version
        $after['bin'] = ,@($target, 'icloudpd')

        $decision = Get-ManifestUpdateDecision -Before $before -After $after -ScoopHome $core
        $decision.Allowed | Should -BeTrue -Because $decision.Reason
        $decision.Assets.Count | Should -Be 1
        $decision.Assets[0].Url | Should -BeExactly $after['architecture']['64bit']['url']
    }
}

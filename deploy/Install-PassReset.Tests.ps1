# Pester tests for Install-PassReset.ps1.
# Run: pwsh -NoProfile -Command "Invoke-Pester -Path deploy/Install-PassReset.Tests.ps1 -Output Detailed"
#
# These tests exercise the installer in "dry-run" / function-extraction mode. We
# dot-source the installer to load its functions without executing its top-level
# install flow. The installer's top-level script block checks for the
# $PASSRESET_TEST_MODE env var and short-circuits when set.

BeforeAll {
    $env:PASSRESET_TEST_MODE = '1'
    . "$PSScriptRoot/Install-PassReset.ps1"
}

AfterAll {
    Remove-Item Env:PASSRESET_TEST_MODE -ErrorAction SilentlyContinue
}

Describe 'Install-PassReset: -HostingMode param' {
    It 'accepts IIS' {
        { Test-HostingModeValue -HostingMode 'IIS' } | Should -Not -Throw
    }
    It 'accepts Service' {
        { Test-HostingModeValue -HostingMode 'Service' } | Should -Not -Throw
    }
    It 'accepts Console' {
        { Test-HostingModeValue -HostingMode 'Console' } | Should -Not -Throw
    }
    It 'rejects unknown values' {
        { Test-HostingModeValue -HostingMode 'Nonsense' } | Should -Throw
    }
}

Describe 'Install-PassReset: Test-ServiceModePreflight' {
    It 'returns $false when cert thumbprint is empty' {
        Test-ServiceModePreflight -CertThumbprint '' -Port 443 -ServiceAccount 'NT SERVICE\PassReset' |
            Should -BeFalse
    }
    It 'returns $false when Port is already bound' {
        # Bind a TCP listener on a free high port, then assert preflight fails.
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try {
            $port = ($listener.LocalEndpoint).Port
            Test-ServiceModePreflight -CertThumbprint 'ABCDEF' -Port $port -ServiceAccount 'NT SERVICE\PassReset' |
                Should -BeFalse
        } finally {
            $listener.Stop()
        }
    }
}

Describe 'Get-SchemaKeyManifest: handles scalar/nullable leaves under StrictMode (regression)' {
    BeforeAll {
        $script:RealSchema = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/PassReset.Web/appsettings.schema.json'
    }
    It 'builds a manifest from the real schema without throwing' {
        $schema = Get-Content $script:RealSchema -Raw | ConvertFrom-Json
        { Get-SchemaKeyManifest -Schema $schema } | Should -Not -Throw
    }
    It 'emits leaf entries for nullable ["string","null"] properties (e.g. LocalPolicy.BannedWordsPath)' {
        $schema   = Get-Content $script:RealSchema -Raw | ConvertFrom-Json
        $manifest = Get-SchemaKeyManifest -Schema $schema
        $paths    = @($manifest | ForEach-Object { $_.Path })
        $paths | Should -Contain 'PasswordChangeOptions:LocalPolicy:BannedWordsPath'
        $paths | Should -Contain 'AdminSettings:LoopbackPort'
    }
}

Describe 'Get-SchemaKeyManifest: tolerates nodes without an explicit type (StrictMode)' {
    It 'does not throw on a property node that omits type (e.g. $ref/enum-only)' {
        # A schema where a property has no "type" (valid JSON Schema: enum-only).
        $schema = '{ "type":"object", "properties": { "Mode": { "enum": ["A","B"], "default": "A" } } }' | ConvertFrom-Json
        { Get-SchemaKeyManifest -Schema $schema } | Should -Not -Throw
        $m = Get-SchemaKeyManifest -Schema $schema
        @($m | ForEach-Object { $_.Path }) | Should -Contain 'Mode'
    }
}

Describe 'Sync-AppSettingsAgainstSchema: core invariants (regression guard)' {
    BeforeAll {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        $script:RealSchema = Join-Path $repoRoot 'src/PassReset.Web/appsettings.schema.json'
    }
    BeforeEach {
        $script:cfg = Join-Path ([IO.Path]::GetTempPath()) "sync-$(New-Guid).json"
    }
    AfterEach {
        Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'sync-*' -ErrorAction SilentlyContinue |
            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'adds a missing key from its schema default (Merge mode)' {
        '{ "PasswordChangeOptions": { "UseAutomaticContext": true } }' | Set-Content $script:cfg -Encoding UTF8
        Sync-AppSettingsAgainstSchema -SchemaPath $script:RealSchema -ConfigPath $script:cfg -Mode 'Merge'
        $after = Get-Content $script:cfg -Raw | ConvertFrom-Json
        $after.PasswordChangeOptions.PortalLockoutThreshold | Should -Be 3
    }

    It 'never overwrites an existing non-default value (Merge mode)' {
        '{ "PasswordChangeOptions": { "UseAutomaticContext": true, "PortalLockoutThreshold": 99 } }' |
            Set-Content $script:cfg -Encoding UTF8
        Sync-AppSettingsAgainstSchema -SchemaPath $script:RealSchema -ConfigPath $script:cfg -Mode 'Merge'
        $after = Get-Content $script:cfg -Raw | ConvertFrom-Json
        $after.PasswordChangeOptions.PortalLockoutThreshold | Should -Be 99
    }
}

Describe 'Sync-AppSettingsAgainstSchema: adds keys when an entire parent section is missing (#24)' {
    BeforeAll { $script:RealSchema = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/PassReset.Web/appsettings.schema.json' }
    BeforeEach { $script:cfg = Join-Path ([IO.Path]::GetTempPath()) "mp-$(New-Guid).json" }
    AfterEach  { Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'mp-*' -EA SilentlyContinue | Remove-Item -Force -EA SilentlyContinue }

    It 'adds an entire missing section (e.g. AdminSettings) from schema defaults' {
        # Live config lacks AdminSettings entirely (simulates upgrade from older release).
        '{ "PasswordChangeOptions": { "UseAutomaticContext": true } }' | Set-Content $script:cfg -Encoding UTF8
        Sync-AppSettingsAgainstSchema -SchemaPath $script:RealSchema -ConfigPath $script:cfg -Mode 'Merge'
        $after = Get-Content $script:cfg -Raw | ConvertFrom-Json
        $after.AdminSettings.LoopbackPort | Should -Be 5010
        $after.AdminSettings.Enabled      | Should -Be $false
    }
    It 'still adds keys whose parent already exists (no regression)' {
        '{ "PasswordChangeOptions": { "UseAutomaticContext": true } }' | Set-Content $script:cfg -Encoding UTF8
        Sync-AppSettingsAgainstSchema -SchemaPath $script:RealSchema -ConfigPath $script:cfg -Mode 'Merge'
        $after = Get-Content $script:cfg -Raw | ConvertFrom-Json
        $after.PasswordChangeOptions.PortalLockoutThreshold | Should -Be 3
    }
}

Describe 'Remove-LiveValueAtPath: StrictMode-safe on empty/absent nodes (#24/#26)' {
    It 'returns false (no throw) when the leaf is absent under an empty parent object' {
        $live = [PSCustomObject]@{ Section = [PSCustomObject]@{} }  # empty parent
        { Remove-LiveValueAtPath -Config $live -Path 'Section:Missing' } | Should -Not -Throw
        Remove-LiveValueAtPath -Config $live -Path 'Section:Missing' | Should -Be $false
    }
    It 'removes an existing leaf and returns true' {
        $live = [PSCustomObject]@{ Section = [PSCustomObject]@{ Old = 'x' } }
        Remove-LiveValueAtPath -Config $live -Path 'Section:Old' | Should -Be $true
        $null -ne $live.Section.PSObject.Properties['Old'] | Should -Be $false
    }
}

Describe 'Sync-AppSettingsAgainstSchema: Diff (dry-run) + removal counter' {
    BeforeAll { $script:RealSchema = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/PassReset.Web/appsettings.schema.json' }
    BeforeEach { $script:cfg = Join-Path ([IO.Path]::GetTempPath()) "diff-$(New-Guid).json" }
    AfterEach  { Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'diff-*' -EA SilentlyContinue | Remove-Item -Force -EA SilentlyContinue }

    It 'Diff mode does NOT write the file' {
        '{ "PasswordChangeOptions": { "UseAutomaticContext": true } }' | Set-Content $script:cfg -Encoding UTF8
        $before = Get-Content $script:cfg -Raw
        Sync-AppSettingsAgainstSchema -SchemaPath $script:RealSchema -ConfigPath $script:cfg -Mode 'Diff'
        (Get-Content $script:cfg -Raw) | Should -BeExactly $before
    }

    It 'Diff mode emits a would-add line for each missing key' {
        '{ "PasswordChangeOptions": { "UseAutomaticContext": true } }' | Set-Content $script:cfg -Encoding UTF8
        $out = Sync-AppSettingsAgainstSchema -SchemaPath $script:RealSchema -ConfigPath $script:cfg -Mode 'Diff' 6>&1 | Out-String
        $out | Should -Match 'would add .*PortalLockoutThreshold'
    }
}

Describe 'Sync-AppSettingsAgainstSchema: per-file backup + sync log' {
    BeforeAll { $script:RealSchema = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/PassReset.Web/appsettings.schema.json' }
    BeforeEach {
        $script:dir = Join-Path ([IO.Path]::GetTempPath()) "bk-$(New-Guid)"
        New-Item -ItemType Directory -Path $script:dir | Out-Null
        $script:cfg = Join-Path $script:dir 'appsettings.Production.json'
        '{ "PasswordChangeOptions": { "UseAutomaticContext": true } }' | Set-Content $script:cfg -Encoding UTF8
    }
    AfterEach { Remove-Item $script:dir -Recurse -Force -EA SilentlyContinue }

    It 'creates a timestamped .bak before writing (Merge mode mutates)' {
        Sync-AppSettingsAgainstSchema -SchemaPath $script:RealSchema -ConfigPath $script:cfg -Mode 'Merge'
        @(Get-ChildItem $script:dir -Filter 'appsettings.Production.json_*.bak').Count | Should -BeGreaterThan 0
    }
    It 'does NOT create a backup in Diff mode (no write)' {
        Sync-AppSettingsAgainstSchema -SchemaPath $script:RealSchema -ConfigPath $script:cfg -Mode 'Diff'
        @(Get-ChildItem $script:dir -Filter '*.bak').Count | Should -Be 0
    }
    It 'writes a durable sync log listing additions' {
        Sync-AppSettingsAgainstSchema -SchemaPath $script:RealSchema -ConfigPath $script:cfg -Mode 'Merge'
        $log = Get-ChildItem $script:dir -Filter 'appsettings.Production_sync-*.log' | Select-Object -First 1
        $log | Should -Not -BeNullOrEmpty
        (Get-Content $log.FullName -Raw) | Should -Match 'PortalLockoutThreshold'
    }
}

Describe 'Resolve-InstallPlan (#125)' {
    BeforeAll {
        # Installer defaults, as the param block declares them.
        function New-PlanInput([hashtable] $Override = @{}) {
            $p = @{
                HostingMode = 'IIS'; Force = $false; Reconfigure = $false; ConfigSync = ''
                HttpPort = 80; CertThumbprint = ''; PfxPath = ''; AllowSelfSignedCertificate = $true
            }
            foreach ($k in $Override.Keys) { $p[$k] = $Override[$k] }
            $p
        }
        # A fresh, interactive machine: nothing installed, nothing on port 80.
        function New-PlanState([hashtable] $Override = @{}) {
            $s = @{
                DefaultSiteExists = $false; SiteExists = $false; PoolExists = $false
                LiveConfigExists = $false; CurrentVersion = 'unknown'; IncomingVersion = '2.1.0'
                InputRedirected = $false; Port80ConflictSites = @(); AlternateHttpPort = $null
            }
            foreach ($k in $Override.Keys) { $s[$k] = $Override[$k] }
            $s
        }
        function Get-Plan([hashtable] $Parameters = @{}, [hashtable] $State = @{}) {
            Resolve-InstallPlan -Parameters (New-PlanInput $Parameters) -State (New-PlanState $State)
        }
        $script:Upgrade = @{ SiteExists = $true; PoolExists = $true; LiveConfigExists = $true; CurrentVersion = '2.0.0'; IncomingVersion = '2.1.0' }
    }

    Context 'hosting mode' {
        It 'takes an explicit -HostingMode' {
            (Get-Plan @{ HostingMode = 'Service' }).HostingMode | Should -Be 'Service'
        }
        It 'leaves the mode to the operator, defaulting to IIS, when a PassReset site exists' {
            $plan = Get-Plan @{ HostingMode = '' } @{ DefaultSiteExists = $true }
            $plan.HostingMode        | Should -BeNullOrEmpty
            $plan.HostingModeDefault | Should -Be 'IIS'
        }
        It 'offers no default on a machine without a PassReset site' {
            $plan = Get-Plan @{ HostingMode = '' }
            $plan.HostingMode        | Should -BeNullOrEmpty
            $plan.HostingModeDefault | Should -BeNullOrEmpty
        }
    }

    Context 'fresh install vs upgrade' {
        It 'fresh install: no backup, files mirrored, no confirmation' {
            $plan = Get-Plan
            $plan.InstallKind        | Should -Be 'Fresh'
            $plan.ExistingSite       | Should -BeFalse
            $plan.Backup             | Should -BeFalse
            $plan.MirrorFiles        | Should -BeTrue
            $plan.ConfirmUpgrade     | Should -BeFalse
            $plan.ValidateLiveConfig | Should -BeFalse
            $plan.IsReconfigure      | Should -BeFalse
            $plan.IsDowngrade        | Should -BeFalse
        }
        It 'newer incoming version over an existing site is an upgrade that asks first' {
            $plan = Get-Plan @{} $script:Upgrade
            $plan.InstallKind        | Should -Be 'Upgrade'
            $plan.ExistingSite       | Should -BeTrue
            $plan.ExistingPool       | Should -BeTrue
            $plan.Backup             | Should -BeTrue
            $plan.MirrorFiles        | Should -BeTrue
            $plan.ConfirmUpgrade     | Should -BeTrue
            $plan.ValidateLiveConfig | Should -BeTrue
        }
        It '-Force skips the upgrade confirmation' {
            (Get-Plan @{ Force = $true } $script:Upgrade).ConfirmUpgrade | Should -BeFalse
        }
        It 'same version is a reconfigure: no file mirror' {
            $plan = Get-Plan @{} @{ SiteExists = $true; CurrentVersion = '2.1.0'; IncomingVersion = '2.1.0' }
            $plan.InstallKind   | Should -Be 'Reconfigure'
            $plan.IsReconfigure | Should -BeTrue
            $plan.MirrorFiles   | Should -BeFalse
        }
        It '-Reconfigure forces reconfigure over a different version' {
            $plan = Get-Plan @{ Reconfigure = $true } $script:Upgrade
            $plan.InstallKind   | Should -Be 'Reconfigure'
            $plan.MirrorFiles   | Should -BeFalse
        }
        It '-Reconfigure is ignored on a fresh install' {
            $plan = Get-Plan @{ Reconfigure = $true }
            $plan.IsReconfigure | Should -BeFalse
            $plan.MirrorFiles   | Should -BeTrue
        }
        It 'older incoming version is a downgrade' {
            $plan = Get-Plan @{} @{ SiteExists = $true; CurrentVersion = '2.2.0'; IncomingVersion = '2.1.0' }
            $plan.InstallKind   | Should -Be 'Downgrade'
            $plan.IsDowngrade   | Should -BeTrue
            $plan.IsReconfigure | Should -BeFalse
        }
        It '-Reconfigure plus a downgrade keeps both flags (downgrade wins the label)' {
            $plan = Get-Plan @{ Reconfigure = $true } @{ SiteExists = $true; CurrentVersion = '2.2.0'; IncomingVersion = '2.1.0' }
            $plan.InstallKind   | Should -Be 'Downgrade'
            $plan.IsDowngrade   | Should -BeTrue
            $plan.IsReconfigure | Should -BeTrue
        }
        It 'an unreadable installed version is an upgrade' {
            (Get-Plan @{} @{ SiteExists = $true; CurrentVersion = 'unknown' }).InstallKind | Should -Be 'Upgrade'
        }
        It 'does not validate the live config when the site exists but the file does not' {
            (Get-Plan @{} @{ SiteExists = $true; LiveConfigExists = $false }).ValidateLiveConfig | Should -BeFalse
        }
    }

    Context 'config sync mode (STAB-010/011, #24)' {
        It 'returns Merge under -Force, even on a fresh install' {
            (Get-Plan @{ Force = $true }).ConfigSyncMode | Should -Be 'Merge'
        }
        It 'returns None on a fresh install' {
            (Get-Plan @{} @{ InputRedirected = $true }).ConfigSyncMode | Should -Be 'None'
            (Get-Plan).ConfigSyncMode | Should -Be 'None'
        }
        It 'honors an explicit -ConfigSync value' {
            (Get-Plan @{ ConfigSync = 'Diff' } $script:Upgrade).ConfigSyncMode | Should -Be 'Diff'
        }
        It 'returns Merge on an unattended upgrade (input redirected)' {
            (Get-Plan @{} ($script:Upgrade + @{ InputRedirected = $true })).ConfigSyncMode | Should -Be 'Merge'
        }
        It 'leaves an interactive upgrade to the operator' {
            (Get-Plan @{} $script:Upgrade).ConfigSyncMode | Should -Be 'Prompt'
        }
        It 'treats a live config without an IIS site as an upgrade (Service/Console)' {
            $plan = Get-Plan @{ HostingMode = 'Service' } @{ LiveConfigExists = $true; InputRedirected = $true }
            $plan.ConfigSyncMode | Should -Be 'Merge'
            $plan.InstallKind    | Should -Be 'Fresh'
        }
    }

    Context 'HTTP port (STAB-001)' {
        It 'uses -HttpPort when positive and skips the port-80 check for other ports' {
            $plan = Get-Plan @{ HttpPort = 8081 }
            $plan.HttpPort         | Should -Be 8081
            $plan.HttpPortConflict | Should -Be 'NotChecked'
        }
        It 'falls back to port 80 for the site when -HttpPort 0' {
            (Get-Plan @{ HttpPort = 0 }).HttpPort | Should -Be 80
        }
        It 'port 80 free on a fresh install' {
            (Get-Plan).HttpPortConflict | Should -Be 'Free'
        }
        It 'asks the operator when port 80 is taken by other sites' {
            $plan = Get-Plan @{} @{ Port80ConflictSites = @('Default Web Site', 'Legacy', 'Default Web Site'); AlternateHttpPort = 8080 }
            $plan.HttpPortConflict    | Should -Be 'Prompt'
            $plan.Port80ConflictSites | Should -Be @('Default Web Site', 'Legacy')
            $plan.AlternateHttpPort   | Should -Be 8080
        }
        It '-Force never stops a foreign site: uses the alternate port' {
            $plan = Get-Plan @{ Force = $true } @{ Port80ConflictSites = @('Default Web Site'); AlternateHttpPort = 8081 }
            $plan.HttpPortConflict  | Should -Be 'UseAlternate'
            $plan.AlternateHttpPort | Should -Be 8081
        }
        It 'does not check port 80 on upgrade (the existing binding is kept)' {
            (Get-Plan @{} ($script:Upgrade + @{ Port80ConflictSites = @('Default Web Site') })).HttpPortConflict | Should -Be 'NotChecked'
        }
    }

    Context 'certificate and bindings' {
        It 'IIS + thumbprint: HTTPS, keep the HTTP redirect binding' {
            $plan = Get-Plan @{ CertThumbprint = 'ABC123' }
            $plan.Certificate | Should -Be 'Thumbprint'
            $plan.UseHttps    | Should -BeTrue
            $plan.HttpBinding | Should -Be 'Ensure'
        }
        It 'IIS + thumbprint + -HttpPort 0: HTTPS only, remove HTTP bindings' {
            (Get-Plan @{ CertThumbprint = 'ABC123'; HttpPort = 0 }).HttpBinding | Should -Be 'Remove'
        }
        It 'IIS without a cert: self-signed by default' {
            $plan = Get-Plan
            $plan.Certificate | Should -Be 'SelfSigned'
            $plan.UseHttps    | Should -BeTrue
        }
        It 'IIS without a cert and self-signed disabled: no HTTPS, HTTP bindings untouched' {
            $plan = Get-Plan @{ AllowSelfSignedCertificate = $false; HttpPort = 0 }
            $plan.Certificate | Should -Be 'None'
            $plan.UseHttps    | Should -BeFalse
            $plan.HttpBinding | Should -Be 'None'
        }
        It 'IIS with only -PfxPath: no HTTPS binding (PFX is Service-mode only)' {
            $plan = Get-Plan @{ PfxPath = 'C:\cert.pfx' }
            $plan.Certificate | Should -Be 'None'
            $plan.UseHttps    | Should -BeFalse
        }
        It 'Service with both -CertThumbprint and -PfxPath is an error' {
            (Get-Plan @{ HostingMode = 'Service'; CertThumbprint = 'ABC'; PfxPath = 'C:\c.pfx' }).CertificateError |
                Should -Be 'Specify either -CertThumbprint or -PfxPath, not both.'
        }
        It 'Service without a cert and self-signed disabled is an error' {
            (Get-Plan @{ HostingMode = 'Service'; AllowSelfSignedCertificate = $false }).CertificateError |
                Should -Be 'Service mode requires -CertThumbprint or -PfxPath (self-signed fallback disabled by -AllowSelfSignedCertificate:$false).'
        }
        It 'Service without a cert: self-signed' {
            $plan = Get-Plan @{ HostingMode = 'Service' }
            $plan.Certificate      | Should -Be 'SelfSigned'
            $plan.CertificateError | Should -BeNullOrEmpty
            $plan.UseHttps         | Should -BeTrue
        }
        It 'Service with -PfxPath: PFX, no thumbprint-based HTTPS' {
            $plan = Get-Plan @{ HostingMode = 'Service'; PfxPath = 'C:\c.pfx' }
            $plan.Certificate | Should -Be 'Pfx'
            $plan.UseHttps    | Should -BeFalse
        }
        It 'Console never generates a certificate' {
            (Get-Plan @{ HostingMode = 'Console' }).Certificate | Should -Be 'None'
            (Get-Plan @{ HostingMode = 'Console'; CertThumbprint = 'ABC' }).UseHttps | Should -BeTrue
        }
    }

    It 'resolves with only DefaultSiteExists known (the early, pre-detection call)' {
        $plan = Resolve-InstallPlan -Parameters (New-PlanInput @{ HostingMode = 'Service' }) -State @{}
        $plan.HostingMode | Should -Be 'Service'
        $plan.Certificate | Should -Be 'SelfSigned'
        $plan.InstallKind | Should -Be 'Fresh'
    }

    It 'is pure: never prompts and returns the same plan for the same input' {
        Mock Read-Host { throw 'must not prompt' }
        $a = Get-Plan @{} $script:Upgrade
        $b = Get-Plan @{} $script:Upgrade
        ($a | ConvertTo-Json -Compress) | Should -Be ($b | ConvertTo-Json -Compress)
        Should -Invoke Read-Host -Times 0 -Exactly
    }
}

Describe 'Get-InstallMachineState: detection without IIS' {
    BeforeEach {
        $script:IISAvailable = $false
        $script:dir = Join-Path ([IO.Path]::GetTempPath()) "ims-$(New-Guid)"
        New-Item -ItemType Directory -Path $script:dir | Out-Null
    }
    AfterEach { Remove-Item $script:dir -Recurse -Force -EA SilentlyContinue }

    It 'reports a live config, no site/pool, unknown versions, and skips the port scan' {
        '{}' | Set-Content (Join-Path $script:dir 'appsettings.Production.json')
        $state = Get-InstallMachineState -SiteName 'PassReset' -AppPoolName 'PassResetPool' `
            -PhysicalPath $script:dir -WebExe (Join-Path $script:dir 'missing.exe') -HostingMode 'IIS'
        $state.SiteExists          | Should -BeFalse
        $state.PoolExists          | Should -BeFalse
        $state.LiveConfigExists    | Should -BeTrue
        $state.CurrentVersion      | Should -Be 'unknown'
        $state.IncomingVersion     | Should -BeNullOrEmpty
        @($state.Port80ConflictSites).Count | Should -Be 0
        $state.AlternateHttpPort   | Should -BeNullOrEmpty
    }
}

Describe 'Read-ConfigSyncChoice: operator answer when the plan says Prompt' {
    It 'maps <Reply> to <Mode>' -TestCases @(
        @{ Reply = 'r'; Mode = 'Review' }
        @{ Reply = 'D'; Mode = 'Diff' }
        @{ Reply = 's'; Mode = 'None' }
        @{ Reply = 'm'; Mode = 'Merge' }
        @{ Reply = '';  Mode = 'Merge' }
    ) {
        Mock Read-Host { $Reply }
        Read-ConfigSyncChoice | Should -Be $Mode
    }
}

Describe 'Service/Console upgrade path syncs config (behavioral) [#24]' {
    BeforeAll { $script:RealSchema = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/PassReset.Web/appsettings.schema.json' }
    BeforeEach {
        $script:dir = Join-Path ([IO.Path]::GetTempPath()) "svc-$(New-Guid)"
        New-Item -ItemType Directory -Path $script:dir | Out-Null
        $script:cfg = Join-Path $script:dir 'appsettings.Production.json'
        # Simulate an existing (upgrade) Service-mode config missing a key.
        '{ "PasswordChangeOptions": { "UseAutomaticContext": true } }' | Set-Content $script:cfg -Encoding UTF8
    }
    AfterEach { Remove-Item $script:dir -Recurse -Force -EA SilentlyContinue }

    It 'a Service-mode unattended upgrade resolves to Merge and adds defaults' {
        # Service/Console have no IIS site; presence of live config => upgrade.
        $plan = Resolve-InstallPlan `
            -Parameters @{ HostingMode = 'Service'; Force = $false; ConfigSync = ''; HttpPort = 80 } `
            -State @{ SiteExists = $false; LiveConfigExists = (Test-Path $script:cfg); InputRedirected = $true }
        $mode = $plan.ConfigSyncMode
        $mode | Should -Be 'Merge'
        Sync-AppSettingsAgainstSchema -SchemaPath $script:RealSchema -ConfigPath $script:cfg -Mode $mode
        $after = Get-Content $script:cfg -Raw | ConvertFrom-Json
        $after.PasswordChangeOptions.PortalLockoutThreshold | Should -Be 3
        $after.PasswordChangeOptions.UseAutomaticContext     | Should -Be $true  # preserved
    }
}

Describe 'Diff mode produces human-readable output (STAB-011)' {
    BeforeAll { $script:RealSchema = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/PassReset.Web/appsettings.schema.json' }
    BeforeEach {
        $script:cfg = Join-Path ([IO.Path]::GetTempPath()) "hr-$(New-Guid).json"
        '{ "PasswordChangeOptions": { "UseAutomaticContext": true } }' | Set-Content $script:cfg -Encoding UTF8
    }
    AfterEach { Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'hr-*' -EA SilentlyContinue | Remove-Item -Force -EA SilentlyContinue }

    It 'output lists each addition with its default value and a no-write notice' {
        $out = Sync-AppSettingsAgainstSchema -SchemaPath $script:RealSchema -ConfigPath $script:cfg -Mode 'Diff' 6>&1 | Out-String
        $out | Should -Match 'would add .*PortalLockoutThreshold = 3'
        $out | Should -Match 'No file written'
    }
}

Describe 'Help: -ConfigSync is documented (STAB-011)' {
    BeforeAll {
        $script:help = Get-Help (Join-Path $PSScriptRoot 'Install-PassReset.ps1') -Full
    }
    It 'documents the ConfigSync parameter' {
        $p = $script:help.parameters.parameter | Where-Object { $_.name -eq 'ConfigSync' }
        $p | Should -Not -BeNullOrEmpty
        $text = ($p.description.Text -join ' ')
        foreach ($mode in 'Merge','Review','None','Diff') { $text | Should -Match $mode }
    }
    It 'DESCRIPTION mentions the config sync step' {
        ($script:help.description.Text -join ' ') | Should -Match '(?i)config'
    }
    It 'accepts -ConfigSync Diff at the param binding (ValidateSet includes Diff)' {
        $env:PASSRESET_TEST_MODE = '1'
        { . (Join-Path $PSScriptRoot 'Install-PassReset.ps1') -ConfigSync Diff } | Should -Not -Throw
    }
}

Describe 'Install-PassReset: Test-HttpsBinding' {
    It 'reports OK when an HTTPS binding exists on the target port' {
        $bindings = @(
            [pscustomobject]@{ protocol = 'https'; bindingInformation = '*:443:' }
        )
        $result = Test-HttpsBinding -Bindings $bindings -HttpsPort 443
        $result.HasHttps | Should -BeTrue
    }
    It 'reports missing when no HTTPS binding exists on the target port' {
        $bindings = @(
            [pscustomobject]@{ protocol = 'http'; bindingInformation = '*:80:' }
        )
        $result = Test-HttpsBinding -Bindings $bindings -HttpsPort 443
        $result.HasHttps | Should -BeFalse
    }
    It 'reports missing when HTTPS exists only on a different port' {
        $bindings = @(
            [pscustomobject]@{ protocol = 'https'; bindingInformation = '*:8443:' }
        )
        $result = Test-HttpsBinding -Bindings $bindings -HttpsPort 443
        $result.HasHttps | Should -BeFalse
    }
}

Describe 'Invoke-PostDeployVerification (STAB-018/019/024, #126)' {
    BeforeAll {
        $script:HealthyBody  = '{"status":"healthy","checks":{"ad":{"status":"healthy"}}}'
        $script:DegradedBody = '{"status":"degraded","checks":{}}'
        function New-FakeResponse([int] $StatusCode, [string] $Content = '') {
            [pscustomobject]@{ StatusCode = $StatusCode; Content = $Content }
        }
    }
    BeforeEach {
        # The verifier waits before every attempt; keep the suite fast.
        Mock Start-Sleep { }
        $script:Calls = [System.Collections.Generic.List[object]]::new()
    }

    It 'healthy: succeeds on the first attempt when every endpoint answers 200 and status is healthy' {
        $invoker = { param($Uri, $RequestArgs) $script:Calls.Add($Uri); New-FakeResponse 200 $script:HealthyBody }
        $r = Invoke-PostDeployVerification -BaseUrl 'http://host01:80' -AdditionalPaths '/api/password' -HttpInvoker $invoker
        $r.Ok         | Should -BeTrue
        $r.Attempts   | Should -Be 1
        $r.LastHealth.Content | Should -Be $script:HealthyBody
        $script:Calls | Should -Be @('http://host01:80/api/health', 'http://host01:80/api/password')
    }

    It 'waits 2 seconds before each attempt' {
        $invoker = { param($Uri, $RequestArgs) New-FakeResponse 200 $script:HealthyBody }
        Invoke-PostDeployVerification -BaseUrl 'http://host01:80' -HttpInvoker $invoker | Out-Null
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 2 }
    }

    It 'unhealthy status code: fails after MaxAttempts when /api/health keeps answering 503' {
        $invoker = { param($Uri, $RequestArgs) $script:Calls.Add($Uri); New-FakeResponse 503 $script:HealthyBody }
        $r = Invoke-PostDeployVerification -BaseUrl 'http://host01:80' -MaxAttempts 3 -HttpInvoker $invoker
        $r.Ok       | Should -BeFalse
        $r.Attempts | Should -Be 3
        $script:Calls.Count | Should -Be 3
    }

    It 'unhealthy status code on an additional endpoint fails the attempt' {
        $invoker = {
            param($Uri, $RequestArgs)
            if ($Uri -like '*/api/password') { New-FakeResponse 500 } else { New-FakeResponse 200 $script:HealthyBody }
        }
        $r = Invoke-PostDeployVerification -BaseUrl 'http://host01:80' -AdditionalPaths '/api/password' -MaxAttempts 2 -HttpInvoker $invoker
        $r.Ok | Should -BeFalse
    }

    It 'unhealthy aggregate: a 200 with status degraded is not success' {
        $invoker = { param($Uri, $RequestArgs) New-FakeResponse 200 $script:DegradedBody }
        $r = Invoke-PostDeployVerification -BaseUrl 'http://host01:80' -MaxAttempts 2 -HttpInvoker $invoker
        $r.Ok | Should -BeFalse
        $r.LastHealth.Content | Should -Be $script:DegradedBody
    }

    It 'timeout/retry: warns per failed attempt and succeeds once the app answers' {
        $invoker = {
            param($Uri, $RequestArgs)
            $script:Calls.Add($Uri)
            if ($script:Calls.Count -le 2) { throw 'The request was canceled due to the configured HttpClient.Timeout of 5 seconds elapsing.' }
            New-FakeResponse 200 $script:HealthyBody
        }
        $r = Invoke-PostDeployVerification -BaseUrl 'http://host01:80' -HttpInvoker $invoker -WarningVariable w 3>$null
        $r.Ok       | Should -BeTrue
        $r.Attempts | Should -Be 3
        @($w).Count | Should -Be 2
        "$($w[0])"  | Should -Match '^Attempt 1/10: The request was canceled'
        "$($w[1])"  | Should -Match '^Attempt 2/10: '
    }

    It 'unreachable host: fails after MaxAttempts with no response and one warning per attempt' {
        $invoker = { param($Uri, $RequestArgs) throw 'No such host is known. (nohost:443)' }
        $r = Invoke-PostDeployVerification -BaseUrl 'https://nohost:443' -MaxAttempts 4 -HttpInvoker $invoker -WarningVariable w 3>$null
        $r.Ok         | Should -BeFalse
        $r.Attempts   | Should -Be 4
        $r.LastHealth | Should -BeNullOrEmpty
        @($w).Count   | Should -Be 4
        "$($w[3])"    | Should -Be 'Attempt 4/4: No such host is known. (nohost:443)'
    }

    # STAB-028: the probe is a health check, not a cert-trust test.
    It 'skips certificate validation for an https base URL' {
        $seen = [System.Collections.Generic.List[hashtable]]::new()
        $invoker = { param($Uri, $RequestArgs) $seen.Add($RequestArgs); New-FakeResponse 200 $script:HealthyBody }
        Invoke-PostDeployVerification -BaseUrl 'https://host01:443' -HttpInvoker $invoker | Out-Null
        $seen[0].SkipCertificateCheck | Should -BeTrue
        $seen[0].TimeoutSec           | Should -Be 5
        $seen[0].UseBasicParsing      | Should -BeTrue
        $seen[0].ErrorAction          | Should -Be 'Stop'
    }

    It 'keeps certificate validation flags off for an http base URL' {
        $seen = [System.Collections.Generic.List[hashtable]]::new()
        $invoker = { param($Uri, $RequestArgs) $seen.Add($RequestArgs); New-FakeResponse 200 $script:HealthyBody }
        Invoke-PostDeployVerification -BaseUrl 'http://host01:80' -HttpInvoker $invoker | Out-Null
        $seen[0].ContainsKey('SkipCertificateCheck') | Should -BeFalse
    }
}

Describe 'STAB-018 HealthCheckSettings config surface' {
    BeforeAll {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        $script:Template = Join-Path $repoRoot 'src/PassReset.Web/appsettings.Production.template.json'
        $script:Schema   = Join-Path $repoRoot 'src/PassReset.Web/appsettings.schema.json'
    }

    It 'template includes a HealthCheckSettings block with all four keys' {
        $json = Get-Content -Raw -Path $script:Template | ConvertFrom-Json
        $json.HealthCheckSettings | Should -Not -BeNullOrEmpty
        $json.HealthCheckSettings.DisableSmtpConnectivityProbe    | Should -BeOfType [bool]
        $json.HealthCheckSettings.DisableExpiryServiceCheck       | Should -BeOfType [bool]
        $json.HealthCheckSettings.DisableAdConnectivityProbe      | Should -BeOfType [bool]
        $json.HealthCheckSettings.ExpiryServiceGracePeriodSeconds | Should -Be 600
    }

    It 'schema declares HealthCheckSettings and remains valid JSON' {
        $schemaText = Get-Content -Raw -Path $script:Schema
        $schemaText | Should -Match 'HealthCheckSettings'
        { $schemaText | ConvertFrom-Json } | Should -Not -Throw
    }
}

Describe 'STAB-018 documentation' {
    It 'appsettings-Production.md documents HealthCheckSettings and the four keys' {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        $doc = Get-Content -Raw -Path (Join-Path $repoRoot 'docs/appsettings-Production.md')
        $doc | Should -Match 'HealthCheckSettings'
        $doc | Should -Match 'DisableSmtpConnectivityProbe'
        $doc | Should -Match 'DisableExpiryServiceCheck'
        $doc | Should -Match 'DisableAdConnectivityProbe'
        $doc | Should -Match 'ExpiryServiceGracePeriodSeconds'
    }
}

Describe 'PowerShell scripts: parse cleanly' {
    It 'every deploy/*.ps1 has zero parser errors' {
        $deploy = Split-Path $PSScriptRoot -Parent
        $bad = @()
        Get-ChildItem (Join-Path $deploy 'deploy') -Filter '*.ps1' | ForEach-Object {
            $t = $null; $e = $null
            [System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$t, [ref]$e) | Out-Null
            if ($e.Count -gt 0) { $bad += "$($_.Name): $($e.Count) error(s)" }
        }
        $bad -join '; ' | Should -BeNullOrEmpty
    }
}
Describe 'CI: PowerShell quality gate present' {
    BeforeAll {
        $repo = Split-Path $PSScriptRoot -Parent
        $script:Ci  = Get-Content (Join-Path $repo '.github/workflows/ci.yml') -Raw
        $script:Rel = Get-Content (Join-Path $repo '.github/workflows/release.yml') -Raw
    }
    It 'ci.yml defines a powershell-quality job' { $script:Ci | Should -Match 'powershell-quality:' }
    It 'ci.yml runs PSScriptAnalyzer'           { $script:Ci | Should -Match 'PSScriptAnalyzer' }
    It 'ci.yml runs the installer Pester suites' { $script:Ci | Should -Match 'Invoke-Pester' }
    It 'ci.yml enforces no UTF-8 BOM on deploy scripts' { $script:Ci | Should -Match '(?i)BOM' }
    It 'release.yml gates release on powershell-quality' {
        $script:Rel | Should -Match 'needs:'
        $script:Rel | Should -Match 'powershell-quality'
    }
}
Describe 'editorconfig: ps1 encoding policy' {
    It 'has a [*.ps1...] section enforcing utf-8' {
        $repo = Split-Path $PSScriptRoot -Parent
        $ec = Get-Content (Join-Path $repo '.editorconfig') -Raw
        $ec | Should -Match '\[\*\.\{ps1[^\]]*\}\]'
        $ec | Should -Match 'charset = utf-8'
    }
}

Describe 'Install-PassReset: Resolve-DependencyAction' {
    It "returns 'install' when -InstallDependencies yes" {
        Resolve-DependencyAction -InstallDependencies 'yes' -Force $false | Should -Be 'install'
    }
    It "returns 'abort' when -InstallDependencies no" {
        Resolve-DependencyAction -InstallDependencies 'no' -Force $false | Should -Be 'abort'
    }
    It "returns 'install' under -Force even when InstallDependencies is prompt (CI safety)" {
        Resolve-DependencyAction -InstallDependencies 'prompt' -Force $true | Should -Be 'install'
    }
    It "returns 'prompt' for interactive default" {
        Resolve-DependencyAction -InstallDependencies 'prompt' -Force $false | Should -Be 'prompt'
    }
}

Describe 'Install-PassReset: dependency control parameters' {
    BeforeAll {
        $t=$null;$e=$null
        $ast=[System.Management.Automation.Language.Parser]::ParseFile(
            "$PSScriptRoot/Install-PassReset.ps1",[ref]$t,[ref]$e)
        $script:Names=$ast.ParamBlock.Parameters.Name.VariablePath.UserPath
    }
    It 'declares -InstallDependencies' { $script:Names | Should -Contain 'InstallDependencies' }
    It 'declares -SkipDependencyCheck' { $script:Names | Should -Contain 'SkipDependencyCheck' }
    It 'help text documents both flags' {
        $raw = Get-Content "$PSScriptRoot/Install-PassReset.ps1" -Raw
        $raw | Should -Match '\.PARAMETER InstallDependencies'
        $raw | Should -Match '\.PARAMETER SkipDependencyCheck'
    }
}

Describe 'Install-PassReset: Test-DismRebootPending' {
    It 'returns $true on DISM exit 3010' {
        Test-DismRebootPending -ExitCodes @(0, 3010, 0) | Should -BeTrue
    }
    It 'returns $false when all exits are 0' {
        Test-DismRebootPending -ExitCodes @(0, 0) | Should -BeFalse
    }
    It 'returns $false for an empty set' {
        Test-DismRebootPending -ExitCodes @() | Should -BeFalse
    }
}

Describe 'Install-PassReset: Get-HostingBundleDiagnostic' {
    It 'reports not-detected when version is null' {
        Get-HostingBundleDiagnostic -InstalledVersion $null | Should -Match 'not detected in HKLM registry'
    }
    It 'reports incompatible version when not 10.x' {
        $msg = Get-HostingBundleDiagnostic -InstalledVersion '8.0.11'
        $msg | Should -Match '8\.0\.11'
        $msg | Should -Match '10\.0\.0 or later'
    }
    It 'returns empty when version is 10.x' {
        Get-HostingBundleDiagnostic -InstalledVersion '10.0.3' | Should -BeNullOrEmpty
    }
}

Describe 'Install-PassReset: IIS prereq block wiring' {
    BeforeAll { $script:Src = Get-Content "$PSScriptRoot/Install-PassReset.ps1" -Raw }
    It 'uses Resolve-DependencyAction for the missing-feature decision' { $script:Src | Should -Match 'Resolve-DependencyAction' }
    It 'collects DISM exit codes for reboot detection' { $script:Src | Should -Match 'Test-DismRebootPending' }
    It 're-validates IIS features after DISM' {
        ([regex]::Matches($script:Src, 'Get-WindowsFeature')).Count | Should -BeGreaterThan 1
    }
    It 'honors -SkipDependencyCheck' { $script:Src | Should -Match '\$SkipDependencyCheck' }
}

Describe 'Install-PassReset: .NET bundle block wiring' {
    BeforeAll { $script:Src = Get-Content "$PSScriptRoot/Install-PassReset.ps1" -Raw }
    It 'uses Get-HostingBundleDiagnostic for the bundle decision' { $script:Src | Should -Match 'Get-HostingBundleDiagnostic' }
    It 'honors -SkipDependencyCheck for the bundle check' {
        # The bundle gate must reference SkipDependencyCheck.
        $script:Src | Should -Match 'SkipDependencyCheck -and'
    }
}

Describe 'Docs: STAB-006 prerequisite flags documented' {
    BeforeAll { $script:Iis = Get-Content "$PSScriptRoot/../docs/IIS-Setup.md" -Raw }
    It 'documents -InstallDependencies' { $script:Iis | Should -Match '-InstallDependencies' }
    It 'documents -SkipDependencyCheck' { $script:Iis | Should -Match '-SkipDependencyCheck' }
    It 'documents reboot-pending behavior' { $script:Iis | Should -Match '(?i)reboot' }
}

Describe 'Install-PassReset: Get-DoneBannerMessage' {
    It 'reports reconfigured when IsReconfigure is set (even with a backup)' {
        Get-DoneBannerMessage -BackupPath 'C:\inetpub\PassReset_backup_x' -IsReconfigure $true |
            Should -Be 'PassReset reconfigured successfully.'
    }
    It 'reports upgraded when a backup exists and not reconfigure' {
        Get-DoneBannerMessage -BackupPath 'C:\inetpub\PassReset_backup_x' -IsReconfigure $false |
            Should -Be 'PassReset upgraded successfully.'
    }
    It 'reports installed on a fresh install (no backup)' {
        Get-DoneBannerMessage -BackupPath $null -IsReconfigure $false |
            Should -Be 'PassReset installed successfully.'
    }
    It 'reports installed when no backup even if reconfigure flag somehow set' {
        Get-DoneBannerMessage -BackupPath $null -IsReconfigure $true |
            Should -Be 'PassReset installed successfully.'
    }
}

Describe 'Install-PassReset: Done banner wiring' {
    BeforeAll { $script:Src = Get-Content "$PSScriptRoot/Install-PassReset.ps1" -Raw }
    It 'no longer prints an unconditional upgraded banner inside a bare if ($backupPath)' {
        $script:Src | Should -Not -Match "Write-Host '  PassReset upgraded successfully\.'"
    }
}

Describe 'Install-PassReset: -Reconfigure parameter' {
    BeforeAll {
        $t = $null; $e = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            "$PSScriptRoot/Install-PassReset.ps1", [ref]$t, [ref]$e)
        $script:ParamNames = $ast.ParamBlock.Parameters.Name.VariablePath.UserPath
    }
    It 'declares a -Reconfigure switch parameter' {
        $script:ParamNames | Should -Contain 'Reconfigure'
    }
    It 'help text documents -Reconfigure' {
        (Get-Content "$PSScriptRoot/Install-PassReset.ps1" -Raw) | Should -Match '\.PARAMETER Reconfigure'
    }
}

Describe 'Docs: reconfigure parameter is real and documented' {
    It 'IIS-Setup.md documents reconfigure re-runs' {
        (Get-Content "$PSScriptRoot/../docs/IIS-Setup.md" -Raw) | Should -Match '(?i)reconfigure'
    }
    It 'appsettings-Production.md -Reconfigure references match a real param' {
        $t = $null; $e = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            "$PSScriptRoot/Install-PassReset.ps1", [ref]$t, [ref]$e)
        $names = $ast.ParamBlock.Parameters.Name.VariablePath.UserPath
        $docMentions = (Get-Content "$PSScriptRoot/../docs/appsettings-Production.md" -Raw) -match '-Reconfigure'
        if ($docMentions) { $names | Should -Contain 'Reconfigure' }
    }
}

Describe 'Install-PassReset: Resolve-HealthHostHeader' {
    It 'extracts a custom hostname from BindingInformation *:443:passreset.corp.local' {
        Resolve-HealthHostHeader -BindingInformation '*:443:passreset.corp.local' -Fallback 'HOST01' | Should -Be 'passreset.corp.local'
    }
    It 'falls back to COMPUTERNAME for a wildcard binding *:80:' {
        Resolve-HealthHostHeader -BindingInformation '*:80:' -Fallback 'HOST01' | Should -Be 'HOST01'
    }
    It 'falls back when BindingInformation is null/empty' {
        Resolve-HealthHostHeader -BindingInformation $null -Fallback 'HOST01' | Should -Be 'HOST01'
    }
}

Describe 'Install-PassReset: Test-HealthResponseHealthy' {
    It 'returns $true when status is healthy' {
        Test-HealthResponseHealthy -HealthJson '{"status":"healthy","checks":{}}' | Should -BeTrue
    }
    It 'returns $false when status is degraded' {
        Test-HealthResponseHealthy -HealthJson '{"status":"degraded","checks":{}}' | Should -BeFalse
    }
    It 'returns $false when status is unhealthy' {
        Test-HealthResponseHealthy -HealthJson '{"status":"unhealthy","checks":{}}' | Should -BeFalse
    }
    It 'returns $false on unparseable body (fail closed)' {
        Test-HealthResponseHealthy -HealthJson 'not json' | Should -BeFalse
    }
}

Describe 'Install-PassReset: Get-HealthFailureDiagnostics' {
    BeforeAll {
        $script:Diag = Get-HealthFailureDiagnostics -BaseUrl 'https://host01:443' -LogsPath 'C:\inetpub\logs\PassReset'
    }
    It 'references the logs path'     { $script:Diag | Should -Match 'C:\\inetpub\\logs\\PassReset' }
    It 'references Event Viewer'      { $script:Diag | Should -Match '(?i)Event Viewer' }
    It 'references the base URL'      { $script:Diag | Should -Match 'https://host01:443' }
    It 'mentions binding/port checks' { $script:Diag | Should -Match '(?i)binding' }
}

Describe 'Install-PassReset: health host-header wiring' {
    BeforeAll { $script:Src = Get-Content "$PSScriptRoot/Install-PassReset.ps1" -Raw }
    It 'derives $hostHeader from a binding via Resolve-HealthHostHeader' {
        $script:Src | Should -Match 'Resolve-HealthHostHeader'
    }
    It 'passes COMPUTERNAME as the fallback to the resolver' {
        $script:Src | Should -Match 'Resolve-HealthHostHeader[^\r\n]*-Fallback[^\r\n]*COMPUTERNAME'
    }
}

Describe 'Install-PassReset: EnableHttpsRedirect check reads the final config [STAB-027]' {
    BeforeAll { $script:Src = Get-Content "$PSScriptRoot/Install-PassReset.ps1" -Raw }
    # The recommendation must run AFTER section 7 writes the starter config and 9b syncs it,
    # not before (which read $null on a fresh install and always warned).
    It 'positions the EnableHttpsRedirect read after the config-sync section' {
        $syncIdx     = $script:Src.IndexOf('Syncing appsettings.Production.json against schema')
        $redirectIdx = $script:Src.IndexOf('EnableHttpsRedirect=true — HTTP->HTTPS redirect and HSTS active')
        $syncIdx     | Should -BeGreaterThan 0
        $redirectIdx | Should -BeGreaterThan $syncIdx
    }
}

Describe 'Install-PassReset: non-IIS post-deploy reporting' {
    BeforeAll { $script:Src = Get-Content "$PSScriptRoot/Install-PassReset.ps1" -Raw }
    It 'Console mode prints a health verification note' {
        $script:Src | Should -Match "(?s)HostingMode -eq 'Console'.*health"
    }
}

Describe 'Install-PassReset: STAB-019 regression guards' {
    It 'a healthy 200 body is accepted (happy path preserved)' {
        Test-HealthResponseHealthy -HealthJson '{"status":"healthy","checks":{"ad":{"status":"healthy"}}}' | Should -BeTrue
    }
    It 'host-header wildcard binding falls back to COMPUTERNAME (no behavior change for default installs)' {
        Resolve-HealthHostHeader -BindingInformation '*:443:' -Fallback 'DEFAULT' | Should -Be 'DEFAULT'
    }
}

Describe 'Install-PassReset: Initialize-IIS loads the Microsoft.Web.Administration assembly' {
    BeforeAll { $script:Src = Get-Content "$PSScriptRoot/Install-PassReset.ps1" -Raw }
    # STAB-023: Initialize-IIS now Add-Type's the ServerManager assembly in-process
    # instead of Import-Module'ing the IISAdministration / WebAdministration modules
    # (which deserialize their config objects under WinPSCompat on PS 7 hosts).
    It 'loads the IIS assembly via Add-Type -Path' {
        $script:Src | Should -Match 'Add-Type\s+-Path'
    }
    It 'references Microsoft.Web.Administration.dll as the assembly to load' {
        $script:Src | Should -Match 'Microsoft\.Web\.Administration\.dll'
    }
    It 'does NOT Import-Module IISAdministration (module path removed)' {
        $script:Src | Should -Not -Match 'Import-Module\s+IISAdministration'
    }
    It 'does NOT Import-Module WebAdministration (module path removed)' {
        $script:Src | Should -Not -Match 'Import-Module\s+WebAdministration'
    }
    It 'uses the ServerManager .NET type to drive IIS' {
        $script:Src | Should -Match 'Microsoft\.Web\.Administration\.ServerManager'
    }
}

Describe 'Install-PassReset: Sites.Add uses the (name, physicalPath, int port) overload [STAB-026]' {
    BeforeAll { $script:Src = Get-Content "$PSScriptRoot/Install-PassReset.ps1" -Raw }
    # The 3-string form Sites.Add(name, "*:port:", physicalPath) does NOT exist; PowerShell
    # resolved it to Add(name, physicalPath, int port) and threw "Cannot convert ...
    # 'C:\inetpub\PassReset' ... to type System.Int32". The [int] cast pins the right overload.
    # The real-IIS adapter (New-IisServerManagerAdapter.CreateSite) owns the call; the
    # in-memory fake cannot see .NET overload resolution, so this stays a source check.
    It 'casts the port argument to [int] so the correct overload is selected' {
        $script:Src | Should -Match '\$sm\.Sites\.Add\(\$Name,\s*\$PhysicalPath,\s*\[int\]\$Port\)'
    }
    It 'does not pass a "*:port:" binding string as a positional arg to Sites.Add' {
        $script:Src | Should -Not -Match '\$sm\.Sites\.Add\(\$\w+,\s*"\*:'
    }
}

Describe 'IIS seam: step executors against the in-memory fake (#127)' {
    BeforeAll {
        function New-FakeIisAdapter {
            <#
                In-memory adapter for the IIS seam: the same operations and results as
                New-IisServerManagerAdapter (see the seam comment in Install-PassReset.ps1),
                over plain hashtables. .State.Pools / .State.Sites hold what IIS would hold.
                Arrange helpers: AddPool(name, props), AddSite(name, props). A pool or site
                with FailStart / FailStop set misbehaves like a crashing worker / a refusing
                IIS. Operations on a missing pool/site throw like a null ServerManager indexer.
            #>
            $state    = @{ Pools = @{}; Sites = @{} }
            $nullCall = 'You cannot call a method on a null-valued expression.'

            $addPool = {
                param([string] $Name, [hashtable] $Props = @{})
                $pool = @{
                    Name = $Name; State = 'Started'; ManagedRuntimeVersion = 'v4.0'
                    Enable32BitAppOnWin64 = $true; StartMode = 'OnDemand'; AutoStart = $false
                    IdentityType = 'ApplicationPoolIdentity'; UserName = ''; Password = $null
                    EnvVars = @{}; FailStart = $false; FailStop = $false
                }
                foreach ($k in $Props.Keys) { $pool[$k] = $Props[$k] }
                $state.Pools[$Name] = $pool
            }.GetNewClosure()
            $addSite = {
                param([string] $Name, [hashtable] $Props = @{})
                $site = @{
                    Name = $Name; State = 'Started'; PhysicalPath = ''; AppPool = 'DefaultAppPool'
                    Bindings = @(); FailStart = $false; FailStop = $false
                }
                foreach ($k in $Props.Keys) { $site[$k] = $Props[$k] }
                $state.Sites[$Name] = $site
            }.GetNewClosure()
            $setState = {
                param($Item, [string] $To)
                if ($null -eq $Item) { throw $nullCall }
                if ($To -eq 'Stopped' -and $Item.FailStop) { throw 'The object identifier does not represent a valid object.' }
                $Item.State = if ($To -eq 'Started' -and $Item.FailStart) { 'Stopped' } else { $To }
            }.GetNewClosure()

            [pscustomobject]@{
                State   = $state
                AddPool = $addPool
                AddSite = $addSite

                PoolExists   = { param([string] $Name) $state.Pools.ContainsKey($Name) }.GetNewClosure()
                SiteExists   = { param([string] $Name) $state.Sites.ContainsKey($Name) }.GetNewClosure()
                GetPoolState = { param([string] $Name) if ($state.Pools.ContainsKey($Name)) { $state.Pools[$Name].State } else { 'Missing' } }.GetNewClosure()
                GetSiteState = { param([string] $Name) if ($state.Sites.ContainsKey($Name)) { $state.Sites[$Name].State } else { 'Missing' } }.GetNewClosure()
                GetPoolIdentity = {
                    param([string] $Name)
                    if (-not $state.Pools.ContainsKey($Name)) { return $null }
                    $p = $state.Pools[$Name]
                    $user = if ($p.IdentityType -eq 'SpecificUser') { $p.UserName } else { $null }
                    [pscustomobject]@{ IdentityType = $p.IdentityType; UserName = $user }
                }.GetNewClosure()
                GetSiteBindings = {
                    param([string] $SiteName)
                    if (-not $state.Sites.ContainsKey($SiteName)) { return @() }
                    @($state.Sites[$SiteName].Bindings | ForEach-Object {
                        [pscustomobject]@{ Protocol = $_.Protocol; BindingInformation = $_.BindingInformation }
                    })
                }.GetNewClosure()
                StartPool = { param([string] $Name) & $setState $state.Pools[$Name] 'Started' }.GetNewClosure()
                StopPool  = { param([string] $Name) & $setState $state.Pools[$Name] 'Stopped' }.GetNewClosure()
                StartSite = { param([string] $Name) & $setState $state.Sites[$Name] 'Started' }.GetNewClosure()
                StopSite  = { param([string] $Name) & $setState $state.Sites[$Name] 'Stopped' }.GetNewClosure()
                ConfigurePool = {
                    param([string] $Name, [hashtable] $Identity)
                    $created = -not $state.Pools.ContainsKey($Name)
                    if ($created) { & $addPool $Name }
                    $p = $state.Pools[$Name]
                    $p.ManagedRuntimeVersion = ''
                    $p.Enable32BitAppOnWin64 = $false
                    $p.StartMode             = 'AlwaysRunning'
                    $p.AutoStart             = $true
                    switch ($Identity.Mode) {
                        'SpecificUser' {
                            $p.IdentityType = 'SpecificUser'
                            $p.UserName     = $Identity.UserName
                            $p.Password     = [System.Net.NetworkCredential]::new('', $Identity.Password).Password
                        }
                        'ApplicationPoolIdentity' { $p.IdentityType = 'ApplicationPoolIdentity' }
                    }
                    [pscustomobject]@{ Created = $created }
                }.GetNewClosure()
                CreateSite = {
                    param([string] $Name, [string] $PhysicalPath, [int] $Port, [string] $AppPoolName)
                    if ($state.Sites.ContainsKey($Name)) { throw "Cannot add duplicate collection entry of type 'site' with unique key attribute 'name' set to '$Name'" }
                    & $addSite $Name @{ PhysicalPath = $PhysicalPath; AppPool = $AppPoolName; Bindings = @(@{ Protocol = 'http'; BindingInformation = "*:${Port}:" }) }
                }.GetNewClosure()
                UpdateSite = {
                    param([string] $Name, [string] $PhysicalPath, [string] $AppPoolName)
                    $site = $state.Sites[$Name]
                    if ($null -eq $site) { throw $nullCall }
                    $site.AppPool      = $AppPoolName
                    $site.PhysicalPath = $PhysicalPath
                }.GetNewClosure()
                SetHttpsBinding = {
                    param([string] $SiteName, [int] $Port, [byte[]] $CertHash)
                    $site = $state.Sites[$SiteName]
                    $keep = @($site.Bindings | Where-Object { -not ($_.Protocol -eq 'https' -and $_.BindingInformation -match ":${Port}:") })
                    $site.Bindings = $keep + @(@{ Protocol = 'https'; BindingInformation = "*:${Port}:"; CertHash = $CertHash; Store = 'My' })
                }.GetNewClosure()
                RemoveHttpBindings = {
                    param([string] $SiteName)
                    $site = $state.Sites[$SiteName]
                    $http = @($site.Bindings | Where-Object { $_.Protocol -eq 'http' })
                    $site.Bindings = @($site.Bindings | Where-Object { $_.Protocol -ne 'http' })
                    $http.Count
                }.GetNewClosure()
                EnsureHttpBinding = {
                    param([string] $SiteName, [int] $Port)
                    $site = $state.Sites[$SiteName]
                    $existing = @($site.Bindings | Where-Object { $_.Protocol -eq 'http' -and $_.BindingInformation -match ":${Port}:" })
                    if ($existing.Count -gt 0) { return $false }
                    $site.Bindings = @($site.Bindings) + @(@{ Protocol = 'http'; BindingInformation = "*:${Port}:" })
                    $true
                }.GetNewClosure()
                SetPoolEnvVar = {
                    param([string] $PoolName, [string] $VarName, [SecureString] $SecureValue)
                    if (-not $state.Pools.ContainsKey($PoolName)) { return 'PoolMissing' }
                    $vars = $state.Pools[$PoolName].EnvVars
                    if ($vars.ContainsKey($VarName)) { return 'AlreadySet' }
                    $vars[$VarName] = [System.Net.NetworkCredential]::new('', $SecureValue).Password
                    'Set'
                }.GetNewClosure()
                RemoveSiteAndPool = {
                    param([string] $SiteName, [string] $PoolName)
                    $state.Sites.Remove($SiteName)
                    $state.Pools.Remove($PoolName)
                }.GetNewClosure()
            }
        }

        function New-StepPlan([hashtable] $Parameters = @{}, [hashtable] $State = @{}) {
            $p = @{ HostingMode = 'IIS'; Force = $false; Reconfigure = $false; ConfigSync = ''; HttpPort = 80
                    CertThumbprint = 'NEWTHUMB'; PfxPath = ''; AllowSelfSignedCertificate = $true }
            foreach ($k in $Parameters.Keys) { $p[$k] = $Parameters[$k] }
            $s = @{ SiteExists = $false; PoolExists = $false; LiveConfigExists = $false; CurrentVersion = 'unknown'
                    IncomingVersion = '2.1.0'; InputRedirected = $true; Port80ConflictSites = @(); AlternateHttpPort = $null }
            foreach ($k in $State.Keys) { $s[$k] = $State[$k] }
            Resolve-InstallPlan -Parameters $p -State $s
        }

        function Get-Binding($Fake, [string] $Protocol) {
            @($Fake.State.Sites['PassReset'].Bindings | Where-Object { $_.Protocol -eq $Protocol })
        }

        $script:Cert = [pscustomobject]@{ Thumbprint = 'NEWTHUMB' } |
            Add-Member -MemberType ScriptMethod -Name GetCertHash -Value { , ([byte[]](1, 2, 3)) } -PassThru
        # A SecureString without ConvertTo-SecureString -AsPlainText (PSScriptAnalyzer).
        function New-TestSecret([string] $Text) { [System.Net.NetworkCredential]::new('', $Text).SecurePassword }
        $script:Site = @{ SiteName = 'PassReset'; PhysicalPath = 'C:\inetpub\PassReset'; AppPoolName = 'PassResetPool' }
    }

    BeforeEach {
        $script:Fake = New-FakeIisAdapter
        $script:StoppedForeignSites = @()
        Mock Write-Ok   { }
        Mock Write-Warn { }
        Mock Write-Step { }
        Mock Write-Host { }
        Mock Start-Sleep { }
        Mock Abort { throw "ABORT: $Msg" }
    }

    Context 'fresh install' {
        It 'creates the pool, the site on :80 and an HTTPS binding from the plan' {
            $fake = $script:Fake
            $plan = New-StepPlan
            Stop-PassResetIisForUpgrade -Plan $plan -Iis $fake -SiteName 'PassReset' -AppPoolName 'PassResetPool'
            $id   = Invoke-IisAppPoolStep -Plan $plan -Iis $fake -AppPoolName 'PassResetPool'
            $port = Invoke-IisHttpPortStep -Plan $plan -Iis $fake
            Invoke-IisSiteStep -Plan $plan -Iis $fake @script:Site -HttpPort $port
            Invoke-IisBindingStep -Plan $plan -Iis $fake -SiteName 'PassReset' -HttpsPort 443 -HttpPort $port -Certificate $script:Cert -CertThumbprint 'NEWTHUMB'
            Start-PassResetPoolAndSite -Iis $fake -AppPoolName 'PassResetPool' -SiteName 'PassReset'

            $pool = $fake.State.Pools['PassResetPool']
            $pool.ManagedRuntimeVersion | Should -Be ''
            $pool.Enable32BitAppOnWin64 | Should -BeFalse
            $pool.StartMode             | Should -Be 'AlwaysRunning'
            $pool.AutoStart             | Should -BeTrue
            $pool.IdentityType          | Should -Be 'ApplicationPoolIdentity'
            $pool.State                 | Should -Be 'Started'
            $id.ExistingIdentityType    | Should -BeNullOrEmpty

            $site = $fake.State.Sites['PassReset']
            $site.PhysicalPath | Should -Be 'C:\inetpub\PassReset'
            $site.AppPool      | Should -Be 'PassResetPool'
            $site.State        | Should -Be 'Started'
            $port              | Should -Be 80
            @(Get-Binding $fake 'http').BindingInformation | Should -Be @('*:80:')
            $https = @(Get-Binding $fake 'https')
            $https.Count                 | Should -Be 1
            $https[0].BindingInformation | Should -Be '*:443:'
            $https[0].CertHash           | Should -Be @(1, 2, 3)
            $https[0].Store              | Should -Be 'My'

            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'Created app pool PassResetPool' } -Times 1 -Exactly
            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'App pool identity: ApplicationPoolIdentity (new pool default)' } -Times 1 -Exactly
            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'Port 80 is free' } -Times 1 -Exactly
            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'Created site PassReset (HTTP :80 placeholder)' } -Times 1 -Exactly
            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'HTTPS binding configured on port 443' } -Times 1 -Exactly
            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'HTTP :80 binding present (HTTP→HTTPS redirect active)' } -Times 1 -Exactly
        }

        It 'the binding snapshot feeds the HTTPS verification' {
            $fake = $script:Fake
            $plan = New-StepPlan
            Invoke-IisSiteStep -Plan $plan -Iis $fake @script:Site -HttpPort 80
            Invoke-IisBindingStep -Plan $plan -Iis $fake -SiteName 'PassReset' -HttpsPort 443 -HttpPort 80 -Certificate $script:Cert
            $snapshot = @(& $fake.GetSiteBindings 'PassReset') | ForEach-Object {
                [pscustomobject]@{ protocol = $_.Protocol; bindingInformation = $_.BindingInformation }
            }
            (Test-HttpsBinding -Bindings @($snapshot) -HttpsPort 443).HasHttps | Should -BeTrue
        }

        It 'explicit identity: the pool runs as the supplied account' {
            $fake = $script:Fake
            $plan = New-StepPlan
            $secret = New-TestSecret 'P@ss'
            Invoke-IisAppPoolStep -Plan $plan -Iis $fake -AppPoolName 'PassResetPool' -AppPoolIdentity 'CORP\svc' -AppPoolPassword $secret | Out-Null
            $pool = $fake.State.Pools['PassResetPool']
            $pool.IdentityType | Should -Be 'SpecificUser'
            $pool.UserName     | Should -Be 'CORP\svc'
            $pool.Password     | Should -Be 'P@ss'
            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'App pool identity: CORP\svc (explicit override)' } -Times 1 -Exactly
        }

        It 'explicit identity without a password aborts before IIS is changed' {
            $fake = $script:Fake
            $plan = New-StepPlan
            { Invoke-IisAppPoolStep -Plan $plan -Iis $fake -AppPoolName 'PassResetPool' -AppPoolIdentity 'CORP\svc' } |
                Should -Throw 'ABORT: AppPoolPassword must be supplied*'
            $fake.State.Pools.Count | Should -Be 0
            # Same output as before #127: the pool was announced, then the abort.
            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'Created app pool PassResetPool' } -Times 1 -Exactly
        }

        It 'no certificate: warns, leaves the HTTP binding alone' {
            $fake = $script:Fake
            $plan = New-StepPlan @{ CertThumbprint = ''; AllowSelfSignedCertificate = $false }
            Invoke-IisSiteStep -Plan $plan -Iis $fake @script:Site -HttpPort 80
            Invoke-IisBindingStep -Plan $plan -Iis $fake -SiteName 'PassReset' -HttpsPort 443 -HttpPort 80
            @(Get-Binding $fake 'https').Count | Should -Be 0
            @(Get-Binding $fake 'http').BindingInformation | Should -Be @('*:80:')
            Should -Invoke Write-Warn -ParameterFilter { $Msg -like 'No certificate thumbprint supplied*' } -Times 1 -Exactly
        }

        It 'certificate not in the store: warns, no HTTPS binding, HTTP redirect binding still ensured' {
            $fake = $script:Fake
            $plan = New-StepPlan @{ CertThumbprint = 'NOPE' }
            Invoke-IisSiteStep -Plan $plan -Iis $fake @script:Site -HttpPort 80
            Invoke-IisBindingStep -Plan $plan -Iis $fake -SiteName 'PassReset' -HttpsPort 443 -HttpPort 80 -Certificate $null -CertThumbprint 'NOPE'
            @(Get-Binding $fake 'https').Count | Should -Be 0
            Should -Invoke Write-Warn -ParameterFilter { $Msg -eq 'Certificate with thumbprint NOPE not found in LocalMachine\My — skipping HTTPS binding.' } -Times 1 -Exactly
            Should -Invoke Write-Ok -ParameterFilter { $Msg -like 'HTTP :80 binding present*' } -Times 1 -Exactly
        }

        It 'HTTPS-only (-HttpPort 0): the site starts on :80, then every HTTP binding is removed' {
            $fake = $script:Fake
            $plan = New-StepPlan @{ HttpPort = 0 }
            $port = Invoke-IisHttpPortStep -Plan $plan -Iis $fake
            Invoke-IisSiteStep -Plan $plan -Iis $fake @script:Site -HttpPort $port
            Invoke-IisBindingStep -Plan $plan -Iis $fake -SiteName 'PassReset' -HttpsPort 443 -HttpPort $port -Certificate $script:Cert
            @(Get-Binding $fake 'http').Count  | Should -Be 0
            @(Get-Binding $fake 'https').Count | Should -Be 1
            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'Removed HTTP binding (HTTPS-only mode: -HttpPort 0)' } -Times 1 -Exactly
        }
    }

    Context 'port 80 taken by another site (STAB-001)' {
        BeforeEach {
            & $script:Fake.AddSite 'Default Web Site' @{ Bindings = @(@{ Protocol = 'http'; BindingInformation = '*:80:' }) }
        }

        It '-Force uses the alternate port for the site AND the redirect binding, never port 80' {
            $fake = $script:Fake
            $plan = New-StepPlan @{ Force = $true } @{ Port80ConflictSites = @('Default Web Site'); AlternateHttpPort = 8081 }
            $port = Invoke-IisHttpPortStep -Plan $plan -Iis $fake
            Invoke-IisSiteStep -Plan $plan -Iis $fake @script:Site -HttpPort $port
            Invoke-IisBindingStep -Plan $plan -Iis $fake -SiteName 'PassReset' -HttpsPort 443 -HttpPort $port -Certificate $script:Cert
            $port | Should -Be 8081
            @(Get-Binding $fake 'http').BindingInformation | Should -Be @('*:8081:')
            $fake.State.Sites['Default Web Site'].State | Should -Be 'Started'
            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq '-Force specified - port 80 in use, defaulting to alternate port 8081' } -Times 1 -Exactly
        }

        It '-Force aborts when no alternate port is free' {
            $plan = New-StepPlan @{ Force = $true } @{ Port80ConflictSites = @('Default Web Site') }
            { Invoke-IisHttpPortStep -Plan $plan -Iis $script:Fake } | Should -Throw 'ABORT: -Force: ports 80 and 8080-8090 all in use*'
        }

        It 'operator picks [1]: stops the foreign site, keeps port 80, and Abort would restart it' {
            $fake = $script:Fake
            Mock Read-Host { '1' }
            $plan = New-StepPlan @{} @{ Port80ConflictSites = @('Default Web Site'); AlternateHttpPort = 8080 }
            $port = Invoke-IisHttpPortStep -Plan $plan -Iis $fake
            $port | Should -Be 80
            $fake.State.Sites['Default Web Site'].State | Should -Be 'Stopped'
            $script:StoppedForeignSites | Should -Be @('Default Web Site')

            $saved = @{ Iis = $script:Iis; IISAvailable = $script:IISAvailable }
            try {
                $script:Iis = $fake
                $script:IISAvailable = $true
                Restore-StoppedForeignSites
                $fake.State.Sites['Default Web Site'].State | Should -Be 'Started'
                @($script:StoppedForeignSites).Count | Should -Be 0
            } finally {
                $script:Iis = $saved.Iis
                $script:IISAvailable = $saved.IISAvailable
            }
        }

        It 'operator picks [2]: uses the first free alternate port' {
            Mock Read-Host { '2' }
            $plan = New-StepPlan @{} @{ Port80ConflictSites = @('Default Web Site'); AlternateHttpPort = 8080 }
            Invoke-IisHttpPortStep -Plan $plan -Iis $script:Fake | Should -Be 8080
            $script:Fake.State.Sites['Default Web Site'].State | Should -Be 'Started'
        }

        It 'operator picks [2] with no free alternate port: aborts' {
            Mock Read-Host { '2' }
            $plan = New-StepPlan @{} @{ Port80ConflictSites = @('Default Web Site') }
            { Invoke-IisHttpPortStep -Plan $plan -Iis $script:Fake } | Should -Throw 'ABORT: Ports 80 and 8080-8090 are all in use*'
        }
    }

    Context 'upgrade over an existing site' {
        BeforeEach {
            & $script:Fake.AddPool 'PassResetPool' @{
                IdentityType = 'SpecificUser'; UserName = 'CORP\svc-passreset'
                EnvVars = @{ 'SmtpSettings__Password' = 'old-secret' }
            }
            & $script:Fake.AddSite 'PassReset' @{
                PhysicalPath = 'D:\old\PassReset'; AppPool = 'OldPool'
                Bindings = @(
                    @{ Protocol = 'http';  BindingInformation = '*:80:' }
                    @{ Protocol = 'https'; BindingInformation = '*:443:'; CertHash = [byte[]](9, 9); Store = 'My' }
                )
            }
            $script:UpgradePlan = New-StepPlan @{} @{
                SiteExists = $true; PoolExists = $true; LiveConfigExists = $true; CurrentVersion = '2.0.0'; IncomingVersion = '2.1.0'
                Port80ConflictSites = @('Default Web Site')
            }
        }

        It 'stops, reconfigures and restarts the existing site: identity kept, path repointed, cert replaced' {
            $fake = $script:Fake
            $plan = $script:UpgradePlan
            Stop-PassResetIisForUpgrade -Plan $plan -Iis $fake -SiteName 'PassReset' -AppPoolName 'PassResetPool'
            $fake.State.Pools['PassResetPool'].State | Should -Be 'Stopped'
            $fake.State.Sites['PassReset'].State     | Should -Be 'Stopped'

            $id   = Invoke-IisAppPoolStep -Plan $plan -Iis $fake -AppPoolName 'PassResetPool'
            $port = Invoke-IisHttpPortStep -Plan $plan -Iis $fake
            Invoke-IisSiteStep -Plan $plan -Iis $fake @script:Site -HttpPort $port
            Invoke-IisBindingStep -Plan $plan -Iis $fake -SiteName 'PassReset' -HttpsPort 443 -HttpPort $port -Certificate $script:Cert
            Set-PoolEnvVar 'PassResetPool' 'SmtpSettings__Password' (New-TestSecret 'new-secret') -Iis $fake
            Set-PoolEnvVar 'PassResetPool' 'PasswordChangeOptions__LdapPassword' (New-TestSecret 'ldap') -Iis $fake
            Start-PassResetPoolAndSite -Iis $fake -AppPoolName 'PassResetPool' -SiteName 'PassReset'

            # BUG-003: the operator's service account survives the upgrade untouched.
            $pool = $fake.State.Pools['PassResetPool']
            $pool.IdentityType          | Should -Be 'SpecificUser'
            $pool.UserName              | Should -Be 'CORP\svc-passreset'
            $pool.Password              | Should -BeNullOrEmpty
            $pool.ManagedRuntimeVersion | Should -Be ''
            $pool.StartMode             | Should -Be 'AlwaysRunning'
            $id.ExistingIdentityType    | Should -Be 'SpecificUser'
            $id.ExistingIdentity        | Should -Be 'CORP\svc-passreset'

            $site = $fake.State.Sites['PassReset']
            $site.PhysicalPath | Should -Be 'C:\inetpub\PassReset'
            $site.AppPool      | Should -Be 'PassResetPool'
            $port              | Should -Be 80
            @(Get-Binding $fake 'http').BindingInformation | Should -Be @('*:80:')
            $https = @(Get-Binding $fake 'https')
            $https.Count       | Should -Be 1
            $https[0].CertHash | Should -Be @(1, 2, 3)

            # Secrets: an existing value is never overwritten; a new one is added.
            $pool.EnvVars['SmtpSettings__Password']              | Should -Be 'old-secret'
            $pool.EnvVars['PasswordChangeOptions__LdapPassword'] | Should -Be 'ldap'

            $pool.State | Should -Be 'Started'
            $site.State | Should -Be 'Started'

            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'Stopped app pool PassResetPool' } -Times 1 -Exactly
            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'Stopped site PassReset' } -Times 1 -Exactly
            Should -Invoke Write-Ok -ParameterFilter { $Msg -like 'Created app pool*' } -Times 0 -Exactly
            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'App pool identity preserved: CORP\svc-passreset (use -AppPoolIdentity to override)' } -Times 1 -Exactly
            Should -Invoke Write-Step -ParameterFilter { $Msg -eq 'Checking port 80 availability' } -Times 0 -Exactly
            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'Updated site PassReset' } -Times 1 -Exactly
            Should -Invoke Write-Warn -ParameterFilter { $Msg -eq 'SmtpSettings__Password already set on PassResetPool — not overwriting' } -Times 1 -Exactly
            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'PasswordChangeOptions__LdapPassword → PassResetPool environment' } -Times 1 -Exactly
        }

        It 'a built-in identity is preserved as-is' {
            $script:Fake.State.Pools['PassResetPool'].IdentityType = 'NetworkService'
            Invoke-IisAppPoolStep -Plan $script:UpgradePlan -Iis $script:Fake -AppPoolName 'PassResetPool' | Out-Null
            $script:Fake.State.Pools['PassResetPool'].IdentityType | Should -Be 'NetworkService'
            Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'App pool identity preserved: NetworkService' } -Times 1 -Exactly
        }

        It 'a pool that refuses to stop is warned about, not fatal' {
            $script:Fake.State.Pools['PassResetPool'].FailStop = $true
            Stop-PassResetIisForUpgrade -Plan $script:UpgradePlan -Iis $script:Fake -SiteName 'PassReset' -AppPoolName 'PassResetPool'
            Should -Invoke Write-Warn -ParameterFilter { $Msg -eq 'Could not stop app pool PassResetPool: The object identifier does not represent a valid object.' } -Times 1 -Exactly
            $script:Fake.State.Sites['PassReset'].State | Should -Be 'Stopped'
        }

        It 'startup verification throws when the worker does not stay up' {
            $script:Fake.State.Pools['PassResetPool'].FailStart = $true
            $script:Fake.State.Pools['PassResetPool'].State = 'Stopped'
            { Start-PassResetPoolAndSite -Iis $script:Fake -AppPoolName 'PassResetPool' -SiteName 'PassReset' } |
                Should -Throw 'Pool state: Stopped, Site state: Started — expected Started'
        }

        It 'a secret for a missing pool is warned about' {
            Set-PoolEnvVar 'NoSuchPool' 'SmtpSettings__Password' (New-TestSecret 'x') -Iis $script:Fake
            Should -Invoke Write-Warn -ParameterFilter { $Msg -eq 'App pool NoSuchPool not found — cannot set SmtpSettings__Password' } -Times 1 -Exactly
        }
    }
}

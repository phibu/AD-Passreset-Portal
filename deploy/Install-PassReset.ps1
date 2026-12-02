<#
.SYNOPSIS
    Installs PassReset on IIS (Windows Server 2019 / 2022 / 2025, IIS 10).

.DESCRIPTION
    This script:
      1. Verifies prerequisites (.NET 10 Hosting Bundle, IIS, required IIS features).
      2. Creates or updates the IIS application pool and site.
      3. Copies the published application to the target folder.
      4. Sets NTFS permissions for the app pool identity.
      5. Writes a starter appsettings.Production.json with placeholders.
      6. Optionally binds an existing HTTPS certificate.
      7. On upgrade: syncs appsettings.Production.json against the bundled schema —
         adds missing keys from defaults, reports/removes obsolete keys, backs up
         the file first, and writes a durable sync log. Runs on IIS, Service, and
         Console hosting modes. See -ConfigSync.

.PARAMETER SiteName
    Name of the IIS site to create or update. Default: PassReset

.PARAMETER AppPoolName
    Name of the IIS application pool. Default: PassResetPool

.PARAMETER PhysicalPath
    Folder where the app will be deployed. Default: C:\inetpub\PassReset

.PARAMETER PublishFolder
    Path to the dotnet publish output folder (the folder containing PassReset.Web.exe).
    If omitted the script looks for a publish\ subfolder next to itself.

.PARAMETER HttpsPort
    HTTPS port to bind. Default: 443

.PARAMETER HttpPort
    HTTP port to keep bound for HTTP→HTTPS redirect. Default: 80.
    Set to 0 to remove the HTTP binding entirely (HTTPS-only, no redirect).

.PARAMETER CertThumbprint
    Thumbprint of an existing certificate in LocalMachine\My to bind.
    Leave empty to skip HTTPS binding (configure manually later).

.PARAMETER AllowSelfSignedCertificate
    When no -CertThumbprint or -PfxPath is supplied, auto-generate a self-signed
    certificate (Cert:\LocalMachine\My, CN=<COMPUTERNAME>, 2-year lifetime) and
    use its thumbprint for the HTTPS binding. Default: $true. Pass
    -AllowSelfSignedCertificate:$false to disable (installer will then fail-fast
    in Service mode or skip HTTPS in IIS mode). For lab/intranet use; production
    deployments should supply a real cert.

.PARAMETER AppPoolIdentity
    Service account in DOMAIN\User format.
    Leave empty to use ApplicationPoolIdentity (built-in virtual account).

.PARAMETER AppPoolPassword
    Password for AppPoolIdentity service account as a SecureString. Only used when AppPoolIdentity is set.
    Pass via: -AppPoolPassword (Read-Host 'App pool password' -AsSecureString)

.PARAMETER LdapPassword
    LDAP bind password as a SecureString. Stored as an IIS app pool environment variable
    (PasswordChangeOptions__LdapPassword) so it never touches appsettings.Production.json.
    Skipped when UseAutomaticContext is true (domain-joined servers).

.PARAMETER SmtpPassword
    SMTP relay password as a SecureString. Stored as an IIS app pool environment variable
    (SmtpSettings__Password). Leave empty if the relay allows anonymous submission.

.PARAMETER RecaptchaPrivateKey
    reCAPTCHA v3 secret key as a SecureString. Stored as an IIS app pool environment variable
    (ClientSettings__Recaptcha__PrivateKey). Leave empty if reCAPTCHA is disabled.

.PARAMETER Force
    Skip the interactive upgrade confirmation prompt when an existing installation is detected.
    Use this for unattended / CI deployments.

.PARAMETER Reconfigure
    Force reconfigure mode: re-run app-pool / binding / config logic without mirroring
    files, even when the incoming version differs. Same-version re-runs auto-detect
    reconfigure; this switch makes it explicit (e.g. to re-apply config after editing).

.PARAMETER InstallDependencies
    Controls prerequisite auto-install: 'prompt' (default, interactive Y/N),
    'yes' (auto-install missing IIS features and .NET Hosting Bundle), or 'no'
    (abort cleanly when a prerequisite is missing). -Force implies 'yes'.

.PARAMETER SkipDependencyCheck
    Skip all prerequisite detection (IIS features + .NET Hosting Bundle). Use only
    on hosts you have already validated. The installer proceeds straight to site setup.

.PARAMETER ConfigSync
    Controls how appsettings.Production.json is reconciled with the schema on upgrade.
    Modes:
      Merge  - Add missing keys from schema defaults; report obsolete keys (never removed).
               Existing values are NEVER modified.
      Review - Interactively prompt to add each missing key and to remove each obsolete key.
      Diff   - Dry-run: print every key that WOULD be added and which obsolete keys are
               present, then exit WITHOUT writing the file or creating a backup.
      None   - Skip sync entirely.

    Default (when omitted): resolved at runtime —
      * Fresh install  -> None (template copied verbatim).
      * Upgrade + -Force or non-interactive (Service/Console/CI) -> Merge (safe, additive).
      * Interactive upgrade -> prompts the operator to choose Merge/Review/Diff/Skip.

    Merge is safe: it only adds keys and never changes existing values. Before any write,
    a timestamped backup (<config>_<yyyyMMdd-HHmmss>.bak) and a sync log
    (<config>_sync-<timestamp>.log) are created next to appsettings.Production.json.

.EXAMPLE
    # Minimal — uses built-in app pool identity, no HTTPS binding wired yet:
    .\Install-PassReset.ps1

.EXAMPLE
    # Full — service account + certificate + secrets as environment variables:
    .\Install-PassReset.ps1 `
        -AppPoolIdentity "CORP\svc-passreset" `
        -AppPoolPassword (Read-Host 'App pool password' -AsSecureString) `
        -CertThumbprint  "A1B2C3D4E5F6..." `
        -LdapPassword    (Read-Host 'LDAP password' -AsSecureString) `
        -SmtpPassword    (Read-Host 'SMTP password' -AsSecureString)

.EXAMPLE
    # Preview config changes on upgrade without writing anything:
    .\Install-PassReset.ps1 -ConfigSync Diff -Force

.EXAMPLE
    # Unattended upgrade that adds any new keys from schema defaults:
    .\Install-PassReset.ps1 -Force -ConfigSync Merge
#>
#Requires -Version 7.0
[CmdletBinding(SupportsShouldProcess)]
param(
    [string] $SiteName        = 'PassReset',
    [string] $AppPoolName     = 'PassResetPool',
    [string] $PhysicalPath    = 'C:\inetpub\PassReset',
    [string] $PublishFolder   = '',
    [int]    $HttpsPort       = 443,
    [int]    $HttpPort        = 80,
    [string] $CertThumbprint  = '',
    [switch] $AllowSelfSignedCertificate = $true,
    [string]       $AppPoolIdentity = '',
    [SecureString] $AppPoolPassword = $null,

    [SecureString] $LdapPassword        = $null,
    [SecureString] $SmtpPassword        = $null,
    [SecureString] $RecaptchaPrivateKey  = $null,

    [ValidateSet('Merge','Review','None','Diff')]
    [string] $ConfigSync = '',   # empty -> resolved post-upgrade-detection: prompt if interactive, 'Merge' if -Force, 'None' if fresh install

    [switch] $Force,

    # STAB-002: explicit reconfigure trigger (same-version re-runs auto-detect this).
    [switch] $Reconfigure,

    # STAB-019: bypass post-deploy /api/health + /api/password verification (air-gapped hosts only).
    # Default $false — verification runs by default, including under -Force (D-06/D-07).
    [switch] $SkipHealthCheck = $false,

    [ValidateSet('prompt','yes','no')]
    [string] $InstallDependencies = 'prompt',

    [switch] $SkipDependencyCheck,

    [ValidateSet('IIS','Service','Console')]
    [string] $HostingMode,

    # Service mode: identity
    [string] $ServiceAccount = 'NT SERVICE\PassReset',
    [securestring] $ServicePassword,

    # Service mode: cert alternative to -CertThumbprint (mutually exclusive)
    [string] $PfxPath,
    [securestring] $PfxPassword
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ─── Helpers ──────────────────────────────────────────────────────────────────

function Write-Step  { param([string]$Msg) Write-Host "`n[>>] $Msg" -ForegroundColor Cyan }
function Write-Ok    { param([string]$Msg) Write-Host "  [OK] $Msg" -ForegroundColor Green }
function Write-Warn  { param([string]$Msg) Write-Host "  [!!] $Msg" -ForegroundColor Yellow }

# WR-01: Track sites we stopped during port-80 conflict resolution so we can
# restart them if the install later aborts. Initialised outside strict-mode
# gates so Restore-StoppedForeignSites can always read it.
$script:StoppedForeignSites = @()

# #127: the IIS seam (New-IisServerManagerAdapter), set by the main flow after
# Initialize-IIS. Restore-StoppedForeignSites restarts foreign sites through it.
$script:Iis = $null

function Restore-StoppedForeignSites {
    if (-not $script:IISAvailable) { return }
    if (-not $script:StoppedForeignSites -or $script:StoppedForeignSites.Count -eq 0) { return }
    foreach ($s in $script:StoppedForeignSites) {
        try {
            if (& $script:Iis.SiteExists $s) { & $script:Iis.StartSite $s }
            Write-Ok "Restarted foreign site '$s' after abort"
        }
        catch {
            Write-Warn "Could not restart '$s' — restart manually via IIS Manager"
        }
    }
    $script:StoppedForeignSites = @()
}

function Abort       { param([string]$Msg) Restore-StoppedForeignSites; Write-Host "`n[ERR] $Msg`n" -ForegroundColor Red; exit 1 }

# ─── IIS via Microsoft.Web.Administration.ServerManager (STAB-023) ──────────────
# These helpers wrap the .NET ServerManager API. They MUST NOT be called at module
# load time (only inside functions or the main flow below the PASSRESET_TEST_MODE
# return) so the Pester suite can dot-source the script on hosts without IIS.

function Get-PassResetServerManager {
    <# Returns a fresh, live ServerManager handle reading current applicationHost.config.
       After CommitChanges() a handle is stale — callers must obtain a new one for the
       next independent operation. Requires Initialize-IIS to have loaded the assembly.
       Note: the [OutputType] attribute's type is resolved at CALL time, not at
       function-definition/parse time, so the Pester suite can dot-source this script on
       hosts without the Microsoft.Web.Administration assembly. Every caller guards on
       $script:IISAvailable first, and Initialize-IIS loads the assembly before any call —
       do NOT convert this to a parse-time `using assembly`, which would break the
       no-IIS test host. #>
    [OutputType([Microsoft.Web.Administration.ServerManager])]
    param()
    return [Microsoft.Web.Administration.ServerManager]::new()
}

function Test-IisAppPoolExists {
    param([Parameter(Mandatory)] [string] $Name)
    if (-not $script:IISAvailable) { return $false }
    $sm = Get-PassResetServerManager
    try   { return $null -ne $sm.ApplicationPools[$Name] }
    finally { $sm.Dispose() }
}

function Test-IisSiteExists {
    param([Parameter(Mandatory)] [string] $Name)
    if (-not $script:IISAvailable) { return $false }
    $sm = Get-PassResetServerManager
    try   { return $null -ne $sm.Sites[$Name] }
    finally { $sm.Dispose() }
}

# ─── IIS seam (#127) ──────────────────────────────────────────────────────────
# Every IIS change the main flow makes goes through one seam: an object whose
# properties are scriptblocks, invoked as `& $Iis.<Operation> <args>`. Two adapters
# implement it: New-IisServerManagerAdapter (below — real IIS via the
# Microsoft.Web.Administration ServerManager API) and the in-memory fake in
# Install-PassReset.Tests.ps1. Scriptblocks rather than script methods so an
# exception reaches the step unwrapped and $_.Exception.Message reads as before.
# The step executors (Invoke-IisAppPoolStep, Invoke-IisSiteStep, ...) take the
# Install Plan and drive IIS only through this seam.
#
# Operations (arguments -> result):
#   PoolExists(name) / SiteExists(name)              -> [bool]
#   GetPoolState(name) / GetSiteState(name)          -> 'Started' | 'Stopped' | ... | 'Missing'
#   GetPoolIdentity(name)                            -> $null | { IdentityType; UserName (SpecificUser only) }
#   GetSiteBindings(site)                            -> @({ Protocol; BindingInformation })
#   StartPool / StopPool / StartSite / StopSite(name) -> throws if missing or IIS refuses
#   ConfigurePool(name, identity)                    -> { Created }; identity is
#       @{ Mode = 'SpecificUser'; UserName; Password = [SecureString] } |
#       @{ Mode = 'ApplicationPoolIdentity' } | @{ Mode = 'Preserve' }
#   CreateSite(name, physicalPath, port, pool) / UpdateSite(name, physicalPath, pool)
#   SetHttpsBinding(site, port, certHash)            -> replaces any https binding on port
#   RemoveHttpBindings(site)                         -> [int] removed
#   EnsureHttpBinding(site, port)                    -> $true added | $false already present
#   SetPoolEnvVar(pool, name, secureValue)           -> 'Set' | 'AlreadySet' | 'PoolMissing'
#   RemoveSiteAndPool(site, pool)                    -> stops + removes both (Service migration)

function New-IisServerManagerAdapter {
    <#
    .SYNOPSIS
    The real-IIS adapter for the IIS seam: each operation opens a fresh ServerManager
    handle (Get-PassResetServerManager), does exactly the calls the installer made
    inline before #127, commits where it did, and disposes the handle. Building the
    adapter touches nothing; IIS is only read when an operation runs, so this is safe
    to call on hosts without IIS (Initialize-IIS must have loaded the assembly before
    any operation runs).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    return [pscustomobject]@{
        PoolExists = {
            param([string] $Name)
            $sm = Get-PassResetServerManager
            try   { return $null -ne $sm.ApplicationPools[$Name] }
            finally { $sm.Dispose() }
        }
        SiteExists = {
            param([string] $Name)
            $sm = Get-PassResetServerManager
            try   { return $null -ne $sm.Sites[$Name] }
            finally { $sm.Dispose() }
        }
        GetPoolState = {
            param([string] $Name)
            $sm = Get-PassResetServerManager
            try {
                $pool = $sm.ApplicationPools[$Name]
                if ($null -ne $pool) { return [string]$pool.State } else { return 'Missing' }
            } finally { $sm.Dispose() }
        }
        GetSiteState = {
            param([string] $Name)
            $sm = Get-PassResetServerManager
            try {
                $site = $sm.Sites[$Name]
                if ($null -ne $site) { return [string]$site.State } else { return 'Missing' }
            } finally { $sm.Dispose() }
        }
        GetPoolIdentity = {
            # STAB-023: .ProcessModel.IdentityType is a real enum and .UserName a real string
            # on the live object. NEVER read .Password (write-only).
            param([string] $Name)
            $sm = Get-PassResetServerManager
            try {
                $pool = $sm.ApplicationPools[$Name]
                if ($null -eq $pool) { return $null }
                $identityType = [string]$pool.ProcessModel.IdentityType
                $userName     = if ($identityType -eq 'SpecificUser') { [string]$pool.ProcessModel.UserName } else { $null }
                return [pscustomobject]@{ IdentityType = $identityType; UserName = $userName }
            } finally { $sm.Dispose() }
        }
        GetSiteBindings = {
            # Snapshot into plain pscustomobjects; .Protocol / .BindingInformation are real
            # .NET properties on the live binding (no WinPSCompat proxy).
            param([string] $SiteName)
            $sm = Get-PassResetServerManager
            try {
                $site = $sm.Sites[$SiteName]
                if ($null -eq $site) { return @() }
                return @($site.Bindings | ForEach-Object {
                    [pscustomobject]@{ Protocol = $_.Protocol; BindingInformation = $_.BindingInformation }
                })
            } finally { $sm.Dispose() }
        }
        # .Start()/.Stop() act immediately on the live object (no CommitChanges).
        StartPool = {
            param([string] $Name)
            $sm = Get-PassResetServerManager
            try   { $sm.ApplicationPools[$Name].Start() | Out-Null }
            finally { $sm.Dispose() }
        }
        StopPool = {
            param([string] $Name)
            $sm = Get-PassResetServerManager
            try   { $sm.ApplicationPools[$Name].Stop() | Out-Null }
            finally { $sm.Dispose() }
        }
        StartSite = {
            param([string] $Name)
            $sm = Get-PassResetServerManager
            try   { $sm.Sites[$Name].Start() | Out-Null }
            finally { $sm.Dispose() }
        }
        StopSite = {
            param([string] $Name)
            $sm = Get-PassResetServerManager
            try   { $sm.Sites[$Name].Stop() | Out-Null }
            finally { $sm.Dispose() }
        }
        ConfigurePool = {
            # STAB-023: one live handle, every mutation batched, one CommitChanges().
            param([string] $Name, [hashtable] $Identity)
            $sm = Get-PassResetServerManager
            try {
                $created = $false
                $pool = $sm.ApplicationPools[$Name]
                if ($null -eq $pool) {
                    $pool    = $sm.ApplicationPools.Add($Name)
                    $created = $true
                }

                # No managed code — ASP.NET Core runs in-process via the hosting module.
                $pool.ManagedRuntimeVersion  = ''
                $pool.Enable32BitAppOnWin64  = $false
                $pool.StartMode              = [Microsoft.Web.Administration.StartMode]::AlwaysRunning
                $pool.AutoStart              = $true

                # BUG-003: 'Preserve' leaves identityType / userName / password untouched.
                # NEVER read or round-trip processModel.password — it is write-only.
                switch ($Identity.Mode) {
                    'SpecificUser' {
                        $bstr          = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($Identity.Password)
                        $plainPassword = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
                        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
                        $pool.ProcessModel.IdentityType = [Microsoft.Web.Administration.ProcessModelIdentityType]::SpecificUser
                        $pool.ProcessModel.UserName     = $Identity.UserName
                        $pool.ProcessModel.Password     = $plainPassword
                        $plainPassword = $null
                    }
                    'ApplicationPoolIdentity' {
                        $pool.ProcessModel.IdentityType = [Microsoft.Web.Administration.ProcessModelIdentityType]::ApplicationPoolIdentity
                    }
                }

                $sm.CommitChanges()
                return [pscustomobject]@{ Created = $created }
            } finally { $sm.Dispose() }
        }
        CreateSite = {
            # Use the unambiguous SiteCollection.Add(string name, string physicalPath, int port)
            # overload — NOT a 3-string form (which does not exist). Passing ("*:port:",
            # physicalPath) made PowerShell bind physicalPath to the int 'port' parameter and
            # throw "Cannot convert ... to type System.Int32" (STAB-026). The int cast pins the
            # correct overload. This creates the site, its root application, root vdir, and the
            # *:port: http binding in one call.
            param([string] $Name, [string] $PhysicalPath, [int] $Port, [string] $AppPoolName)
            $sm = Get-PassResetServerManager
            try {
                $site = $sm.Sites.Add($Name, $PhysicalPath, [int]$Port)
                $site.Applications['/'].ApplicationPoolName = $AppPoolName
                $sm.CommitChanges()
            } finally { $sm.Dispose() }
        }
        UpdateSite = {
            # Upgrade path: point the root application at our pool and the root vdir at the
            # (possibly new) physical path. .Applications['/'] / .VirtualDirectories['/'] are
            # live indexers on the ServerManager object — no WinPSCompat proxy to lose them.
            param([string] $Name, [string] $PhysicalPath, [string] $AppPoolName)
            $sm = Get-PassResetServerManager
            try {
                $site    = $sm.Sites[$Name]
                $rootApp = $site.Applications['/']
                $rootApp.ApplicationPoolName = $AppPoolName
                $rootApp.VirtualDirectories['/'].PhysicalPath = $PhysicalPath
                $sm.CommitChanges()
            } finally { $sm.Dispose() }
        }
        SetHttpsBinding = {
            # Remove any existing https binding on $Port, then add a new one bound to the
            # cert. The SSL overload takes the cert HASH (byte[] from GetCertHash()), NOT the
            # thumbprint string, plus the store name ('My').
            param([string] $SiteName, [int] $Port, [byte[]] $CertHash)
            $sm = Get-PassResetServerManager
            try {
                $site = $sm.Sites[$SiteName]
                $toRemove = @($site.Bindings | Where-Object {
                    $_.Protocol -eq 'https' -and $_.BindingInformation -match ":${Port}:"
                })
                foreach ($b in $toRemove) { $site.Bindings.Remove($b) }

                $newHttps = $site.Bindings.Add("*:${Port}:", $CertHash, 'My')
                $newHttps.Protocol = 'https'
                $sm.CommitChanges()
            } finally { $sm.Dispose() }
        }
        RemoveHttpBindings = {
            param([string] $SiteName)
            $sm = Get-PassResetServerManager
            try {
                $site = $sm.Sites[$SiteName]
                $httpBindings = @($site.Bindings | Where-Object { $_.Protocol -eq 'http' })
                foreach ($b in $httpBindings) { $site.Bindings.Remove($b) }
                if ($httpBindings.Count -gt 0) {
                    $sm.CommitChanges()
                }
                return $httpBindings.Count
            } finally { $sm.Dispose() }
        }
        EnsureHttpBinding = {
            param([string] $SiteName, [int] $Port)
            $sm = Get-PassResetServerManager
            try {
                $site = $sm.Sites[$SiteName]
                $existingHttp = @($site.Bindings | Where-Object {
                    $_.Protocol -eq 'http' -and $_.BindingInformation -match ":${Port}:"
                })
                if ($existingHttp.Count -eq 0) {
                    $newHttp = $site.Bindings.Add("*:${Port}:", 'http')
                    $newHttp.Protocol = 'http'
                    $sm.CommitChanges()
                    return $true
                }
                return $false
            } finally { $sm.Dispose() }
        }
        SetPoolEnvVar = {
            # Mutate the pool's environmentVariables collection on the live object, then
            # CommitChanges() once. Idempotent: an existing same-named entry is never
            # overwritten (secrets).
            param([string] $PoolName, [string] $VarName, [SecureString] $SecureValue)
            $sm = Get-PassResetServerManager
            try {
                $pool = $sm.ApplicationPools[$PoolName]
                if ($null -eq $pool) { return 'PoolMissing' }

                $coll = $pool.GetCollection('environmentVariables')
                foreach ($ev in $coll) {
                    if ([string]$ev.GetAttributeValue('name') -eq $VarName) { return 'AlreadySet' }
                }

                $bstr  = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureValue)
                $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
                [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)

                $element = $coll.CreateElement('add')
                $element['name']  = $VarName
                $element['value'] = $plain
                $coll.Add($element) | Out-Null

                $plain = $null
                $sm.CommitChanges()
                return 'Set'
            } finally { $sm.Dispose() }
        }
        RemoveSiteAndPool = {
            # Service-mode migration: stop + remove the site and pool, commit once.
            param([string] $SiteName, [string] $PoolName)
            $sm = Get-PassResetServerManager
            try {
                $site = $sm.Sites[$SiteName]
                if ($null -ne $site) {
                    if ($site.State -eq [Microsoft.Web.Administration.ObjectState]::Started) {
                        try { $site.Stop() | Out-Null } catch { }
                    }
                    $sm.Sites.Remove($site)
                }
                $pool = $sm.ApplicationPools[$PoolName]
                if ($null -ne $pool) {
                    $sm.ApplicationPools.Remove($pool)
                }
                $sm.CommitChanges()
            } finally { $sm.Dispose() }
        }
    }
}

function Resolve-DependencyAction {
    <#
        STAB-006: decide how to handle a missing prerequisite without prompting in
        non-interactive contexts. -Force implies auto-install (safe CI behavior).
    #>
    param(
        [ValidateSet('prompt','yes','no')]
        [string] $InstallDependencies = 'prompt',
        [bool]   $Force
    )
    if ($Force)                          { return 'install' }
    switch ($InstallDependencies) {
        'yes'    { return 'install' }
        'no'     { return 'abort' }
        default  { return 'prompt' }
    }
}

function Test-DismRebootPending {
    <# STAB-006: DISM exit 3010 = success but a reboot is required to complete. #>
    param([int[]] $ExitCodes)
    return [bool]($ExitCodes | Where-Object { $_ -eq 3010 })
}

function Get-HostingBundleDiagnostic {
    <# STAB-006: structured "what is missing" message for the .NET Hosting Bundle. #>
    param([string] $InstalledVersion)
    if (-not $InstalledVersion) {
        return 'Missing: ASP.NET Core 10.0 Hosting Bundle (not detected in HKLM registry: SOFTWARE\dotnet\Setup\InstalledVersions\x64\sharedhost).'
    }
    if ($InstalledVersion -notmatch '^10\.') {
        return "Found incompatible .NET Hosting Bundle: $InstalledVersion - required: 10.0.0 or later."
    }
    return $null
}

function Get-DoneBannerMessage {
    <#
        STAB-002: choose the Done-banner verb. A backup is created for ANY existing
        install, so $BackupPath alone cannot distinguish upgrade from reconfigure.
        Reconfigure (same incoming version) only counts when an existing install
        was present (i.e. a backup exists).
    #>
    param(
        [string]  $BackupPath,
        [bool]    $IsReconfigure
    )
    if (-not $BackupPath)  { return 'PassReset installed successfully.' }
    if ($IsReconfigure)    { return 'PassReset reconfigured successfully.' }
    return 'PassReset upgraded successfully.'
}

function Resolve-HealthHostHeader {
    <#
        STAB-019: derive the host the post-deploy health check should target from an
        IIS binding's BindingInformation ("*:port:hostname"). A wildcard/empty host
        means "all hostnames" - fall back to the machine name so the loopback request
        actually resolves.
    #>
    param(
        [string] $BindingInformation,
        [string] $Fallback
    )
    if ([string]::IsNullOrWhiteSpace($BindingInformation)) { return $Fallback }
    $parts = $BindingInformation -split ':'
    $hostName = if ($parts.Count -ge 3) { $parts[2] } else { '' }
    if ([string]::IsNullOrWhiteSpace($hostName)) { return $Fallback }
    return $hostName
}

function Test-HealthResponseHealthy {
    <#
        STAB-019: a 200 is necessary but not sufficient - the /api/health aggregate
        'status' must be 'healthy'. Unparseable bodies fail closed.
    #>
    param([string] $HealthJson)
    try {
        $obj = $HealthJson | ConvertFrom-Json -ErrorAction Stop
        return ($obj.status -eq 'healthy')
    } catch {
        return $false
    }
}

function Get-HealthFailureDiagnostics {
    <# STAB-019: actionable multi-line pointer block printed on health-check failure. #>
    param(
        [string] $BaseUrl,
        [string] $LogsPath
    )
    return @"
Post-deploy health check failed for $BaseUrl.

Troubleshooting:
  1. Logs: inspect $LogsPath for ASP.NET Core startup and request errors.
  2. Event Viewer -> Windows Logs -> Application, Source 'PassReset' (ID 1001) for config/startup failures.
  3. App pool: open IIS Manager and confirm the PassReset app pool is Started (not stopped on a crash).
  4. Binding: confirm the site's host header and port match $BaseUrl (mismatch -> connection refused / 404).
  5. Common causes: wrong app-pool identity, occupied port, HTTPS cert not bound, appsettings.Production.json schema errors.
"@
}

function Invoke-PostDeployVerification {
    <#
        STAB-019/STAB-024 (#126): probe a freshly deployed PassReset until it answers
        healthy, or give up. Each attempt waits 2s, then GETs $BaseUrl/api/health and
        every -AdditionalPaths entry. An attempt succeeds only when every response is
        200 AND the /api/health aggregate status is 'healthy' (Test-HealthResponseHealthy).
        A request that throws (refused, timeout, unknown host, non-2xx under
        Invoke-WebRequest -ErrorAction Stop) writes "Attempt n/max: <message>" as a
        warning and the next attempt runs.
        STAB-028: this is a health probe, not a certificate-trust test, so an https
        base URL skips certificate validation (the probe host can differ from the
        cert's CN/SAN).
        -HttpInvoker is the seam for tests: param([string] $Uri, [hashtable] $RequestArgs),
        returns an object with StatusCode and Content. Default: Invoke-WebRequest.
        Never exits: returns Ok, Attempts and the last /api/health response (LastHealth),
        and the caller reports and exits.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $BaseUrl,
        [string[]]    $AdditionalPaths = @(),
        [int]         $MaxAttempts     = 10,
        [scriptblock] $HttpInvoker     = { param([string] $Uri, [hashtable] $RequestArgs) Invoke-WebRequest -Uri $Uri @RequestArgs }
    )

    $reqArgs = @{ UseBasicParsing = $true; TimeoutSec = 5; ErrorAction = 'Stop' }
    if ($BaseUrl -like 'https://*') { $reqArgs.SkipCertificateCheck = $true }

    $attempt    = 0
    $ok         = $false
    $lastHealth = $null
    do {
        Start-Sleep -Seconds 2
        $attempt++
        try {
            $lastHealth = & $HttpInvoker "$BaseUrl/api/health" $reqArgs
            $allOk = $true
            foreach ($path in $AdditionalPaths) {
                $resp = & $HttpInvoker "$BaseUrl$path" $reqArgs
                if ($resp.StatusCode -ne 200) { $allOk = $false }
            }
            if ($lastHealth.StatusCode -eq 200 -and $allOk -and
                (Test-HealthResponseHealthy -HealthJson $lastHealth.Content)) {
                $ok = $true
            }
        } catch {
            Write-Warning ("Attempt {0}/{1}: {2}" -f $attempt, $MaxAttempts, $_.Exception.Message)
        }
    } while (-not $ok -and $attempt -lt $MaxAttempts)

    return [pscustomobject]@{ Ok = $ok; Attempts = $attempt; LastHealth = $lastHealth }
}

# STAB-016: validate that an HTTPS binding exists on the configured port. Pure function
# (takes a binding collection) so Pester can exercise it without a live IIS site. Returns
# a small object the caller uses to Write-Ok / Write-Warn (warn-not-block per D-13).
function Test-HttpsBinding {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] $Bindings,
        [Parameter(Mandatory)] [int] $HttpsPort
    )
    $hasHttps = $false
    foreach ($b in $Bindings) {
        if ($b.protocol -eq 'https' -and $b.bindingInformation -match ":${HttpsPort}:") {
            $hasHttps = $true
            break
        }
    }
    return [pscustomobject]@{ HasHttps = $hasHttps; HttpsPort = $HttpsPort }
}

# ─── Config Sync Helpers (plan 08-05 / STAB-010) ──────────────────────────────
# Schema-driven additive merge: walks appsettings.schema.json (NOT the template),
# enumerates every leaf key + default, and adds anything missing from the operator's
# live appsettings.Production.json. Never modifies existing values (D-13). Arrays
# are atomic (D-14). Obsolete keys (x-passreset-obsolete) are reported in Merge
# mode and prompted in Review mode. Key-path separator: ':' (ASP.NET Core IOptions
# convention, matches env-var PasswordChangeOptions__LdapPort notation).

function Get-SchemaKeyManifest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Schema,
        [string] $Prefix = ''
    )
    $entries = @()
    if ($null -eq $Schema) { return $entries }
    # Membership-guard the .properties access so Set-StrictMode -Version Latest does not throw
    # on object nodes that declare no 'properties' (e.g. { "type":"object", "additionalProperties":true }).
    if ($Schema.PSObject.Properties.Name -notcontains 'properties' -or $null -eq $Schema.properties) { return $entries }
    foreach ($prop in $Schema.properties.PSObject.Properties) {
        $name = $prop.Name
        $node = $prop.Value
        $path = if ($Prefix) { "${Prefix}:${name}" } else { $name }
        $hasProperties = $node.PSObject.Properties.Name -contains 'properties'
        # Membership-guard the .type access so Set-StrictMode -Version Latest does not throw on
        # nodes that omit 'type' (valid JSON Schema: $ref/allOf/oneOf/enum-only/const). A missing
        # type resolves to $null (-> not an object -> treated as a leaf, the safe default).
        $nodeType = if ($node.PSObject.Properties.Name -contains 'type') { $node.type } else { $null }
        $isObj = ($nodeType -eq 'object') -or $hasProperties
        if ($isObj) {
            # Recurse into nested object (don't emit a leaf for the object itself)
            $entries += Get-SchemaKeyManifest -Schema $node -Prefix $path
        } else {
            # Leaf: scalar OR array (arrays atomic per D-14)
            # Gate property access behind PSObject.Properties.Name -contains checks so that
            # Set-StrictMode -Version Latest (used by the installer) does not throw when a
            # schema node omits x-passreset-obsolete / x-passreset-obsolete-since / default.
            $isObsolete = $false
            if ($node.PSObject.Properties.Name -contains 'x-passreset-obsolete') {
                $isObsolete = ($node.'x-passreset-obsolete' -eq $true)
            }
            $obsoleteSince = $null
            if ($node.PSObject.Properties.Name -contains 'x-passreset-obsolete-since') {
                $obsoleteSince = $node.'x-passreset-obsolete-since'
            }
            $defaultValue = $null
            $hasDefault = $node.PSObject.Properties.Name -contains 'default'
            if ($hasDefault) {
                $defaultValue = $node.default
            }
            $entries += [PSCustomObject]@{
                Path           = $path
                Default        = $defaultValue
                HasDefault     = $hasDefault
                IsObsolete     = $isObsolete
                ObsoleteSince  = $obsoleteSince
                Type           = $nodeType
            }
        }
    }
    return $entries
}

function Get-LiveValueAtPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Config,
        [Parameter(Mandatory)] [string] $Path
    )
    $segments = $Path -split ':'
    $node = $Config
    foreach ($seg in $segments) {
        if ($null -eq $node -or -not ($node -is [PSCustomObject])) {
            return @{ Exists = $false; Value = $null }
        }
        $prop = $node.PSObject.Properties[$seg]
        if ($null -eq $prop) {
            return @{ Exists = $false; Value = $null }
        }
        $node = $prop.Value
    }
    return @{ Exists = $true; Value = $node }
}

function Set-LiveValueAtPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Config,
        [Parameter(Mandatory)] [string] $Path,
        $Value
    )
    $segments = $Path -split ':'
    $node = $Config
    for ($i = 0; $i -lt $segments.Length - 1; $i++) {
        $seg = $segments[$i]
        $prop = $node.PSObject.Properties[$seg]
        if ($null -eq $prop) {
            # Create intermediate object
            $node | Add-Member -NotePropertyName $seg -NotePropertyValue ([PSCustomObject]@{})
            $prop = $node.PSObject.Properties[$seg]
        } elseif (-not ($prop.Value -is [PSCustomObject])) {
            # Existing scalar where we expected object; cannot proceed (don't overwrite operator value)
            throw "Cannot create nested key at '$Path' - intermediate '$seg' exists as a non-object value."
        }
        $node = $prop.Value
    }
    $leaf = $segments[-1]
    if ($null -ne $node.PSObject.Properties[$leaf]) {
        # Per D-09/D-13: never modify existing values.
        # Indexer form is StrictMode-safe on a freshly-created empty parent
        # object, where '.PSObject.Properties.Name' would throw.
        return $false
    }
    $node | Add-Member -NotePropertyName $leaf -NotePropertyValue $Value
    return $true
}

function Remove-LiveValueAtPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Config,
        [Parameter(Mandatory)] [string] $Path
    )
    $segments = $Path -split ':'
    $node = $Config
    for ($i = 0; $i -lt $segments.Length - 1; $i++) {
        $seg = $segments[$i]
        $prop = $node.PSObject.Properties[$seg]
        if ($null -eq $prop -or -not ($prop.Value -is [PSCustomObject])) { return $false }
        $node = $prop.Value
    }
    $leaf = $segments[-1]
    if ($null -eq $node.PSObject.Properties[$leaf]) { return $false }
    $node.PSObject.Properties.Remove($leaf)
    return $true
}

function Sync-AppSettingsAgainstSchema {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $SchemaPath,
        [Parameter(Mandatory)] [string] $ConfigPath,
        [Parameter(Mandatory)] [ValidateSet('Merge','Review','None','Diff')] [string] $Mode,
        [string] $LogPath = ''
    )
    if ($Mode -eq 'None') {
        Write-Ok 'Config sync skipped (-ConfigSync None)'
        return
    }
    if (-not (Test-Path $SchemaPath)) {
        Write-Warn "Schema file not found at $SchemaPath - cannot sync."
        return
    }
    if (-not (Test-Path $ConfigPath)) {
        Write-Warn "Live config not found at $ConfigPath - nothing to sync."
        return
    }

    $schema = Get-Content $SchemaPath -Raw | ConvertFrom-Json
    $live   = Get-Content $ConfigPath -Raw | ConvertFrom-Json

    $manifest = Get-SchemaKeyManifest -Schema $schema
    $additions = @()
    $obsoleteFound = @()
    $modified = $false
    $removedCount = 0
    $isDryRun     = ($Mode -eq 'Diff')

    if (-not $LogPath) {
        $stamp   = Get-Date -Format 'yyyyMMdd-HHmmss'
        $base    = [IO.Path]::Combine([IO.Path]::GetDirectoryName($ConfigPath),
                       [IO.Path]::GetFileNameWithoutExtension($ConfigPath))
        $LogPath = "${base}_sync-${stamp}.log"
    }
    function script:Add-SyncLog { param([string]$Line) Add-Content -Path $LogPath -Value "$(Get-Date -Format o)  $Line" -Encoding UTF8 }
    Add-SyncLog "Config sync started: mode=$Mode, config=$ConfigPath"

    foreach ($entry in $manifest) {
        $look = Get-LiveValueAtPath -Config $live -Path $entry.Path
        if ($entry.IsObsolete) {
            if ($look.Exists) {
                $obsoleteFound += $entry
                if ($Mode -eq 'Review') {
                    $reply = Read-Host "  Remove obsolete key '$($entry.Path)' (no longer used as of v$($entry.ObsoleteSince))? [Y/N]"
                    if ($reply -match '^[Yy]') {
                        if (Remove-LiveValueAtPath -Config $live -Path $entry.Path) {
                            $modified = $true
                            $removedCount++
                            Write-Ok "  - Removed obsolete: $($entry.Path)"
                            Add-SyncLog "REMOVE  $($entry.Path)"
                        }
                    }
                } else {
                    # Merge mode: report only, never remove (D-11 safe default)
                    Write-Warn "Obsolete: $($entry.Path) - no longer used as of v$($entry.ObsoleteSince). Safe to remove."
                }
            }
            continue
        }
        if (-not $look.Exists) {
            if (-not $entry.HasDefault) {
                # No default in schema -> can't auto-add; warn so operator knows.
                Write-Warn "Missing key '$($entry.Path)' has no default in schema; not added (operator must set manually)."
                continue
            }
            if ($isDryRun) {
                # Diff (dry-run): record what WOULD be added; never prompt, never mutate.
                $additions += $entry
                Write-Ok "  would add $($entry.Path) = $($entry.Default)"
                Add-SyncLog "WOULD-ADD  $($entry.Path) = $($entry.Default)"
                continue
            }
            if ($Mode -eq 'Review') {
                $defaultDisplay = if ($entry.Default -is [array]) { '[' + (($entry.Default | ForEach-Object { "`"$_`"" }) -join ',') + ']' } else { "$($entry.Default)" }
                $reply = Read-Host "  Add '$($entry.Path)' with default = $defaultDisplay? [Y/N] [Y]"
                if ($reply -and $reply -notmatch '^[Yy]' -and $reply -notmatch '^$') { continue }
            }
            try {
                if (Set-LiveValueAtPath -Config $live -Path $entry.Path -Value $entry.Default) {
                    $modified = $true
                    $additions += $entry
                    Write-Ok "  + $($entry.Path) = $($entry.Default)"
                    Add-SyncLog "ADD  $($entry.Path) = $($entry.Default)"
                }
            } catch {
                Write-Warn "Could not add '$($entry.Path)': $($_.Exception.Message)"
            }
        }
    }

    if ($isDryRun) {
        Write-Ok "Dry-run (-ConfigSync Diff): $($additions.Count) key(s) would be added, $($obsoleteFound.Count) obsolete key(s) present. No file written."
        Write-Ok "Sync log: $LogPath"
        return
    }

    if ($modified) {
        $backupPath = "${ConfigPath}_$(Get-Date -Format 'yyyyMMdd-HHmmss').bak"
        Copy-Item -Path $ConfigPath -Destination $backupPath -Force
        Write-Ok "Backup before sync: $backupPath"
        Add-SyncLog "BACKUP  $backupPath"
        $live | ConvertTo-Json -Depth 32 | Set-Content -Path $ConfigPath -Encoding UTF8 -NoNewline
        Write-Ok "Sync summary: $($additions.Count) added, $removedCount removed. Wrote $ConfigPath"
        Write-Ok "Sync log: $LogPath"
        Add-SyncLog "Sync summary: $($additions.Count) added, $removedCount removed."
    } else {
        Write-Ok 'Config is in sync with schema; no changes written.'
        Add-SyncLog 'No changes.'
    }

    if ($obsoleteFound.Count -gt 0 -and $Mode -eq 'Merge') {
        Write-Warn "$($obsoleteFound.Count) obsolete key(s) reported above. Re-run with -ConfigSync Review to remove interactively."
    }
}

# ─── Install Plan (#125) ──────────────────────────────────────────────────────
# The main flow's decisions live in one pure resolver: installer parameters plus the
# detected machine state go in, the Install Plan comes out. The main flow detects
# state, calls Resolve-InstallPlan, and acts on the plan; it does not decide inline.

function Resolve-InstallPlan {
    <#
    .SYNOPSIS
    Pure Install Plan resolver: no I/O, no prompts, same input -> same plan.

    .DESCRIPTION
    Decides hosting mode, fresh install vs upgrade / reconfigure / downgrade, config
    sync mode, the site's HTTP port (and what to do about a port-80 conflict), and
    which certificate backs HTTPS plus what happens to the HTTP binding.

    A decision that needs the operator comes back pending, and the main flow asks at
    the point it always asked:
      HostingMode = $null       -> prompt, offering HostingModeDefault
      ConfigSyncMode = 'Prompt' -> Read-ConfigSyncChoice
      HttpPortConflict = 'Prompt' -> stop the conflicting sites / alternate port / abort

    The main flow resolves early with only DefaultSiteExists (hosting mode and the
    Service-mode certificate run before the admin check, and reading IIS config needs
    admin), then again with the full state from Get-InstallMachineState. A State key
    that is absent counts as not detected (false / $null).

    Parameters keys: HostingMode, Force, Reconfigure, ConfigSync, HttpPort,
      CertThumbprint, PfxPath, AllowSelfSignedCertificate.
    State keys: DefaultSiteExists (site 'PassReset'), SiteExists, PoolExists,
      LiveConfigExists, CurrentVersion, IncomingVersion, InputRedirected,
      Port80ConflictSites, AlternateHttpPort.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [hashtable] $Parameters,
        [Parameter(Mandatory)] [hashtable] $State
    )

    $force = [bool]$Parameters['Force']

    # ── Hosting mode: explicit, else the operator picks (IIS offered when a PassReset site exists).
    $hostingMode        = if ($Parameters['HostingMode']) { [string]$Parameters['HostingMode'] } else { $null }
    $hostingModeDefault = if ($State['DefaultSiteExists']) { 'IIS' } else { $null }

    # ── Fresh install vs upgrade (STAB-002). Only an existing site makes an upgrade,
    # reconfigure or downgrade; -Reconfigure is ignored on a fresh install so the file
    # mirror still runs.
    $siteExists    = [bool]$State['SiteExists']
    $isReconfigure = $false
    $isDowngrade   = $false
    if ($siteExists) {
        if ($Parameters['Reconfigure']) { $isReconfigure = $true }
        $parsedCurrent  = $null
        $parsedIncoming = $null
        if ([version]::TryParse([string]$State['CurrentVersion'],  [ref]$parsedCurrent) -and
            [version]::TryParse([string]$State['IncomingVersion'], [ref]$parsedIncoming)) {
            if     ($parsedIncoming -lt $parsedCurrent) { $isDowngrade   = $true }
            elseif ($parsedIncoming -eq $parsedCurrent) { $isReconfigure = $true }
        }
    }
    $installKind = if (-not $siteExists) { 'Fresh' }
                   elseif ($isDowngrade)  { 'Downgrade' }
                   elseif ($isReconfigure) { 'Reconfigure' }
                   else { 'Upgrade' }

    # ── Config sync mode (STAB-010/011, #24). An existing IIS site OR a live
    # appsettings.Production.json means upgrade, so Service/Console upgrades sync too.
    $isUpgrade   = $siteExists -or [bool]$State['LiveConfigExists']
    $interactive = -not $force -and -not [bool]$State['InputRedirected']
    $configSync  = if ($Parameters['ConfigSync']) { [string]$Parameters['ConfigSync'] }
                   elseif ($force)             { 'Merge' }
                   elseif (-not $isUpgrade)    { 'None' }    # fresh install: template copied verbatim
                   elseif (-not $interactive)  { 'Merge' }   # unattended upgrade (Service/Console/CI): safe additive
                   else                        { 'Prompt' }

    # ── HTTP port (STAB-001). -HttpPort 0 means HTTPS-only, but the site is still
    # created on :80 first. Port 80 is checked on a fresh install only (an upgrade keeps
    # its binding); -Force never stops a foreign site (D-02), it takes the alternate port.
    $httpPortParam = if ($null -ne $Parameters['HttpPort']) { [int]$Parameters['HttpPort'] } else { 80 }
    $httpPort      = if ($httpPortParam -gt 0) { $httpPortParam } else { 80 }
    $conflictSites = @(if ($State['Port80ConflictSites']) { $State['Port80ConflictSites'] | Sort-Object -Unique })
    $portConflict  = if ($siteExists -or $httpPort -ne 80) { 'NotChecked' }
                     elseif ($conflictSites.Count -eq 0)   { 'Free' }
                     elseif ($force)                        { 'UseAlternate' }
                     else                                   { 'Prompt' }

    # ── Certificate. IIS and Service fall back to a self-signed cert unless
    # -AllowSelfSignedCertificate:$false; only Service takes a PFX; Console never
    # generates one. UseHttps = a thumbprint will be in hand.
    $thumbprint = [string]$Parameters['CertThumbprint']
    $pfxPath    = [string]$Parameters['PfxPath']
    $allowSelf  = [bool]$Parameters['AllowSelfSignedCertificate']
    $certError  = $null
    $certificate = switch ($hostingMode) {
        'Service' {
            if ($thumbprint -and $pfxPath) {
                $certError = 'Specify either -CertThumbprint or -PfxPath, not both.'
                'None'
            }
            elseif ($thumbprint) { 'Thumbprint' }
            elseif ($pfxPath)    { 'Pfx' }
            elseif ($allowSelf)  { 'SelfSigned' }
            else {
                $certError = "Service mode requires -CertThumbprint or -PfxPath (self-signed fallback disabled by -AllowSelfSignedCertificate:`$false)."
                'None'
            }
        }
        'IIS' {
            if     ($thumbprint)                  { 'Thumbprint' }
            elseif (-not $pfxPath -and $allowSelf) { 'SelfSigned' }
            else                                   { 'None' }
        }
        default {
            if ($thumbprint) { 'Thumbprint' } else { 'None' }
        }
    }
    $useHttps    = $certificate -in @('Thumbprint', 'SelfSigned')
    # HTTP binding once HTTPS is bound: kept for the HTTP->HTTPS redirect, or removed
    # entirely when the operator passed -HttpPort 0 (HTTPS-only).
    $httpBinding = if (-not $useHttps)        { 'None' }
                   elseif ($httpPortParam -le 0) { 'Remove' }
                   else                       { 'Ensure' }

    return [pscustomobject]@{
        HostingMode         = $hostingMode
        HostingModeDefault  = $hostingModeDefault
        InstallKind         = $installKind
        ExistingSite        = $siteExists
        ExistingPool        = [bool]$State['PoolExists']
        IsReconfigure       = $isReconfigure
        IsDowngrade         = $isDowngrade
        ConfirmUpgrade      = $siteExists -and -not $force
        Backup              = $siteExists
        MirrorFiles         = -not $isReconfigure
        ValidateLiveConfig  = $siteExists -and [bool]$State['LiveConfigExists']
        ConfigSyncMode      = $configSync
        HttpPort            = $httpPort
        HttpPortConflict    = $portConflict
        Port80ConflictSites = $conflictSites
        AlternateHttpPort   = $State['AlternateHttpPort']
        Certificate         = $certificate
        CertificateError    = $certError
        UseHttps            = $useHttps
        HttpBinding         = $httpBinding
    }
}

function Read-ConfigSyncChoice {
    <# Interactive half of config-sync resolution: asked when the Install Plan's
       ConfigSyncMode is 'Prompt' (interactive upgrade without -ConfigSync). #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $reply = Read-Host '  Config sync: [M]erge additions / [R]eview each / [D]ry-run diff / [S]kip? [M]'
    switch -Regex ($reply) {
        '^[Rr]' { 'Review' }
        '^[Dd]' { 'Diff' }
        '^[Ss]' { 'None' }
        default { 'Merge' }
    }
}

function Get-InstallMachineState {
    <#
    .SYNOPSIS
    Detects what Resolve-InstallPlan needs from this machine. Read-only.

    .DESCRIPTION
    Reads IIS (existing site / pool, sites holding port 80), the deployed and incoming
    PassReset.Web.exe versions, the live appsettings.Production.json, and whether
    stdin is redirected. Reading IIS config needs admin, so call it after the admin
    check. The port-80 scan runs in IIS mode only; the 8080-8090 alternate-port scan
    only when port 80 is taken.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)] [string] $SiteName,
        [Parameter(Mandatory)] [string] $AppPoolName,
        [Parameter(Mandatory)] [string] $PhysicalPath,
        [Parameter(Mandatory)] [string] $WebExe,
        [Parameter(Mandatory)] [string] $HostingMode
    )

    $deployedExe = Join-Path $PhysicalPath 'PassReset.Web.exe'
    $state = @{
        PoolExists          = Test-IisAppPoolExists -Name $AppPoolName
        SiteExists          = Test-IisSiteExists    -Name $SiteName
        LiveConfigExists    = Test-Path (Join-Path $PhysicalPath 'appsettings.Production.json')
        CurrentVersion      = if (Test-Path $deployedExe) { (Get-Item $deployedExe).VersionInfo.FileVersion -replace '\.0$' } else { 'unknown' }
        IncomingVersion     = if (Test-Path $WebExe) { (Get-Item $WebExe).VersionInfo.FileVersion -replace '\.0$' } else { $null }
        InputRedirected     = [System.Console]::IsInputRedirected
        Port80ConflictSites = @()
        AlternateHttpPort   = $null
    }

    if ($HostingMode -eq 'IIS' -and $script:IISAvailable) {
        # STAB-023: enumerate all sites' live bindings via ServerManager. .Protocol and
        # .BindingInformation are real .NET properties (no WinPSCompat deserialization).
        $conflictSites = @()
        $smScan = Get-PassResetServerManager
        try {
            foreach ($scanSite in $smScan.Sites) {
                if ($scanSite.Name -eq $SiteName) { continue }
                foreach ($b in $scanSite.Bindings) {
                    if ($b.Protocol -eq 'http' -and $b.BindingInformation -match ':80:') {
                        $conflictSites += $scanSite.Name
                        break
                    }
                }
            }
        } finally { $smScan.Dispose() }
        $state.Port80ConflictSites = $conflictSites

        if ($conflictSites.Count -gt 0) {
            foreach ($p in 8080..8090) {
                if (-not (Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction SilentlyContinue)) {
                    $state.AlternateHttpPort = $p; break
                }
            }
        }
    }

    return $state
}

# ─── Schema Drift Check (plan 08-06 / STAB-012) ───────────────────────────────
# Purely diagnostic check run AFTER sync. Reads the schema (D-17) as the
# authoritative source for required keys and ALWAYS runs on upgrade (D-18)
# rather than silently skipping when the live config happens to parse. Never
# mutates the file - reports missing required keys, obsolete keys still
# present, and (informationally) unknown top-level keys. Reuses the
# Get-SchemaKeyManifest / Get-LiveValueAtPath helpers from plan 08-05.

function Test-AppSettingsSchemaDrift {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $SchemaPath,
        [Parameter(Mandatory)] [string] $ConfigPath
    )
    if (-not (Test-Path $SchemaPath)) {
        Write-Warn "Schema not found at $SchemaPath - drift check skipped."
        return [PSCustomObject]@{ Missing = @(); Obsolete = @(); Unknown = @(); Skipped = $true }
    }
    if (-not (Test-Path $ConfigPath)) {
        Write-Warn "Live config not found at $ConfigPath - drift check skipped."
        return [PSCustomObject]@{ Missing = @(); Obsolete = @(); Unknown = @(); Skipped = $true }
    }

    # Intentionally NO try/catch around parsing: D-18 forbids silently skipping
    # when live config parses OK (the old bug). If JSON parsing fails here, the
    # 08-04 pre-flight should have caught it first; if it didn't, surface the
    # exception so the operator sees the problem.
    $schema = Get-Content $SchemaPath -Raw | ConvertFrom-Json
    $live   = Get-Content $ConfigPath -Raw | ConvertFrom-Json

    $manifest = Get-SchemaKeyManifest -Schema $schema

    $missing  = @()
    $obsolete = @()
    foreach ($entry in $manifest) {
        $look = Get-LiveValueAtPath -Config $live -Path $entry.Path
        if ($entry.IsObsolete) {
            if ($look.Exists) { $obsolete += $entry }
        } elseif (-not $look.Exists) {
            $missing += $entry
        }
    }

    # Unknown top-level keys (informational only - schema allows additionalProperties: true)
    $schemaTopKeys = @()
    if ($schema.properties) {
        $schemaTopKeys = @($schema.properties.PSObject.Properties.Name)
    }
    $liveTopKeys = @($live.PSObject.Properties.Name)
    $unknown = @($liveTopKeys | Where-Object { $schemaTopKeys -notcontains $_ })

    return [PSCustomObject]@{
        Missing  = $missing
        Obsolete = $obsolete
        Unknown  = $unknown
        Skipped  = $false
    }
}

function Test-HostingModeValue {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $HostingMode)
    # Uses PowerShell's ValidateSet attribute indirectly via a stub with the same set.
    $valid = @('IIS','Service','Console')
    if ($valid -notcontains $HostingMode) {
        throw "HostingMode '$HostingMode' is not valid. Expected one of: $($valid -join ', ')."
    }
    return $true
}

function Get-HostingModeInteractive {
    [CmdletBinding()]
    param(
        [Parameter()] [string] $Default  # 'IIS' on upgrade of IIS-hosted install; $null on fresh
    )
    $prompt = if ($Default) {
        "Hosting mode? [I]IS / [S]ervice / [C]onsole (default: $Default)"
    } else {
        "Hosting mode? [I]IS / [S]ervice / [C]onsole"
    }
    while ($true) {
        $choice = Read-Host $prompt
        if (-not $choice -and $Default) { return $Default }
        switch -Regex ($choice) {
            '^[Ii]' { return 'IIS' }
            '^[Ss]' { return 'Service' }
            '^[Cc]' { return 'Console' }
            default { Write-Host "Please answer I, S, or C." -ForegroundColor Yellow }
        }
    }
}

function Resolve-HttpsCertificate {
    <#
    .SYNOPSIS
    Resolves a cert in Service mode: either a thumbprint in LocalMachine\My or a PFX file path.
    Returns $null if neither is usable.
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [string] $Thumbprint,
        [Parameter()] [string] $PfxPath,
        [Parameter()] [securestring] $PfxPassword
    )

    if ($Thumbprint) {
        $cert = Get-ChildItem -Path "Cert:\LocalMachine\My" |
            Where-Object Thumbprint -eq ($Thumbprint -replace '\s','').ToUpperInvariant() |
            Select-Object -First 1
        if (-not $cert) {
            Write-Warning "Certificate with thumbprint '$Thumbprint' not found in Cert:\LocalMachine\My."
            return $null
        }
        if ($cert.NotAfter -lt (Get-Date)) {
            Write-Warning "Certificate '$($cert.Subject)' expired on $($cert.NotAfter)."
            return $null
        }
        return $cert
    }

    if ($PfxPath) {
        if (-not (Test-Path $PfxPath)) {
            Write-Warning "PFX file '$PfxPath' does not exist."
            return $null
        }
        try {
            $cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($PfxPath, $PfxPassword)
            return $cert
        } catch {
            Write-Warning "Could not open PFX at '$PfxPath': $_"
            return $null
        }
    }

    return $null
}

function Get-OrCreateSelfSignedCertificate {
    <#
    .SYNOPSIS
    Returns the thumbprint of the auto-generated PassReset self-signed cert,
    reusing an existing one if present and not expired, otherwise creating fresh.

    .DESCRIPTION
    Looked up by FriendlyName = 'PassReset Self-Signed (auto-generated)' in
    Cert:\LocalMachine\My. If a non-expired match exists, its thumbprint is
    returned. Otherwise a new cert is created with:
      Subject     : CN=<COMPUTERNAME>
      DnsName     : <COMPUTERNAME>, <COMPUTERNAME>.<USERDNSDOMAIN> (if joined), localhost
      KeyLength   : 2048
      HashAlgorithm: SHA256
      NotAfter    : now + 2 years
      KeyUsage    : DigitalSignature, KeyEncipherment (defaults)
      EKU         : Server Authentication (default)

    Emits a Write-Warn banner on fresh generation.

    Returns the cert thumbprint as a [string] (uppercase hex, no spaces).
    #>
    # TODO: remove auto-generated self-signed cert — see Uninstall-PassReset.ps1
    [CmdletBinding()]
    param()

    $friendlyName = 'PassReset Self-Signed (auto-generated)'
    $storePath    = 'Cert:\LocalMachine\My'

    # Reuse existing, non-expired match.
    $existing = Get-ChildItem -Path $storePath -ErrorAction SilentlyContinue |
        Where-Object { $_.FriendlyName -eq $friendlyName -and $_.NotAfter -gt (Get-Date) } |
        Sort-Object NotAfter -Descending |
        Select-Object -First 1

    if ($existing) {
        Write-Ok "Reusing existing self-signed certificate: $($existing.Subject) (expires $($existing.NotAfter.ToString('yyyy-MM-dd')))"
        return $existing.Thumbprint
    }

    # Build DNS SAN list.
    $computerName = $env:COMPUTERNAME
    if ([string]::IsNullOrWhiteSpace($computerName)) { $computerName = 'PassReset' }
    $dnsNames = @($computerName, 'localhost')
    if ($env:USERDNSDOMAIN) {
        $dnsNames = @($computerName, "$computerName.$($env:USERDNSDOMAIN)", 'localhost')
    }
    $dnsNames = $dnsNames | Select-Object -Unique

    $cert = New-SelfSignedCertificate `
        -Subject             "CN=$computerName" `
        -DnsName             $dnsNames `
        -CertStoreLocation   $storePath `
        -KeyAlgorithm        RSA `
        -KeyLength           2048 `
        -HashAlgorithm       SHA256 `
        -NotAfter            ((Get-Date).AddYears(2)) `
        -FriendlyName        $friendlyName `
        -KeyExportPolicy     Exportable `
        -ErrorAction         Stop

    Write-Warn ''
    Write-Warn '======================================================'
    Write-Warn '  Auto-generated self-signed certificate:'
    Write-Warn "    Subject    : $($cert.Subject)"
    Write-Warn "    Thumbprint : $($cert.Thumbprint)"
    Write-Warn "    SANs       : $($dnsNames -join ', ')"
    Write-Warn "    Valid until: $($cert.NotAfter.ToString('yyyy-MM-dd'))"
    Write-Warn ''
    Write-Warn '  Browsers will show the site as untrusted because this cert'
    Write-Warn '  is not signed by a trusted CA. For lab / intranet use only.'
    Write-Warn ''
    Write-Warn '  To trust it on this machine (dev boxes only):'
    Write-Warn "    `$c = Get-Item 'Cert:\LocalMachine\My\$($cert.Thumbprint)'"
    Write-Warn "    Export-Certificate -Cert `$c -FilePath `"`$env:TEMP\passreset.cer`" | Out-Null"
    Write-Warn "    Import-Certificate -FilePath `"`$env:TEMP\passreset.cer`" -CertStoreLocation Cert:\LocalMachine\Root"
    Write-Warn ''
    Write-Warn '  For production, supply your own cert via -CertThumbprint or -PfxPath.'
    Write-Warn '======================================================'
    Write-Warn ''

    return $cert.Thumbprint
}

function Initialize-IIS {
    <#
    .SYNOPSIS
    Loads the Microsoft.Web.Administration.dll assembly (the ServerManager .NET API)
    in-process via Add-Type. STAB-023: this replaces Import-Module of IISAdministration /
    WebAdministration, which on PS 7 hosts route through the WinPSCompat implicit-remoting
    session and return inert Deserialized.* config objects that fail to bind to the config
    cmdlets. A plain .NET assembly loads in-process under CoreCLR — no module, no cmdlets,
    no WinPSCompat, no deserialization — so it works on every host regardless of edition.
    Sets $script:IISAvailable / $script:IISLoadError. Never aborts — callers that strictly
    require IIS management must check the flag themselves (e.g. after hosting-mode resolution).
    #>
    [CmdletBinding()]
    param()

    $script:IISAvailable = $false
    $script:IISLoadError = $null

    # The assembly ships with the IIS management stack and lives in the inetsrv folder
    # whenever IIS is installed. Add-Type throws if the file is missing (IIS not installed)
    # or cannot be loaded — that is the IISAvailable=$false signal.
    $mwaPath = Join-Path $env:windir 'system32\inetsrv\Microsoft.Web.Administration.dll'
    try {
        Add-Type -Path $mwaPath -ErrorAction Stop
    } catch {
        $script:IISLoadError = "Microsoft.Web.Administration.dll could not be loaded from '$mwaPath' — " +
            "is the IIS management console / Web Server (IIS) role installed? Underlying error: $($_.Exception.Message)"
        return
    }

    $script:IISAvailable = $true
}

function Test-PortFree {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int] $Port,
        [Parameter()] [string] $OwnedByIisSite  # if a site is bound to this port and matches, treat as free (will be torn down)
    )

    $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    if (-not $conn) { return $true }

    # Hook point for IIS-site-owned bindings during migration.
    # Without WebAdministration loaded we can't tell if an IIS site owns this port. Fall through to process-owner detection — safer than assuming the port is free.
    if ($OwnedByIisSite -and $script:IISAvailable) {
        # ServerManager: read the foreign site's live bindings; .BindingInformation is a
        # real .NET property ("*:port:host").
        $sm = Get-PassResetServerManager
        try {
            $ownerSite = $sm.Sites[$OwnedByIisSite]
            if ($null -ne $ownerSite) {
                foreach ($b in $ownerSite.Bindings) {
                    if ($b.BindingInformation -match ":${Port}:") {
                        Write-Verbose "Port $Port is bound by IIS site '$OwnedByIisSite' — will be freed at teardown."
                        return $true
                    }
                }
            }
        } finally { $sm.Dispose() }
    }

    $owningPid = $conn[0].OwningProcess
    $proc = Get-Process -Id $owningPid -ErrorAction SilentlyContinue
    Write-Warning "Port $Port is bound by process $owningPid ($($proc.ProcessName))."
    return $false
}

function Test-ServiceModePreflight {
    <#
    .SYNOPSIS
    Runs all Service-mode preconditions. Returns $true only if every check passes.
    On failure, writes a clear Write-Warning for each failed check and returns $false.
    Does NOT touch IIS or create services.
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [string] $CertThumbprint,
        [Parameter()] [string] $PfxPath,
        [Parameter()] [securestring] $PfxPassword,
        [Parameter()] [int] $Port = 443,
        [Parameter()] [string] $ServiceAccount = 'NT SERVICE\PassReset',
        [Parameter()] [string] $MigrateFromIisSite  # optional: existing site name being torn down
    )

    $ok = $true

    if (-not (Resolve-HttpsCertificate -Thumbprint $CertThumbprint -PfxPath $PfxPath -PfxPassword $PfxPassword)) {
        Write-Warning "Cert preflight failed."
        $ok = $false
    }

    if (-not (Test-PortFree -Port $Port -OwnedByIisSite $MigrateFromIisSite)) {
        Write-Warning "Port $Port preflight failed."
        $ok = $false
    }

    # Service account: virtual accounts are always valid; domain accounts we trust the installer's
    # caller to pass correctly. We could do an LDAP probe here but won't in this phase.
    if (-not $ServiceAccount) {
        Write-Warning "ServiceAccount preflight failed (empty)."
        $ok = $false
    }

    return $ok
}

function Install-AsWindowsService {
    <#
    .SYNOPSIS
    Registers PassReset as a Windows Service. Assumes files are already copied to $BinaryPath
    and preflight has passed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $BinaryPath,    # e.g. "C:\Program Files\PassReset\PassReset.Web.exe"
        [Parameter()] [string] $ServiceAccount = 'NT SERVICE\PassReset',
        [Parameter()] [securestring] $ServicePassword,  # domain-account installs only
        [Parameter()] [string] $ServiceName = 'PassReset',
        [Parameter()] [string] $DisplayName = 'PassReset Password Reset Portal',
        [Parameter()] [string] $Description = 'Self-service Active Directory password reset portal.'
    )

    # Stop + remove an existing service with the same name (idempotent).
    $existing = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($existing) {
        if ($existing.Status -eq 'Running') { Stop-Service -Name $ServiceName -Force }
        $scOutput = sc.exe delete $ServiceName 2>&1
        if ($LASTEXITCODE -ne 0) {
            Abort @"
Failed to remove the existing '$ServiceName' Windows Service (sc.exe exit code $LASTEXITCODE).

If the exit code is 1072 ('marked for deletion'), a previous installation's
service handle is still open. Close any Services.msc window, Event Viewer, or
other management tool that may be inspecting this service — or reboot — and
then re-run this installer.

sc.exe output:
$scOutput
"@
        }
        Start-Sleep -Seconds 2
    }

    $newServiceArgs = @{
        Name           = $ServiceName
        BinaryPathName = "`"$BinaryPath`""
        DisplayName    = $DisplayName
        Description    = $Description
        StartupType    = 'AutomaticDelayedStart'
    }
    if ($ServicePassword) {
        $newServiceArgs.Credential = [pscredential]::new($ServiceAccount, $ServicePassword)
    }
    # Virtual accounts (NT SERVICE\*) are created by SCM without a password.

    New-Service @newServiceArgs | Out-Null
    Write-Host "Service '$ServiceName' registered. Startup: AutomaticDelayedStart. Identity: $ServiceAccount." -ForegroundColor Green

    Start-Service -Name $ServiceName
    Write-Host "Service '$ServiceName' started." -ForegroundColor Green
}

# ─── IIS step executors (#127) ───────────────────────────────────────────────
# Each step takes the Install Plan and drives IIS only through the IIS seam ($Iis),
# so Pester runs them against the in-memory fake. Prompts, log lines and Abort/exit
# behaviour are the ones the main flow had inline before.

function Stop-PassResetIisForUpgrade {
    <# Stop the existing pool/site before copying so locked files are released. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Plan,
        [Parameter(Mandatory)] $Iis,
        [Parameter(Mandatory)] [string] $SiteName,
        [Parameter(Mandatory)] [string] $AppPoolName
    )
    if ($Plan.ExistingPool -and (& $Iis.GetPoolState $AppPoolName) -eq 'Started') {
        try { & $Iis.StopPool $AppPoolName; Write-Ok "Stopped app pool $AppPoolName" }
        catch { Write-Warn "Could not stop app pool ${AppPoolName}: $($_.Exception.Message)" }
    }
    if ($Plan.ExistingSite -and (& $Iis.GetSiteState $SiteName) -eq 'Started') {
        try { & $Iis.StopSite $SiteName; Write-Ok "Stopped site $SiteName" }
        catch { Write-Warn "Could not stop site ${SiteName}: $($_.Exception.Message)" }
    }
}

function Invoke-IisAppPoolStep {
    <#
    .SYNOPSIS
    Section 4: create or update the app pool and settle its identity (BUG-003).
    Returns the identity found on the existing pool (ExistingIdentityType /
    ExistingIdentity) — the NTFS step grants rights to that principal.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] $Plan,
        [Parameter(Mandatory)] $Iis,
        [Parameter(Mandatory)] [string] $AppPoolName,
        [string]       $AppPoolIdentity = '',
        [SecureString] $AppPoolPassword = $null
    )

    # BUG-003: Capture existing AppPool identity BEFORE any provisioning so we can preserve it on upgrade.
    $existingIdentityType = $null
    $existingIdentity     = $null
    if ($Plan.ExistingPool) {
        try {
            $current = & $Iis.GetPoolIdentity $AppPoolName
            if ($null -ne $current) {
                $existingIdentityType = $current.IdentityType
                $existingIdentity     = $current.UserName
            }
        } catch {
            Write-Warning "Could not read existing AppPool identity: $($_.Exception.Message). Will fall through to default handling."
        }
    }

    # BUG-003: Four-branch identity resolution.
    if ($AppPoolIdentity) {
        # Explicit operator override — current behaviour preserved.
        if (-not $AppPoolPassword) {
            # Before #127 a new pool was added to the (never committed) ServerManager handle
            # and announced before this check aborted. Nothing is created; the line is kept so
            # the output stays the same.
            if (-not $Plan.ExistingPool) { Write-Ok "Created app pool $AppPoolName" }
            Abort 'AppPoolPassword must be supplied when AppPoolIdentity is set. Use: -AppPoolPassword (Read-Host ''App pool password'' -AsSecureString)'
        }
        $identity        = @{ Mode = 'SpecificUser'; UserName = $AppPoolIdentity; Password = $AppPoolPassword }
        $identityMessage = "App pool identity: $AppPoolIdentity (explicit override)"
    }
    elseif ($Plan.ExistingPool -and $existingIdentityType -eq 'SpecificUser') {
        # Preserve existing service account on upgrade — DO NOT touch identityType, userName, or password.
        $identity        = @{ Mode = 'Preserve' }
        $identityMessage = "App pool identity preserved: $existingIdentity (use -AppPoolIdentity to override)"
    }
    elseif ($Plan.ExistingPool) {
        # Existing built-in identity (ApplicationPoolIdentity / NetworkService / LocalService / LocalSystem) — leave untouched on upgrade.
        $identity        = @{ Mode = 'Preserve' }
        $identityMessage = "App pool identity preserved: $existingIdentityType"
    }
    else {
        # Fresh install, no override → default to ApplicationPoolIdentity.
        $identity        = @{ Mode = 'ApplicationPoolIdentity' }
        $identityMessage = 'App pool identity: ApplicationPoolIdentity (new pool default)'
    }

    $result = & $Iis.ConfigurePool $AppPoolName $identity
    if ($result.Created) { Write-Ok "Created app pool $AppPoolName" }
    Write-Ok $identityMessage

    return [pscustomobject]@{
        ExistingIdentityType = $existingIdentityType
        ExistingIdentity     = $existingIdentity
    }
}

function Invoke-IisHttpPortStep {
    <#
    .SYNOPSIS
    STAB-001: settle the site's HTTP port before the site is created. Acts on the
    Install Plan's HttpPortConflict: 'NotChecked' (upgrade or a non-80 port), 'Free',
    'UseAlternate' (-Force never stops a foreign site, D-02), or 'Prompt' (stop the
    conflicting sites / alternate port / abort). Returns the selected port.
    Stopping a foreign site honours -WhatIf/-Confirm: the installer's $WhatIfPreference /
    $ConfirmPreference flow into this function's ShouldProcess.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)] $Plan,
        [Parameter(Mandatory)] $Iis
    )

    $selectedHttpPort = $Plan.HttpPort
    if ($Plan.HttpPortConflict -ne 'NotChecked') {
        Write-Step 'Checking port 80 availability'
        $conflictSites = $Plan.Port80ConflictSites
        if ($Plan.HttpPortConflict -ne 'Free') {
            Write-Warn "Port 80 is already bound by: $($conflictSites -join ', ')"

            if ($Plan.HttpPortConflict -eq 'Prompt') {
                Write-Host ''
                Write-Host '  Choose how to proceed:' -ForegroundColor Yellow
                Write-Host '    [1] Stop the conflicting site(s) and bind PassReset to port 80' -ForegroundColor Yellow
                Write-Host '    [2] Use an alternate HTTP port (8080-8090, first free)' -ForegroundColor Yellow
                Write-Host '    [3] Abort installation' -ForegroundColor Yellow
                $choice = Read-Host '  Selection [1/2/3]'
                switch ($choice) {
                    '1' {
                        foreach ($s in $conflictSites) {
                            if ($PSCmdlet.ShouldProcess("IIS site $s", 'Stop')) {
                                if (& $Iis.SiteExists $s) { & $Iis.StopSite $s }
                                $script:StoppedForeignSites += $s
                                Write-Ok "Stopped site '$s'"
                            }
                        }
                        $selectedHttpPort = 80
                    }
                    '2' {
                        $selectedHttpPort = $Plan.AlternateHttpPort
                        if (-not $selectedHttpPort) {
                            Abort 'Ports 80 and 8080-8090 are all in use. Free a port and re-run.'
                        }
                        Write-Ok "Using alternate HTTP port $selectedHttpPort"
                    }
                    default {
                        Write-Host "`n  Cancelled." -ForegroundColor Yellow; exit 0
                    }
                }
            } else {
                # -Force: never silently stop another site (D-02). Use the alternate port.
                $selectedHttpPort = $Plan.AlternateHttpPort
                if (-not $selectedHttpPort) {
                    Abort '-Force: ports 80 and 8080-8090 all in use; aborting rather than stopping a foreign site.'
                }
                Write-Ok "-Force specified - port 80 in use, defaulting to alternate port $selectedHttpPort"
            }
        } else {
            Write-Ok 'Port 80 is free'
        }
    }
    return $selectedHttpPort
}

function Invoke-IisSiteStep {
    <# Section 5: create the site (fresh install) or repoint it (upgrade). #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Plan,
        [Parameter(Mandatory)] $Iis,
        [Parameter(Mandatory)] [string] $SiteName,
        [Parameter(Mandatory)] [string] $PhysicalPath,
        [Parameter(Mandatory)] [string] $AppPoolName,
        [Parameter(Mandatory)] [int]    $HttpPort
    )
    if (-not $Plan.ExistingSite) {
        & $Iis.CreateSite $SiteName $PhysicalPath $HttpPort $AppPoolName
        Write-Ok "Created site $SiteName (HTTP :$HttpPort placeholder)"
    } else {
        & $Iis.UpdateSite $SiteName $PhysicalPath $AppPoolName
        Write-Ok "Updated site $SiteName"
    }
}

function Invoke-IisBindingStep {
    <#
    .SYNOPSIS
    Section 5: HTTPS binding from the certificate, then the HTTP binding per the
    Install Plan — kept on the selected port for the HTTP->HTTPS redirect ('Ensure',
    STAB-001: the resolved port, never the raw -HttpPort) or removed for HTTPS-only
    ('Remove', -HttpPort 0). -Certificate is the cert found in LocalMachine\My for
    -CertThumbprint ($null when not found).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Plan,
        [Parameter(Mandatory)] $Iis,
        [Parameter(Mandatory)] [string] $SiteName,
        [Parameter(Mandatory)] [int]    $HttpsPort,
        [Parameter(Mandatory)] [int]    $HttpPort,
        $Certificate = $null,
        [string] $CertThumbprint = ''
    )

    if ($Plan.UseHttps) {
        if (-not $Certificate) {
            Write-Warn "Certificate with thumbprint $CertThumbprint not found in LocalMachine\My — skipping HTTPS binding."
        } else {
            & $Iis.SetHttpsBinding $SiteName $HttpsPort ([byte[]]$Certificate.GetCertHash())
            Write-Ok "HTTPS binding configured on port $HttpsPort"
        }
    } else {
        Write-Warn 'No certificate thumbprint supplied — HTTPS binding not configured. Add it manually or re-run with -CertThumbprint.'
    }

    # HTTP binding — keep for HTTP→HTTPS redirect unless operator explicitly passes -HttpPort 0
    if ($Plan.HttpBinding -eq 'Remove') {
        $removed = & $Iis.RemoveHttpBindings $SiteName
        if ($removed -gt 0) {
            Write-Ok 'Removed HTTP binding (HTTPS-only mode: -HttpPort 0)'
        }
    } elseif ($Plan.HttpBinding -eq 'Ensure') {
        # Ensure the HTTP binding exists on the site's *resolved* port so ASP.NET Core
        # UseHttpsRedirection() can receive and redirect plain-HTTP requests.
        if (& $Iis.EnsureHttpBinding $SiteName $HttpPort) {
            Write-Ok "HTTP :$HttpPort binding retained for HTTP→HTTPS redirect"
        } else {
            Write-Ok "HTTP :$HttpPort binding present (HTTP→HTTPS redirect active)"
        }
    }
}

function Start-PassResetPoolAndSite {
    <#
    Section 9: start the pool and site, give the worker 3s to start (or crash), then
    throw unless both report Started. .Start() throws if already started/transitioning
    — tolerated (verbose only).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Iis,
        [Parameter(Mandatory)] [string] $AppPoolName,
        [Parameter(Mandatory)] [string] $SiteName
    )
    if (& $Iis.PoolExists $AppPoolName) { try { & $Iis.StartPool $AppPoolName } catch { Write-Verbose "Pool start: $($_.Exception.Message)" } }
    if (& $Iis.SiteExists $SiteName)    { try { & $Iis.StartSite $SiteName }    catch { Write-Verbose "Site start: $($_.Exception.Message)" } }

    Start-Sleep -Seconds 3
    $poolStateAfter = & $Iis.GetPoolState $AppPoolName
    $siteStateAfter = & $Iis.GetSiteState $SiteName
    if ($poolStateAfter -ne 'Started' -or $siteStateAfter -ne 'Started') {
        throw "Pool state: $poolStateAfter, Site state: $siteStateAfter — expected Started"
    }
}

function Set-PoolEnvVar {
    <# Section 8: store a secret as an app pool environment variable via the IIS seam.
       Idempotent: an existing same-named entry is never overwritten. #>
    param(
        [string]       $PoolName,
        [string]       $VarName,
        [SecureString] $SecureValue,
        [Parameter(Mandatory)] $Iis
    )
    $outcome = & $Iis.SetPoolEnvVar $PoolName $VarName $SecureValue
    switch ($outcome) {
        'PoolMissing' { Write-Warn "App pool $PoolName not found — cannot set $VarName" }
        'AlreadySet'  { Write-Warn "$VarName already set on $PoolName — not overwriting" }
        default       { Write-Ok "$VarName → $PoolName environment" }
    }
}

# Pester test mode: dot-source the script to import functions without executing the install flow.
if ($env:PASSRESET_TEST_MODE -eq '1') {
    return
}

# Load the IIS management assembly early — both hosting-mode resolution (existing-site
# detection) and Test-PortFree depend on it. Best-effort at this stage: we don't yet know
# whether the operator wants IIS mode. Strict IIS requirement is re-checked
# after $HostingMode is resolved below.
Initialize-IIS
$script:Iis = New-IisServerManagerAdapter
if (-not $script:IISAvailable) {
    Write-Warn "IIS management assembly not loaded — IIS-related checks (existing site detection, IIS-owned port bindings) will be skipped."
}

# ─── Install Plan inputs (#125) ──────────────────────────────────────────────
# The installer parameters the Install Plan decides from. Kept as passed (e.g. an
# auto-generated self-signed thumbprint is NOT written back here) — the plan already
# says where the certificate comes from.
$planParameters = @{
    HostingMode                = $HostingMode
    Force                      = [bool]$Force
    Reconfigure                = [bool]$Reconfigure
    ConfigSync                 = $ConfigSync
    HttpPort                   = $HttpPort
    CertThumbprint             = $CertThumbprint
    PfxPath                    = $PfxPath
    AllowSelfSignedCertificate = [bool]$AllowSelfSignedCertificate
}
$machineState = @{}

# ─── Resolve hosting mode (prompt on fresh install, default on upgrade) ────
if (-not $HostingMode) {
    $machineState.DefaultSiteExists = Test-IisSiteExists -Name 'PassReset'
}
$plan = Resolve-InstallPlan -Parameters $planParameters -State $machineState
if (-not $plan.HostingMode) {
    $HostingMode = Get-HostingModeInteractive -Default $plan.HostingModeDefault
    $planParameters.HostingMode = $HostingMode
    $plan = Resolve-InstallPlan -Parameters $planParameters -State $machineState
}
Write-Host "Hosting mode: $HostingMode" -ForegroundColor Cyan

if ($HostingMode -eq 'IIS' -and -not $script:IISAvailable) {
    Abort @"
IIS hosting mode was selected, but the IIS management assembly
(Microsoft.Web.Administration.dll) could not be loaded. This installer
cannot configure AppPools or Sites without it.

Cause: IIS Management Scripts and Tools role is not installed on this host.

Fix: run as Administrator and enable the feature, then re-run this installer:
  dism.exe /online /enable-feature /featurename:IIS-ManagementScriptingTools /all

Underlying error: $($script:IISLoadError)
"@
}

if ($HostingMode -eq 'Service') {
    if ($plan.CertificateError) {
        throw $plan.CertificateError
    }
    if ($plan.Certificate -eq 'SelfSigned') {
        Write-Step 'No HTTPS cert supplied; generating self-signed cert for lab/intranet use'
        $CertThumbprint = Get-OrCreateSelfSignedCertificate
    }
}

# ─── 1. Prerequisites ─────────────────────────────────────────────────────────

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "This installer must be run as Administrator."
}

Write-Step 'Checking prerequisites'

# IIS prerequisites only apply when hosting under IIS. Service/Console modes
# run standalone and must not hard-fail (or invoke Get-WindowsFeature, which
# throws on workstation-class hosts without the Server-Manager RSAT).
if ($HostingMode -eq 'IIS' -and -not $SkipDependencyCheck) {
    # IIS
    if (-not (Get-Service -Name W3SVC -ErrorAction SilentlyContinue)) {
        Abort 'IIS (W3SVC) is not installed. Install the Web Server (IIS) role first.'
    }
    Write-Ok 'IIS is installed'

    # Required IIS features — valid on Windows Server 2019, 2022, and 2025.
    # Note: Web-ASPNET45 / Web-Asp-Net45 are .NET Framework 4.x features and are NOT
    # required for ASP.NET Core. They do not exist on Server 2019+ and must not be listed.
    # The ASP.NET Core Module is installed by the .NET Hosting Bundle (checked below).
    $requiredFeatures = @(
        'Web-Server',
        'Web-WebServer',
        'Web-Static-Content',
        'Web-Default-Doc',
        'Web-Http-Errors',
        'Web-Http-Logging',
        'Web-Filtering',
        'Web-Mgmt-Console'
    )

    $missing = $requiredFeatures | Where-Object {
        (Get-WindowsFeature -Name $_).InstallState -ne 'Installed'
    }

    if ($missing) {
        Write-Warn 'Missing IIS features detected:'
        $missing | ForEach-Object { Write-Host "    - $_" -ForegroundColor Yellow }

        $action = Resolve-DependencyAction -InstallDependencies $InstallDependencies -Force $Force.IsPresent
        if ($action -eq 'prompt') {
            $consent = Read-Host '  Install missing IIS features now via DISM? [Y/N]'
            $action  = if ($consent -match '^[Yy]') { 'install' } else { 'abort' }
        }
        if ($action -eq 'abort') {
            Write-Host ''
            Write-Host '  Missing IIS roles/features (not installed):' -ForegroundColor Yellow
            Write-Host '  To install manually, run as Administrator:' -ForegroundColor Yellow
            foreach ($f in $missing) {
                Write-Host "    dism /online /enable-feature /featurename:$f /all /norestart" -ForegroundColor Yellow
            }
            Write-Host ''
            exit 0
        }
        Write-Ok 'Installing missing IIS features via DISM'

        $dismExits = @()
        foreach ($f in $missing) {
            if ($PSCmdlet.ShouldProcess("IIS feature $f", 'Enable via DISM')) {
                $code = (Start-Process -FilePath dism.exe `
                    -ArgumentList @('/online','/enable-feature',"/featurename:$f",'/all','/norestart','/quiet') `
                    -Wait -PassThru -NoNewWindow).ExitCode
                $dismExits += $code
                # 3010 = success, reboot pending (Microsoft DISM convention)
                if ($code -ne 0 -and $code -ne 3010) {
                    Abort "DISM failed enabling $f (exit $code). Run: dism /online /get-featureinfo /featurename:$f"
                }
            }
        }
        Write-Ok 'IIS features enabled via DISM'

        # STAB-006: a reboot is required to complete feature install - do NOT proceed
        # to site/pool creation; the worker process would start without the roles present.
        if (Test-DismRebootPending -ExitCodes $dismExits) {
            Abort 'IIS feature installation requires a system reboot (DISM exit 3010). Reboot and re-run the installer.'
        }

        # STAB-006: re-validate after install; abort with an explicit list if anything is still missing.
        $stillMissing = $requiredFeatures | Where-Object {
            (Get-WindowsFeature -Name $_).InstallState -ne 'Installed'
        }
        if ($stillMissing) {
            Write-Warn 'These IIS features are still not installed after DISM:'
            $stillMissing | ForEach-Object { Write-Host "    - $_" -ForegroundColor Yellow }
            Abort 'Prerequisite IIS features could not be installed. Resolve manually and re-run.'
        }
        Write-Ok 'All required IIS features present (re-validated post-install)'
    } else {
        Write-Ok 'All required IIS features present'
    }
}

# .NET 10 Hosting Bundle
$hostingBundle = Get-ItemProperty `
    -Path 'HKLM:\SOFTWARE\dotnet\Setup\InstalledVersions\x64\sharedhost' `
    -ErrorAction SilentlyContinue

# Set-StrictMode -Version Latest is active (top of script): guard the .Version access so a
# $null $hostingBundle (registry key absent) does not throw on property dereference.
$bundleVer  = if ($hostingBundle) { $hostingBundle.Version } else { $null }
$bundleDiag = Get-HostingBundleDiagnostic -InstalledVersion $bundleVer
if (-not $SkipDependencyCheck -and $bundleDiag) {
    Write-Warn $bundleDiag
    Write-Host '  Required: ASP.NET Core 10.0 Runtime (Hosting Bundle)' -ForegroundColor Yellow
    Write-Host '  Download: https://dotnet.microsoft.com/download/dotnet/10.0' -ForegroundColor Yellow

    $action = Resolve-DependencyAction -InstallDependencies $InstallDependencies -Force $Force.IsPresent
    if ($action -eq 'prompt') {
        $consent = Read-Host '  Attempt automatic install via winget now? [Y/N]'
        $action  = if ($consent -match '^[Yy]') { 'install' } else { 'abort' }
    }
    if ($action -eq 'install' -and (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Ok 'Installing .NET 10 Hosting Bundle via winget'
        if ($PSCmdlet.ShouldProcess('.NET 10 Hosting Bundle', 'Install via winget')) {
            Start-Process -FilePath winget -ArgumentList @(
                'install','--id','Microsoft.DotNet.HostingBundle.10','-e',
                '--accept-source-agreements','--accept-package-agreements') -Wait -NoNewWindow
        }
        # STAB-006: re-query the registry; only proceed if a 10.x bundle is now present.
        $hostingBundle = Get-ItemProperty `
            -Path 'HKLM:\SOFTWARE\dotnet\Setup\InstalledVersions\x64\sharedhost' `
            -ErrorAction SilentlyContinue
        $bundleVer  = if ($hostingBundle) { $hostingBundle.Version } else { $null }
        $bundleDiag = Get-HostingBundleDiagnostic -InstalledVersion $bundleVer
        if ($bundleDiag) {
            Abort "$bundleDiag Re-run the installer after a successful Hosting Bundle install (a reboot may be required)."
        }
    } else {
        Write-Host '  Re-run this installer after the Hosting Bundle is installed.' -ForegroundColor Yellow
        exit 0
    }
}
$installedRuntime = $bundleVer
Write-Ok ".NET Hosting Bundle $installedRuntime detected"

# Windows Event Log source (D-07 runtime half from plan 08-03).
# Registered by the installer once on fresh install so that the ASP.NET Core host's
# EventLog.WriteEntry("PassReset", ...) calls at startup actually surface in Event Viewer.
Write-Step 'Ensuring Windows Event Log source PassReset is registered'
try {
    if (-not [System.Diagnostics.EventLog]::SourceExists('PassReset')) {
        # PS 7 dropped New-EventLog — use the .NET API directly. Requires admin (script declares #Requires -RunAsAdministrator).
        [System.Diagnostics.EventLog]::CreateEventSource('PassReset', 'Application')
        Write-Ok "Registered Event Log source 'PassReset' under 'Application' log"
    } else {
        Write-Ok "Event Log source 'PassReset' already registered"
    }
} catch {
    Write-Warn "Could not register Event Log source 'PassReset': $($_.Exception.Message)"
    Write-Warn 'Startup validation failures will not appear in Event Viewer until source is registered.'
    # Do NOT Abort — install can proceed; runtime EventLog.WriteEntry will silently swallow.
}

# ─── 2. Resolve publish folder ────────────────────────────────────────────────

Write-Step 'Resolving publish output'

if (-not $PublishFolder) {
    $scriptDir     = Split-Path -Parent $MyInvocation.MyCommand.Path
    $PublishFolder = Join-Path $scriptDir 'publish'
}

if (-not (Test-Path $PublishFolder)) {
    Abort "Publish folder not found: $PublishFolder`nRun: dotnet publish src\PassReset.Web -c Release -o deploy\publish"
}

$webExe = Join-Path $PublishFolder 'PassReset.Web.exe'
if (-not (Test-Path $webExe)) {
    Abort "PassReset.Web.exe not found in $PublishFolder. Ensure you ran dotnet publish first."
}
Write-Ok "Publish folder: $PublishFolder"

# ─── 3. Create deployment folder ──────────────────────────────────────────────

Write-Step "Deploying to $PhysicalPath"

if (-not (Test-Path $PhysicalPath)) {
    New-Item -ItemType Directory -Path $PhysicalPath -Force | Out-Null
    Write-Ok "Created $PhysicalPath"
}

# Resolve the Data Protection key ring path up front so the Done summary can
# reference it in all hosting modes. Program.cs uses AppContext.BaseDirectory/keys
# as the default regardless of hosting mode (IIS / Service / Console), so every
# mode needs this directory — the IIS block also performs ACL hardening on it.
$keysPath = Join-Path $PhysicalPath 'keys'

# BRAND DIR — upgrade-safe, never remove on upgrade per FEAT-001 / D-Branding.
# Owned by the operator: contains logo, favicon, and other assets served via /brand/*.
$brandPath = Join-Path $env:ProgramData 'PassReset\brand'
if (-not (Test-Path $brandPath)) {
    New-Item -ItemType Directory -Path $brandPath -Force | Out-Null
    Write-Ok "Created brand directory $brandPath"
} else {
    Write-Ok "Preserving existing brand directory $brandPath"
}

# ─── Detect machine state, resolve the Install Plan (#125) ────────────────────
# The IIS management assembly is loaded earlier by Initialize-IIS. Detection runs
# mode-agnostically (upgrade detection needs the existing site for all modes); the
# Test-Iis* helpers short-circuit to $false when IIS is unavailable.
$detectedState = Get-InstallMachineState -SiteName $SiteName -AppPoolName $AppPoolName `
    -PhysicalPath $PhysicalPath -WebExe $webExe -HostingMode $HostingMode
foreach ($key in $detectedState.Keys) { $machineState[$key] = $detectedState[$key] }
$plan = Resolve-InstallPlan -Parameters $planParameters -State $machineState

# ─── Upgrade detection ────────────────────────────────────────────────────────

if ($plan.ExistingSite) {
    # STAB-002: the plan decides upgrade / reconfigure / downgrade (Resolve-InstallPlan).
    Write-Host ''
    Write-Host '  [!!] Existing PassReset installation detected.' -ForegroundColor Yellow
    Write-Host "       Installed : v$($machineState.CurrentVersion)"  -ForegroundColor Yellow
    Write-Host "       Incoming  : v$($machineState.IncomingVersion)" -ForegroundColor Yellow
    if ($plan.IsDowngrade) {
        Write-Host '       WARNING   : Incoming version is OLDER than installed (downgrade).' -ForegroundColor Red
        Write-Host '                   Config schema or data migrations may not reverse cleanly.' -ForegroundColor Red
    } elseif ($plan.IsReconfigure) {
        Write-Host '       NOTE      : Incoming version is the SAME as installed — this will RE-CONFIGURE, not upgrade.' -ForegroundColor Yellow
        Write-Host '                   File mirror will be skipped; app-pool / binding / config logic still re-runs.' -ForegroundColor Yellow
    }
    Write-Host ''

    if ($plan.ConfirmUpgrade) {
        $prompt = if ($plan.IsDowngrade) {
            '  Continue with DOWNGRADE? [Y/N]'
        } elseif ($plan.IsReconfigure) {
            '  Re-configure existing installation? [Y/N]'
        } else {
            '  Continue with upgrade? [Y/N]'
        }
        $confirm = Read-Host $prompt
        if ($confirm -notmatch '^[Yy]') {
            Write-Host "`n  Cancelled." -ForegroundColor Yellow
            exit 0
        }
    } else {
        if ($plan.IsDowngrade) {
            Write-Warn '-Force specified - proceeding with downgrade despite version regression'
        } elseif ($plan.IsReconfigure) {
            Write-Ok '-Force specified - re-configuring without file mirror'
        } else {
            Write-Ok '-Force specified - skipping upgrade confirmation'
        }
    }
}

# Stop the site/pool before copying so locked files are released.
Stop-PassResetIisForUpgrade -Plan $plan -Iis $Iis -SiteName $SiteName -AppPoolName $AppPoolName

# Back up the current deployment before overwriting (upgrade only)
$backupPath = $null
if ($plan.Backup) {
    $backupPath = "${PhysicalPath}_backup_$(Get-Date -Format 'yyyyMMdd-HHmm')"
    Write-Step "Backing up current installation to $backupPath"
    Copy-Item -Path $PhysicalPath -Destination $backupPath -Recurse -Force
    Write-Ok "Backup created: $backupPath"

    # Retention: keep the 3 most recent backups, prune older ones to prevent disk fill.
    $parentDir     = Split-Path -Parent $PhysicalPath
    $leafName      = Split-Path -Leaf   $PhysicalPath
    $backupPattern = "${leafName}_backup_*"
    $oldBackups = Get-ChildItem -Path $parentDir -Directory -Filter $backupPattern -ErrorAction SilentlyContinue |
                  Sort-Object Name -Descending |
                  Select-Object -Skip 3
    foreach ($old in $oldBackups) {
        try {
            Remove-Item -Path $old.FullName -Recurse -Force -ErrorAction Stop
            Write-Ok "Pruned old backup: $($old.Name)"
        } catch {
            Write-Warn "Could not prune old backup $($old.Name): $($_.Exception.Message)"
        }
    }
}

# Copy publish output (robocopy: /MIR = mirror, /NFL /NDL = quiet).
# /XF preserves the operator's production config and any local overrides across mirror.
# /XD preserves the logs folder if ever colocated under the deploy root.
# STAB-002: reconfigure mode (incoming version == installed) skips the mirror so
# the operator's existing publish folder is preserved; app-pool / binding / config
# logic below still re-runs.
if ($plan.MirrorFiles) {
    robocopy $PublishFolder $PhysicalPath /MIR /NFL /NDL /NJH /NJS /R:3 /W:5 `
        /XF 'appsettings.Production.json' 'appsettings.Local.json' `
        /XD 'logs' | Out-Null
    if ($LASTEXITCODE -ge 8) {
        Abort "robocopy failed with exit code $LASTEXITCODE"
    }
    Write-Ok 'Files copied (preserved: appsettings.Production.json, appsettings.Local.json, logs\)'
} else {
    Write-Ok 'Reconfigure mode - skipping file mirror; existing publish folder preserved'
}

# ─── Pre-flight: validate live appsettings.Production.json against schema (D-05) ───
# Runs on upgrade ONLY (fresh installs have no live config yet). Halts install
# before any sync work in plan 08-05 so invalid configs never get auto-merged.
# STAB-009 install-time half; the runtime half is enforced at startup (plan 08-03).
$prodConfig = Join-Path $PhysicalPath 'appsettings.Production.json'

if ($plan.ValidateLiveConfig) {
    Write-Step 'Validating appsettings.Production.json against schema (pre-flight)'

    $schemaFile = Join-Path $PhysicalPath 'appsettings.schema.json'
    if (-not (Test-Path $schemaFile)) {
        Write-Warn "appsettings.schema.json not found at $schemaFile - skipping pre-flight validation."
        Write-Warn 'This release was built without the schema. Pre-flight will not catch invalid config.'
    } else {
        $validationErrors = @()
        try {
            $valid = Test-Json `
                -Path $prodConfig `
                -SchemaFile $schemaFile `
                -ErrorVariable validationErrors `
                -ErrorAction SilentlyContinue
        } catch {
            $valid = $false
            $validationErrors = @($_.Exception.Message)
        }
        if (-not $valid) {
            $errorDetail = ($validationErrors | ForEach-Object { "    $_" }) -join "`n"
            Abort "appsettings.Production.json failed schema validation:`n$errorDetail`n  Edit $prodConfig and re-run Install-PassReset.ps1."
        }
        Write-Ok 'appsettings.Production.json conforms to schema'
    }
}

# ─── Resolve config sync mode (STAB-011 / D-12, D-13) ──────────────────────────
# Runs AFTER robocopy (so template is present on upgrade path) and BEFORE any
# sync work. The resolved $ConfigSync value drives the additive-merge sync in
# plan 08-05 and the drift-check rewrite in plan 08-06.

Write-Step 'Resolving config sync mode'
# The Install Plan decides for all hosting modes (#24 / STAB-010): an existing IIS
# site OR a live appsettings.Production.json => upgrade. 'Prompt' = interactive
# upgrade without -ConfigSync, so the operator chooses here.
$ConfigSync = if ($plan.ConfigSyncMode -eq 'Prompt') { Read-ConfigSyncChoice } else { $plan.ConfigSyncMode }
Write-Ok "Config sync mode: $ConfigSync"

if ($HostingMode -eq 'IIS') {

# ─── 4. App pool ──────────────────────────────────────────────────────────────

Write-Step "Configuring app pool: $AppPoolName"

# BUG-003: Invoke-IisAppPoolStep captures the existing AppPool identity BEFORE any
# provisioning (preserved on upgrade) and returns it for the NTFS step below.
# STAB-023: all mutations go through the IIS seam — one ServerManager handle, one
# CommitChanges() (New-IisServerManagerAdapter.ConfigurePool).
$poolStep = Invoke-IisAppPoolStep -Plan $plan -Iis $Iis -AppPoolName $AppPoolName `
    -AppPoolIdentity $AppPoolIdentity -AppPoolPassword $AppPoolPassword
$existingIdentityType = $poolStep.ExistingIdentityType
$existingIdentity     = $poolStep.ExistingIdentity

# ─── 5. IIS site ──────────────────────────────────────────────────────────────

Write-Step "Configuring site: $SiteName"

# STAB-001: resolve port-80 conflicts before creating the site (fresh install only;
# on upgrade the existing binding is preserved) — Invoke-IisHttpPortStep.
$selectedHttpPort = Invoke-IisHttpPortStep -Plan $plan -Iis $Iis

# STAB-023: create / upgrade the site through the IIS seam.
Invoke-IisSiteStep -Plan $plan -Iis $Iis -SiteName $SiteName -PhysicalPath $PhysicalPath `
    -AppPoolName $AppPoolName -HttpPort $selectedHttpPort

# HTTPS binding
if ($plan.Certificate -eq 'SelfSigned') {
    Write-Step 'No HTTPS cert supplied; generating self-signed cert for lab/intranet use'
    $CertThumbprint = Get-OrCreateSelfSignedCertificate
}

$cert = $null
if ($plan.UseHttps) {
    $cert = Get-ChildItem Cert:\LocalMachine\My |
            Where-Object { $_.Thumbprint -eq $CertThumbprint } |
            Select-Object -First 1
}
# HTTPS binding from $cert, then the HTTP binding: kept on $selectedHttpPort for the
# HTTP→HTTPS redirect (STAB-001: the resolved port, NOT the raw -HttpPort) or removed
# for HTTPS-only (-HttpPort 0).
Invoke-IisBindingStep -Plan $plan -Iis $Iis -SiteName $SiteName -HttpsPort $HttpsPort `
    -HttpPort $selectedHttpPort -Certificate $cert -CertThumbprint $CertThumbprint

# STAB-001 D-03: announce the reachable URLs so operators don't have to inspect IIS.
# STAB-019 / host-header: derive the announce + health host from the actual IIS
# binding so custom host headers (e.g. passreset.corp.local) are honored. Prefer
# the HTTPS binding host when a cert is bound (health check targets HTTPS), else the
# HTTP binding host, else the machine name. Strict-mode guard: assign the
# Select-Object result to a local and null-check before touching .BindingInformation.
# STAB-023: snapshot the site's live bindings once via ServerManager into plain
# pscustomobjects. .Protocol / .BindingInformation are real .NET props (no proxy).
$siteBindings = @(& $Iis.GetSiteBindings $SiteName)

$hostHeader = $env:COMPUTERNAME
$httpsB = @($siteBindings | Where-Object { $_.Protocol -eq 'https' }) | Select-Object -First 1
$httpB  = @($siteBindings | Where-Object { $_.Protocol -eq 'http'  }) | Select-Object -First 1
$httpsBindingInfo = if ($httpsB) { $httpsB.BindingInformation } else { $null }
$httpBindingInfo  = if ($httpB)  { $httpB.BindingInformation }  else { $null }
if ($plan.UseHttps -and $httpsBindingInfo) {
    $hostHeader = Resolve-HealthHostHeader -BindingInformation $httpsBindingInfo -Fallback $env:COMPUTERNAME
} elseif ($httpBindingInfo) {
    $hostHeader = Resolve-HealthHostHeader -BindingInformation $httpBindingInfo -Fallback $env:COMPUTERNAME
}
if (-not $plan.ExistingSite) {
    Write-Ok "PassReset reachable at http://${hostHeader}:${selectedHttpPort}/"
} else {
    # WR-02: read the actual HTTP binding(s) from IIS — previous installs on
    # alternate ports (e.g. 8081) must not be mis-announced as :$HttpPort.
    # .BindingInformation (PascalCase) comes from the live ServerManager snapshot above.
    $httpBindings = @($siteBindings | Where-Object { $_.Protocol -eq 'http' })
    if ($httpBindings.Count -gt 0) {
        foreach ($b in $httpBindings) {
            # BindingInformation is "*:port:host"
            $port = ($b.BindingInformation -split ':')[1]
            Write-Ok "PassReset reachable at http://${hostHeader}:${port}/ (HTTP binding retained from previous install)"
        }
    } else {
        Write-Ok 'PassReset upgrade complete — no HTTP binding present (HTTPS-only mode)'
    }
}
if ($plan.UseHttps) {
    Write-Ok "PassReset reachable at https://${hostHeader}:${HttpsPort}/ (HTTPS binding configured)"
}

# STAB-016: validate binding/redirect consistency and emit a structured, secret-free
# final binding configuration block (warn-not-block per D-13).
$allBindings = @($siteBindings | ForEach-Object {
        [pscustomobject]@{ protocol = $_.Protocol; bindingInformation = $_.BindingInformation }
    })
$httpsCheck = Test-HttpsBinding -Bindings $allBindings -HttpsPort $HttpsPort

Write-Host "`n*** FINAL BINDING CONFIGURATION ***" -ForegroundColor Cyan
foreach ($b in $allBindings) {
    $port = ($b.bindingInformation -split ':')[1]
    if ($b.protocol -eq 'https') {
        $thumbShort = if ($CertThumbprint) { $CertThumbprint.Substring(0, [Math]::Min(8, $CertThumbprint.Length)) } else { '(none)' }
        Write-Ok "Binding: protocol=https, port=$port, host=* (cert thumbprint: $thumbShort...)"
    } else {
        Write-Ok "Binding: protocol=http,  port=$port, host=* (HTTP->HTTPS redirect target: https://${hostHeader}:${HttpsPort})"
    }
}

if ($httpsCheck.HasHttps) {
    Write-Ok "HTTPS binding verified on ${SiteName}:${HttpsPort}"
} else {
    Write-Warn "HTTPS binding missing on ${SiteName}:${HttpsPort} — UseHttpsRedirection() will redirect to a non-existent binding"
}

# STAB-027: the EnableHttpsRedirect recommendation was MOVED to after the starter
# config is written (section 7) and config-synced — it previously ran HERE, before the
# file existed on a fresh install, so it read $null and always warned even when the
# template sets EnableHttpsRedirect=true. See section 9c below.

# STAB-024: post-deploy verification was MOVED to after "Start site" (section 9).
# It previously ran HERE — before NTFS perms, secret env-vars, and the pool/site
# .Start() — so on every upgrade the health check hit a stopped site (the app pool
# and site are stopped earlier to release file locks) and failed. Verification must
# be the LAST step, after the app is configured AND started. See section 9b below.

# ─── 6. NTFS permissions ──────────────────────────────────────────────────────

Write-Step 'Setting NTFS permissions'

# BUG-003: Resolve the *actual* runtime identity so the ACE matches the principal the worker runs as —
# including the preserved-on-upgrade case where $existingIdentity holds the operator's service account.
$identity = if ($AppPoolIdentity) {
    $AppPoolIdentity
} elseif ($existingIdentityType -eq 'SpecificUser' -or $existingIdentityType -eq 3) {
    $existingIdentity
} else {
    "IIS AppPool\$AppPoolName"
}

$acl  = Get-Acl $PhysicalPath
$rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
    $identity,
    'ReadAndExecute',
    'ContainerInherit,ObjectInherit',
    'None',
    'Allow'
)
$acl.SetAccessRule($rule)
Set-Acl -Path $PhysicalPath -AclObject $acl
Write-Ok "ReadAndExecute granted to $identity on $PhysicalPath"

# Logs folder — follows IIS convention (%SystemDrive%\inetpub\logs\PassReset),
# kept outside wwwroot so logs are never web-accessible. Serilog writes
# passreset-YYYYMMDD.log here (see appsettings.json → Serilog.WriteTo.File.path).
$logsPath = Join-Path $env:SystemDrive 'inetpub\logs\PassReset'
if (-not (Test-Path $logsPath)) { New-Item -ItemType Directory -Path $logsPath -Force | Out-Null }

$aclLogs  = Get-Acl $logsPath
$ruleLogs = New-Object System.Security.AccessControl.FileSystemAccessRule(
    $identity,
    'Modify',
    'ContainerInherit,ObjectInherit',
    'None',
    'Allow'
)
$aclLogs.SetAccessRule($ruleLogs)
Set-Acl -Path $logsPath -AclObject $aclLogs
Write-Ok "Modify granted to $identity on $logsPath"

# ── Phase 13: Data Protection key ring ─────────────────────────────────────
# $keysPath is resolved earlier (pre-mode-branch) so the Done summary works in
# all hosting modes. Here we only create the directory + apply ACLs on IIS mode
# + fresh-install path.
$keysIsNew = -not (Test-Path $keysPath)
if ($keysIsNew)
{
    New-Item -ItemType Directory -Path $keysPath -Force | Out-Null
    Write-Host "Created Data Protection key ring directory: $keysPath"
}

if ($keysIsNew) {
    # Fresh install: apply restrictive ACL from scratch (inheritance off, explicit ACEs only).
    $keysAcl = New-Object System.Security.AccessControl.DirectorySecurity
    $keysAcl.SetAccessRuleProtection($true, $false)  # disable inheritance, no copy
    $keysAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
        $identity, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    $keysAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
        'BUILTIN\Administrators', 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    Set-Acl -Path $keysPath -AclObject $keysAcl
    Write-Ok "Set restrictive ACL on $keysPath (app pool: Modify, Administrators: FullControl)"
} else {
    # Upgrade: leave the existing ACL in place. Changing the DACL now would blow away
    # any identity the previous installer run granted — and the Data Protection key ring
    # in this directory may have been encrypted to that identity. Losing ACL access would
    # make all admin-UI secrets unreadable.
    # Check whether the current app-pool identity already has Modify on the directory;
    # if not, warn the operator rather than silently rewriting the ACL.
    # NOTE: $identity here is always an NTAccount string (one of: $AppPoolIdentity,
    # $existingIdentity from IIS config, or "IIS AppPool\$AppPoolName"), so a direct
    # string compare against IdentityReference.Value works in the common case.
    # If the stored ACE is a SID (unresolvable principal), the Where-Object below
    # will miss it and the Write-Warn will fire; the installer still preserves the ACL.
    $currentAcl = Get-Acl -Path $keysPath
    $hasIdentity = $currentAcl.Access | Where-Object {
        $_.IdentityReference.Value -eq $identity -and
        ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::Modify)
    }
    if (-not $hasIdentity) {
        Write-Warn "App-pool identity '$identity' does not currently have Modify rights on '$keysPath'."
        Write-Warn "The installer is NOT rewriting the ACL on upgrade to avoid invalidating the Data Protection key ring."
        Write-Warn "If the identity has changed since last install, grant Modify manually:"
        Write-Warn "  icacls `"$keysPath`" /grant `"${identity}:(OI)(CI)M`""
    } else {
        Write-Ok "Preserved existing ACL on $keysPath (identity '$identity' already has Modify)"
    }
}

# ─── 7. Write starter production config ───────────────────────────────────────

Write-Step 'Writing starter appsettings.Production.json'

$prodConfig = Join-Path $PhysicalPath 'appsettings.Production.json'

if (Test-Path $prodConfig) {
    Write-Warn "appsettings.Production.json already exists — not overwriting. Edit it manually."
} else {
    # The template is copied into publish output by Publish-PassReset.ps1
    $templateFile = Join-Path $PhysicalPath 'appsettings.Production.template.json'

    if (Test-Path $templateFile) {
        Copy-Item $templateFile $prodConfig
        Write-Ok "Written to $prodConfig — fill in your domain details before starting the site."
    } else {
        Write-Warn 'appsettings.Production.template.json not found — create appsettings.Production.json manually.'
    }
}

# ─── 8. App pool environment variables (secrets) ─────────────────────────
# Secrets are stored as IIS app pool environment variables so they never
# touch appsettings.Production.json. Existing values are preserved.

$secretsSet = $false

if ($LdapPassword) {
    Write-Step 'Configuring app pool environment variables (secrets)'
    Set-PoolEnvVar $AppPoolName 'PasswordChangeOptions__LdapPassword' $LdapPassword -Iis $Iis
    $secretsSet = $true
}

if ($SmtpPassword) {
    if (-not $secretsSet) { Write-Step 'Configuring app pool environment variables (secrets)' }
    Set-PoolEnvVar $AppPoolName 'SmtpSettings__Password' $SmtpPassword -Iis $Iis
    $secretsSet = $true
}

if ($RecaptchaPrivateKey) {
    if (-not $secretsSet) { Write-Step 'Configuring app pool environment variables (secrets)' }
    Set-PoolEnvVar $AppPoolName 'ClientSettings__Recaptcha__PrivateKey' $RecaptchaPrivateKey -Iis $Iis
    $secretsSet = $true
}

# ─── 9. Start site ────────────────────────────────────────────────────────────

Write-Step 'Starting app pool and site'

try {
    # STAB-023: .Start()/.Stop() act immediately on the live object (no CommitChanges).
    # Start-PassResetPoolAndSite tolerates a .Start() that throws (already started), waits 3s for
    # the worker process to start (or crash), and throws unless both report Started.
    Start-PassResetPoolAndSite -Iis $Iis -AppPoolName $AppPoolName -SiteName $SiteName

    Write-Ok "App pool $AppPoolName started"
    Write-Ok "Site $SiteName started"
}
catch {
    Write-Host ''
    Write-Host "[ERR] Startup failed: $($_.Exception.Message)" -ForegroundColor Red

    if ($backupPath -and (Test-Path $backupPath)) {
        Write-Warn 'Attempting automatic rollback from backup...'
        try {
            if ((& $Iis.GetPoolState $AppPoolName) -eq 'Started') {
                try { & $Iis.StopPool $AppPoolName } catch { }
            }
            if ((& $Iis.GetSiteState $SiteName) -eq 'Started') {
                try { & $Iis.StopSite $SiteName } catch { }
            }
            robocopy $backupPath $PhysicalPath /MIR /NFL /NDL /NJH /NJS /R:3 /W:5 | Out-Null
            if ($LASTEXITCODE -ge 8) { throw "robocopy rollback failed ($LASTEXITCODE)" }
            & $Iis.StartPool $AppPoolName
            & $Iis.StartSite $SiteName
            Write-Ok "Rolled back to backup: $backupPath"
            Abort 'Upgrade failed — previous version has been restored. Investigate the new build before retrying.'
        }
        catch {
            Abort "Rollback FAILED: $($_.Exception.Message)`nManual recovery: stop site, robocopy '$backupPath' → '$PhysicalPath', start site."
        }
    } else {
        Abort 'Startup failed and no backup is available (fresh install). Check Event Viewer → Application log for ASP.NET Core errors.'
    }
}

# ─── 9b. Post-deploy verification (STAB-019/STAB-024) ─────────────────────────
# Runs LAST — after the app pool + site are started (section 9) — so the health
# check hits a running app. Previously this ran before start/perms/secrets, which
# made every upgrade's verification fail against a stopped site.
# Verify the freshly deployed app responds on /api/health + /api/password and that
# the aggregate health status is healthy. Retries 10x at 2s (~20s, matches AppPool
# cold-start). Hard-fails with exit 1. Only -SkipHealthCheck (air-gapped) bypasses.
if (-not $SkipHealthCheck) {
    $baseUrl = if ($plan.UseHttps -and $HttpsPort) {
        "https://${hostHeader}:${HttpsPort}"
    } else {
        "http://${hostHeader}:${selectedHttpPort}"
    }

    $maxAttempts = 10

    Write-Step "Verifying deployment at $baseUrl (up to $maxAttempts x 2s)"

    # /api/password must answer 200 too (the SPA's settings endpoint). The probe skips
    # certificate validation for https (STAB-028) — see Invoke-PostDeployVerification.
    $verification = Invoke-PostDeployVerification -BaseUrl $baseUrl -AdditionalPaths '/api/password' -MaxAttempts $maxAttempts
    $lastHealth   = $verification.LastHealth

    if (-not $verification.Ok) {
        $healthLogsPath = Join-Path $env:SystemDrive 'inetpub\logs\PassReset'
        $bodySnippet = if ($lastHealth) { $lastHealth.Content } else { '(no response)' }
        Write-Host ''
        Write-Host (Get-HealthFailureDiagnostics -BaseUrl $baseUrl -LogsPath $healthLogsPath) -ForegroundColor Yellow
        Write-Error ("Post-deploy health check failed after {0} attempts. Last /api/health response: {1}" -f $maxAttempts, $bodySnippet)
        exit 1
    }

    try {
        $body  = $lastHealth.Content | ConvertFrom-Json
        $ad    = $body.checks.ad.status
        $smtp  = $body.checks.smtp.status
        $expir = $body.checks.expiryService.status
        Write-Ok ("Health OK -- AD: {0}, SMTP: {1}, ExpiryService: {2}" -f $ad, $smtp, $expir)
    } catch {
        Write-Warning ("Health endpoint returned 200 but JSON parse failed: {0}" -f $_.Exception.Message)
        Write-Ok "Health OK (body could not be parsed -- status 200 accepted)"
    }
} else {
    Write-Step "Skipping post-deploy health check (-SkipHealthCheck specified)"
}

} # end if ($HostingMode -eq 'IIS')
elseif ($HostingMode -eq 'Service') {
    if (-not (Test-ServiceModePreflight -CertThumbprint $CertThumbprint -PfxPath $PfxPath -PfxPassword $PfxPassword -ServiceAccount $ServiceAccount -MigrateFromIisSite 'PassReset')) {
        throw "Service-mode preflight failed. See warnings above. No changes made."
    }
    if (Test-IisSiteExists -Name 'PassReset') {
        Write-Host "Migrating from IIS: tearing down existing site..." -ForegroundColor Yellow
        # STAB-023: stop + remove the site and pool through the IIS seam, commit once.
        & $Iis.RemoveSiteAndPool 'PassReset' $AppPoolName
    }
    Install-AsWindowsService `
        -BinaryPath (Join-Path $PhysicalPath 'PassReset.Web.exe') `
        -ServiceAccount $ServiceAccount `
        -ServicePassword $ServicePassword

    # STAB-019 #34: verify the self-hosted service answers /api/health (healthy aggregate).
    # Service mode binds Kestrel HTTPS on IPAddress.Any:443 (Program.cs, gated on the
    # required cert), so $HttpsPort (default 443) is the listener port. There is no HTTP
    # listener in Service mode; the http branch is a defensive fallback only.
    $svcBase = if ($plan.UseHttps) { "https://${env:COMPUTERNAME}:${HttpsPort}" } else { "http://${env:COMPUTERNAME}:${selectedHttpPort}" }
    if (-not $SkipHealthCheck) {
        # STAB-028: health probe, not a cert-trust test — Invoke-PostDeployVerification skips
        # cert validation for HTTPS so a CN/SAN mismatch doesn't fail a healthy deploy.
        Write-Step "Verifying service at $svcBase/api/health (up to 10 x 2s)"
        $svcVerification = Invoke-PostDeployVerification -BaseUrl $svcBase -MaxAttempts 10
        if (-not $svcVerification.Ok) {
            Write-Host (Get-HealthFailureDiagnostics -BaseUrl $svcBase -LogsPath (Join-Path $PhysicalPath 'logs')) -ForegroundColor Yellow
            Write-Error 'Service-mode post-deploy health check failed.'
            exit 1
        }
        Write-Ok "Service healthy at $svcBase/api/health"
    } else {
        Write-Step 'Skipping service health check (-SkipHealthCheck)'
    }
}
elseif ($HostingMode -eq 'Console') {
    Write-Host "Console mode: files copied to $PhysicalPath." -ForegroundColor Cyan
    Write-Host "To start manually: dotnet '$PhysicalPath\PassReset.Web.dll'" -ForegroundColor Cyan
    Write-Host "Console mode: app is not auto-started, so no health check runs." -ForegroundColor Cyan
    Write-Host "After starting it manually, verify: Invoke-WebRequest https://localhost:${HttpsPort}/api/health" -ForegroundColor Cyan
}
# ─── end IIS hosting block ───

# ─── 9b/9c. Config sync + drift check (ALL hosting modes — STAB-010/STAB-012) ──
# Runs for IIS, Service, AND Console. Moved out of the IIS-only branch (#24) so
# Service/Console upgrades actually sync; previously the resolved $ConfigSync was
# never applied for those modes. $ConfigSync was resolved earlier
# (Install Plan, Resolve-InstallPlan). Paths are re-derived from $PhysicalPath rather than
# relying on IIS-branch locals.
#
# 9b — Config sync (schema-driven additive merge — plan 08-05 / STAB-010):
#   Walks appsettings.schema.json, adds any missing keys to the operator's live
#   appsettings.Production.json using schema defaults. NEVER modifies existing
#   values (D-13). Arrays atomic (D-14). Obsolete keys reported (Merge) or
#   prompted (Review). On fresh installs $ConfigSync is None (no-op) and the
#   config is the freshly-copied template, so the additive merge changes nothing.
# 9c — Schema drift check (plan 08-06 / STAB-012):
#   Purely diagnostic — any mutation is sync's job (9b above). Positioned AFTER
#   sync so the report reflects the post-sync state: 'Missing' only surfaces when
#   sync was None or the schema had no default for a required key.
$prodConfig = Join-Path $PhysicalPath 'appsettings.Production.json'
$schemaFile = Join-Path $PhysicalPath 'appsettings.schema.json'

if (Test-Path $prodConfig) {
    Write-Step 'Syncing appsettings.Production.json against schema'
    Sync-AppSettingsAgainstSchema `
        -SchemaPath $schemaFile `
        -ConfigPath $prodConfig `
        -Mode $ConfigSync

    Write-Step 'Checking appsettings.Production.json for schema drift'
    $drift = Test-AppSettingsSchemaDrift `
        -SchemaPath $schemaFile `
        -ConfigPath $prodConfig

    if ($drift.Skipped) {
        # Already warned inside the function - nothing more to do.
    } else {
        $hasDrift = $false
        if ($drift.Missing.Count -gt 0) {
            $hasDrift = $true
            Write-Warn "Schema drift: $($drift.Missing.Count) required key(s) still missing from ${prodConfig}:"
            foreach ($m in $drift.Missing) {
                $defaultHint = if ($m.HasDefault) { " (schema default: $($m.Default))" } else { ' (no default in schema; manual entry required)' }
                Write-Host "    - $($m.Path)$defaultHint" -ForegroundColor Yellow
            }
            if ($ConfigSync -eq 'None') {
                Write-Warn 'Re-run with -ConfigSync Merge to add missing keys automatically.'
            }
        }
        if ($drift.Obsolete.Count -gt 0) {
            $hasDrift = $true
            Write-Warn "Schema drift: $($drift.Obsolete.Count) obsolete key(s) present in ${prodConfig}:"
            foreach ($o in $drift.Obsolete) {
                Write-Host "    - $($o.Path) (obsolete since v$($o.ObsoleteSince))" -ForegroundColor Yellow
            }
            Write-Warn 'Re-run with -ConfigSync Review to remove obsolete keys interactively.'
        }
        if ($drift.Unknown.Count -gt 0) {
            Write-Host "  [i] $($drift.Unknown.Count) unknown top-level key(s) in $prodConfig (allowed; informational only):" -ForegroundColor DarkGray
            foreach ($u in $drift.Unknown) {
                Write-Host "    - $u" -ForegroundColor DarkGray
            }
        }
        if (-not $hasDrift) {
            Write-Ok 'No schema drift detected.'
        }
    }
}

# ─── 9d. EnableHttpsRedirect recommendation (STAB-027) ────────────────────────
# Runs AFTER the starter config is written (section 7) and config-synced (9b), so the
# read reflects the FINAL file. Previously this ran before section 7 and read $null on a
# fresh install — warning even though the template sets EnableHttpsRedirect=true.
if ($plan.UseHttps) {
    $redirectOn = $null
    if (Test-Path $prodConfig) {
        try {
            $prodCfg = Get-Content $prodConfig -Raw | ConvertFrom-Json
            # WebSettings or EnableHttpsRedirect may be absent under Set-StrictMode — guard.
            if ($prodCfg.PSObject.Properties.Name -contains 'WebSettings' -and
                $prodCfg.WebSettings.PSObject.Properties.Name -contains 'EnableHttpsRedirect') {
                $redirectOn = [bool]$prodCfg.WebSettings.EnableHttpsRedirect
            }
        } catch { $redirectOn = $null }
    }
    if ($redirectOn -eq $true) {
        Write-Ok "EnableHttpsRedirect=true — HTTP->HTTPS redirect and HSTS active"
    } else {
        Write-Warn "Certificate bound but WebSettings:EnableHttpsRedirect is not 'true' in appsettings.Production.json — set it to enable HTTP->HTTPS redirect and HSTS."
    }
}

# ─── Done ─────────────────────────────────────────────────────────────────────

Write-Host ''
Write-Host '======================================================' -ForegroundColor Cyan
$bannerMessage = Get-DoneBannerMessage -BackupPath $backupPath -IsReconfigure $plan.IsReconfigure
Write-Host "  $bannerMessage" -ForegroundColor Green
if ($backupPath -and -not $plan.IsReconfigure) {
    Write-Host ''
    Write-Host '  Backup of previous installation:' -ForegroundColor Yellow
    Write-Host "    $backupPath"                    -ForegroundColor Yellow
    Write-Host '  To roll back manually: stop the site, robocopy the backup'
    Write-Host '  folder back to $PhysicalPath, then start the site.'
} elseif ($backupPath -and $plan.IsReconfigure) {
    Write-Host ''
    Write-Host '  Reconfigure mode: files were not mirrored; existing deployment preserved.' -ForegroundColor Yellow
}
Write-Host ''
Write-Host '  Next steps:' -ForegroundColor Yellow
Write-Host "  1. Edit $prodConfig"
Write-Host '     - Set DefaultDomain, SmtpSettings, etc.'
if (-not $plan.UseHttps) {
Write-Host '  2. Add an HTTPS certificate binding in IIS Manager.'
}
if (-not $secretsSet) {
Write-Host '  2. Set secrets via environment variables (recommended) or in appsettings.Production.json.'
Write-Host '     Re-run with -LdapPassword / -SmtpPassword / -RecaptchaPrivateKey, or set manually.'
Write-Host '     See docs/Secret-Management.md for details.'
}
Write-Host '  3. Browse to the site and test with UseDebugProvider: true first.'
Write-Host '  4. Set UseDebugProvider: false when ready for production.'
Write-Host ""
Write-Host "Admin UI: http://localhost:5010/admin (RDP or console to this server to access)" -ForegroundColor Cyan
Write-Host "Key storage: $keysPath — BACK UP this directory, or secrets.dat becomes unrecoverable." -ForegroundColor Yellow
Write-Host '======================================================' -ForegroundColor Cyan
Write-Host ''

#Requires -Modules OCI.PSModules.Core
<#
.SYNOPSIS
    Launch an OCI compute node for the DB lab: control (ctl) or database (db) node,
    on Oracle Linux 9 (ctl) or Ubuntu 24.04 (db).

.DESCRIPTION
    Battle-tested request assembly, type+OS driven (contracts of Nov 15 / Nov 24).
    Platform mapping: ctl → Oracle Linux 9 (Bastion agent unavailable on Ubuntu);
    db → Ubuntu 24.04. -Os overrides per type and drives pinned image, user data
    (userdata/<Type>-<Os>.yml), SSH user, and the OS tag in the node name.
    Placement: single AD (az1), fault domain selectable 1..3 (set both in name and in the request).
    Boot source: SourceDetails (InstanceSourceViaImageDetails). The top-level imageId is deprecated —
    sending it alone yields 400 CannotParseRequest (proven by A/B test Nov 15).
    Metadata must be a real Dictionary[string,string]; user_data is base64 of UserDataFile content.
    Bastion plugin enabled at launch; InstanceOptions legacy-endpoint flags guard-set (tenancy
    requirement, Nov 13 finding). InstanceOptions naming drifted across SDK versions — hence reflection.

.NOTES
    Lifecycle counterpart — remove a node:
        Invoke-OCIComputeTerminateInstance -InstanceId 'ocid1.instance.oc1.eu-frankfurt-1.<hash>' -Force

.PARAMETER Type
    Node role: 'ctl' or 'db'. Drives the name prefix.

.PARAMETER Os
    Node OS: 'ol9' or 'ubuntu'. Optional; default is type-driven (ctl → ol9, db → ubuntu).
    Drives the pinned image default, user data file, SSH user, and the OS tag in the name.

.PARAMETER CompartmentId
    Compartment OCID (ocid1.compartment...).

.PARAMETER SubnetId
    Subnet OCID (ocid1.subnet...). Private subnet; bastion-only access.

.PARAMETER SshAuthorizedKey
    SSH public key MATERIAL (not a path).

.PARAMETER FaultDomain
    Fault domain 1..3. Default 3.

.PARAMETER AvailabilityDomain
    Fixed lab placement: single AD (surfaces as az1 in the name).

.PARAMETER Shape
    Default: VM.Standard.E5.Flex.

.PARAMETER Ocpus
    OCPUs for Flex shapes. Default 4.

.PARAMETER MemoryInGBs
    Memory (GB) for Flex shapes. Default 32.

.PARAMETER ImageId
    Optional override; default = pinned image per -Os.
    ubuntu: Canonical-Ubuntu-24.04-2026.11.05-0 (amd64, standard). Provenance:
    Get-OCIComputeImagesList -OperatingSystem Canonical -OperatingSystemVersion 24.04
    -SortBy TIMECREATED; newest non-Minimal non-aarch64 build.
    ol9: Oracle Linux 9 image from the Nov 13 CLI config (verified AVAILABLE Nov 13).

.PARAMETER UserDataFile
    Optional cloud-init override. Defaults to the type+OS convention:
    userdata/<Type>-<Os>.yml (relative to repo root). File must exist — fail fast, no bare nodes.

.PARAMETER OciProfile
    OCI config profile. Default 'DEFAULT'. (Renamed from $Profile to avoid shadowing $PROFILE.)

.PARAMETER ConfigFile
    OCI config file path. The PEM signing key lives there, never in repo.

.EXAMPLE
    ## db node → Ubuntu 24.04 (userdata/db-ubuntu.yml, pinned Ubuntu image)
    ./Launch_Node.ps1 -Type db -CompartmentId ocid1.compartment... -SubnetId ocid1.subnet... `
        -SshAuthorizedKey (Get-Content ~/.ssh/lab.pub -Raw) -FaultDomain 3

.EXAMPLE
    ## ctl node → Oracle Linux 9 (userdata/ctl-ol9.yml, pinned OL9 image)
    ./Launch_Node.ps1 -Type ctl -CompartmentId ocid1.compartment... -SubnetId ocid1.subnet... `
        -SshAuthorizedKey (Get-Content ~/.ssh/lab.pub -Raw) -FaultDomain 1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, HelpMessage = 'Node role: ctl or db')]
    [ValidateSet('ctl', 'db')]
    [string]$Type,

    [Parameter(HelpMessage = 'Node OS (type default: ctl=ol9, db=ubuntu)')]
    [ValidateSet('ol9', 'ubuntu')]
    [string]$Os,

    [Parameter(Mandatory, HelpMessage = 'Compartment OCID')]
    [ValidatePattern('^ocid1\.compartment\.')]
    [string]$CompartmentId,

    [Parameter(Mandatory, HelpMessage = 'Subnet OCID (private, bastion-only access)')]
    [ValidatePattern('^ocid1\.subnet\.')]
    [string]$SubnetId,

    # SSH public key MATERIAL (not a path).
    [Parameter(Mandatory, HelpMessage = 'SSH public key material (not a path)')]
    [ValidateNotNullOrEmpty()]
    [string]$SshAuthorizedKey,

    [Parameter(HelpMessage = 'Fault domain 1..3 (3)')]
    [ValidateRange(1, 3)]
    [int]$FaultDomain = 3,

    [Parameter(HelpMessage = 'Fixed single AD, surfaces as az1 in the name')]
    [string]$AvailabilityDomain = 'wTjm:EU-FRANKFURT-1-AD-1',   # <-- keep your current value

    [Parameter(HelpMessage = 'Shape (VM.Standard.E5.Flex)')]
    [string]$Shape = 'VM.Standard.E5.Flex',
    [Parameter(HelpMessage = 'OCPUs (4)')]
    [double]$Ocpus = 4,
    [Parameter(HelpMessage = 'Memory in GB (32)')]
    [double]$MemoryInGBs = 32,

    [Parameter(HelpMessage = 'Image override; default = pinned image per -Os')]
    [string]$ImageId,

    [Parameter(HelpMessage = 'Cloud-init override; default userdata/<Type>-<Os>.yml')]
    [string]$UserDataFile,

    [Parameter(HelpMessage = 'OCI config profile (DEFAULT)')]
    [string]$OciProfile = 'DEFAULT',
    [Parameter(HelpMessage = 'OCI config file path')]
    [string]$ConfigFile = "$HOME/.oci/config"
)

Write-Verbose "Launch_Node.ps1: begin"

try {
    ## START: generic section
    $UserErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = "Stop"

    Import-Module "${PSScriptRoot}/../oci-posh-utils.psd1"
    ## END: generic section

    ## Validate input before any work
    Assert-OpuOcidString -OcidString $CompartmentId -IsOfType "compartment"
    Assert-OpuOcidString -OcidString $SubnetId -IsOfType "subnet"
    if (-not (Test-SshPublicKeyMaterial -KeyMaterial $SshAuthorizedKey)) {
        throw "SshAuthorizedKey does not look like SSH PUBLIC key material (private key or wrong content)"
    }

    ## Platform mapping (Nov 24): ctl → OL9 (Bastion agent unavailable on Ubuntu), db → Ubuntu.
    if (-not $Os) { $Os = if ($Type -eq 'ctl') { 'ol9' } else { 'ubuntu' } }

    ## Pinned images per OS (default for -ImageId; override with -ImageId)
    $pinnedImages = @{
        ubuntu = 'ocid1.image.oc1.eu-frankfurt-1.aaaaaaaaeekiht2vsggacys5dn4oejs2lhvmmlkbbnx5sn2jm3sbwzyjrkyq'  ## Canonical-Ubuntu-24.04-2026.11.05-0, amd64, standard
        ol9    = 'ocid1.image.oc1.eu-frankfurt-1.aaaaaaaaelbpvmolqvvovh3fjhelehvo4jgccrzo2v7rcfovmleb6gwbksbq'  ## Oracle Linux 9, from Nov 13 CLI config (verified AVAILABLE Nov 13)
    }
    if (-not $ImageId) { $ImageId = $pinnedImages[$Os] }

    ## Resolve user data early — fail fast, before any assembly.
    ## Type+OS convention: userdata/<Type>-<Os>.yml (repo root); -UserDataFile overrides.
    if (-not $UserDataFile) {
        $UserDataFile = "${PSScriptRoot}/../userdata/${Type}-${Os}.yml"
    }
    $udPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($UserDataFile)
    if (-not (Test-Path -LiteralPath $udPath)) {
        throw "UserDataFile not found: $udPath (expected userdata/${Type}-${Os}.yml by convention; add it or pass -UserDataFile)"
    }
    $udBase64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($udPath))

    ## --- Name: <type>-<os>-az1-fd<fd>-<yyyy-MM-dd-HHmmss>-<random 3-digit> ---
    $timestamp = Get-Date -Format 'yyyy-MM-dd-HHmmss'
    $suffix = Get-Random -Minimum 100 -Maximum 999
    $name = '{0}-{1}-az1-fd{2}-{3}-{4}' -f $Type, $Os, $FaultDomain, $timestamp, $suffix

    ## --- Request assembly (types from Oci.CoreService.Models) ---
    $vnic = New-Object -TypeName 'Oci.CoreService.Models.CreateVnicDetails'
    $vnic.SubnetId = $SubnetId
    $vnic.AssignPublicIp = $false          # bastion-only access, no public IP
    $vnic.AssignPrivateDnsRecord = $true   # private DNS record (part of Nov 13 proven recipe)

    ## Tenancy-level condition requires the legacy-endpoint flags (Nov 13 finding).
    ## Guard-set both: property naming drifted across SDK versions.
    $instanceOptions = New-Object -TypeName 'Oci.CoreService.Models.InstanceOptions'
    $instanceOptions.GetType().GetProperties() |
    Where-Object { $_.Name -like 'AreLegacy*' } |
    ForEach-Object { $instanceOptions."$($_.Name)" = $true }

    $shapeConfig = New-Object -TypeName 'Oci.CoreService.Models.LaunchInstanceShapeConfigDetails'
    $shapeConfig.Ocpus = $Ocpus
    $shapeConfig.MemoryInGBs = $MemoryInGBs

    ## Bastion plugin enabled at launch (proven working Nov 13).
    ## Harmless on Ubuntu (Bastion agent not functional there) — the request is accepted;
    ## kept uniform because this is the proven request shape from the Nov 15 launch.
    $pluginConfig = New-Object -TypeName 'Oci.CoreService.Models.InstanceAgentPluginConfigDetails'
    $pluginConfig.Name = 'Bastion'
    $pluginConfig.DesiredState = 'ENABLED'
    $agentConfig = New-Object -TypeName 'Oci.CoreService.Models.LaunchInstanceAgentConfigDetails'
    $agentConfig.IsMonitoringDisabled = $false
    $agentConfig.IsManagementDisabled = $false
    $agentConfig.PluginsConfig = @($pluginConfig)

    ## Metadata must be a REAL Dictionary[string,string] — a hashtable fails to coerce.
    $metadata = New-Object -TypeName 'System.Collections.Generic.Dictionary[string,string]'
    $metadata['ssh_authorized_keys'] = $SshAuthorizedKey
    $metadata['user_data'] = $udBase64

    ## Boot source: SourceDetails (InstanceSourceViaImageDetails), NOT the deprecated
    ## top-level ImageId — per OCI docs, deprecated imageId is only accepted when it
    ## matches sourceDetails; sending imageId alone can yield 400 CannotParseRequest.
    $source = New-Object -TypeName 'Oci.CoreService.Models.InstanceSourceViaImageDetails'
    $source.ImageId = $ImageId

    $launchDetails = New-Object -TypeName 'Oci.CoreService.Models.LaunchInstanceDetails'
    $launchDetails.AvailabilityDomain = $AvailabilityDomain
    $launchDetails.CompartmentId = $CompartmentId
    $launchDetails.DisplayName = $name
    $launchDetails.SourceDetails = $source
    $launchDetails.CreateVnicDetails = $vnic      # attach the VNIC — without this, subnetId is null
    $launchDetails.FaultDomain = "FAULT-DOMAIN-$FaultDomain"   # actual placement; name mirrors it
    $launchDetails.Shape = $Shape
    $launchDetails.ShapeConfig = $shapeConfig
    $launchDetails.Metadata = $metadata
    $launchDetails.AgentConfig = $agentConfig
    $launchDetails.InstanceOptions = $instanceOptions   # tenancy-required flags (Nov 13 recipe)

    ## Payload transparency (API-first: the JSON is the contract)
    Write-Verbose "Payload"
    Write-Verbose ($launchDetails | ConvertTo-Json -Depth 10)

    ## Launch
    Write-Host "Launching '${name}' (FAULT-DOMAIN-$FaultDomain, $Ocpus OCPU / $MemoryInGBs GB)..."
    try {
        $instance = New-OCIComputeInstance `
            -LaunchInstanceDetails $launchDetails `
            -Profile $OciProfile `
            -ConfigFile $ConfigFile
    }
    catch {
        throw "New-OCIComputeInstance: $_"
    }

    ## -WaitForStatus only binds to WorkRequest enums; -WaitForLifecycleState is unverified
    ## on Get-OCIComputeInstance (known to work on Get-OCIBastion) — poll for now.
    ## TODO: check (Get-Command Get-OCIComputeInstance).Parameters for waiter params
    $deadline = (Get-Date).AddMinutes(5)
    do {
        Start-Sleep -Seconds 5
        $instance = Get-OCIComputeInstance -InstanceId $instance.Id -Profile $OciProfile -ConfigFile $ConfigFile
        Write-Host "  $($instance.LifecycleState) ..."
    } while ($instance.LifecycleState -notin 'RUNNING', 'TERMINATING', 'TERMINATED' -and (Get-Date) -lt $deadline)

    if ($instance.LifecycleState -ne 'RUNNING') {
        throw "Launch did not reach RUNNING within 5 minutes (state: $($instance.LifecycleState))"
    }

    ## Done
    Write-Host "RUNNING: $name"
    $instance | Select-Object DisplayName, Id, LifecycleState, TimeCreated
    if ($Os -eq 'ol9') {
        Write-Host "SSH user on OL9 nodes: opc (via bastion)."
    }
    else {
        Write-Host "SSH user on Ubuntu nodes: ubuntu (Bastion agent unavailable on Ubuntu — access via ctl node)."
    }
}
catch {
    ## What else can we do?
    throw "Launch_Node.ps1: $_"
}
finally {
    ## START: generic section

    ## To Maximize possible clean ups, continue on error
    $ErrorActionPreference = "Continue"

    ## Nothing persistent is created at script level — no temp files to remove here

    ## Done, restore settings
    $ErrorActionPreference = $UserErrorActionPreference
    ## END: generic section

    Write-Verbose "Launch_Node.ps1: end"
}
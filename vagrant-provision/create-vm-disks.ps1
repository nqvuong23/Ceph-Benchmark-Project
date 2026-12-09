#Requires -Version 5.1
<#
.SYNOPSIS
  Creates the second .vmdk for ceph-01..03 and ops-01 under .vm-disk/.
  client-01 and client-02 stay single-disk.

.DESCRIPTION
  Vagrant only attaches these disks; it does not create them. Run this once
  before the first `vagrant up`. Safe to re-run: a disk that already exists is
  left untouched, so this never destroys OSD data.

  Keep the $disks list below in sync with NODES in the Vagrantfile.

  -t 0 creates a single growable file, so a 25 GB disk only consumes what is
  actually written to it.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File vagrant-provision\create-vm-disks.ps1

.EXAMPLE
  .\vagrant-provision\create-vm-disks.ps1 -VdiskManager 'D:\VMware\vmware-vdiskmanager.exe'
#>
[CmdletBinding()]
param(
    [string]$VdiskManager = 'C:\Program Files (x86)\VMware\VMware Workstation\vmware-vdiskmanager.exe',
    [string]$OutDir
)

$ErrorActionPreference = 'Stop'

if (-not $OutDir) {
    $OutDir = Join-Path (Split-Path -Parent $PSScriptRoot) '.vm-disk'
}

# Name -> file name without extension. Size as a STRING so PowerShell does not
# expand 25GB into 26843545600 before vmware-vdiskmanager sees it.
$disks = @(
    @{ Name = 'ceph-01-osd';      Size = '25GB' }
    @{ Name = 'ceph-02-osd';      Size = '25GB' }
    @{ Name = 'ceph-03-osd';      Size = '25GB' }
    @{ Name = 'ops-01-backup';    Size = '15GB' }
)

if (-not (Test-Path -LiteralPath $VdiskManager)) {
    throw "vmware-vdiskmanager.exe not found at '$VdiskManager'. Pass -VdiskManager with the full path."
}

if (-not (Test-Path -LiteralPath $OutDir)) {
    New-Item -ItemType Directory -Path $OutDir | Out-Null
    Write-Host "created directory $OutDir"
}

foreach ($d in $disks) {
    $path = Join-Path $OutDir ($d.Name + '.vmdk')

    if (Test-Path -LiteralPath $path) {
        Write-Host ("skip    {0}.vmdk (already exists)" -f $d.Name)
        continue
    }

    Write-Host ("create  {0}.vmdk ({1})" -f $d.Name, $d.Size)
    & $VdiskManager -c -s $d.Size -a lsilogic -t 0 $path
    if ($LASTEXITCODE -ne 0) {
        throw "vmware-vdiskmanager failed for $path (exit code $LASTEXITCODE)"
    }
}

Write-Host ''
Write-Host "Disks in $OutDir :"
Get-ChildItem -LiteralPath $OutDir -Filter *.vmdk |
    Select-Object Name, @{ Name = 'SizeOnDiskMB'; Expression = { [math]::Round($_.Length / 1MB, 1) } } |
    Format-Table -AutoSize

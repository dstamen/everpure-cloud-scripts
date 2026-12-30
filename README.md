# Everpure Cloud Scripts

Sample scripts for Everpure Cloud Dedicated (formerly Pure Cloud Block Store) and the hosts that connect to it. They are samples, not a supported product. Read a script and try it on a test host before you use it in production.

## Connect a Host

| Script | Use it to |
| --- | --- |
| [`initialize-iscsi-windows.ps1`](windows/initialize-iscsi-windows.ps1) | Check or apply the iSCSI and MPIO best practices on Windows Server, then connect it to the array's iSCSI targets. Changes nothing by default |
| [`initialize-iscsi-linux.sh`](linux/initialize-iscsi-linux.sh) | Check or apply the iSCSI and multipath best practices on Linux, then connect it to the array's iSCSI targets. Changes nothing by default |

Both scripts work in the same order:

1. Apply the best practices. Restart Windows if the script asks you to. The script prints the host's IQN.
2. On the array, create a host with that IQN and connect a volume to it.
3. Connect the host to the array's iSCSI targets.

The array refuses the iSCSI login until step 2 is done. The scripts never create volumes or format disks.

Tested on Windows Server 2016 and 2022, Ubuntu 24.04 and RHEL 9 VMs in Azure.

## Troubleshoot iSCSI on Windows

| Script | Use it to |
| --- | --- |
| [`Get-IscsiSessionDiag.ps1`](windows/Get-IscsiSessionDiag.ps1) | Find out why the number of iSCSI sessions keeps growing. Collects read-only iSCSI, MPIO, network and event log details into a zip file |
| [`Remove-UnboundIscsiSessions.ps1`](windows/Remove-UnboundIscsiSessions.ps1) | Clean up extra sessions that are not bound to an initiator IP |
| [`Remove-IscsiFavoriteTargets.ps1`](windows/Remove-IscsiFavoriteTargets.ps1) | Stop a host from reconnecting to old or duplicate targets after a restart |

## Plan an Azure Deployment

| Script | Use it to |
| --- | --- |
| [`Get-AzZoneMapping.ps1`](azure/Get-AzZoneMapping.ps1) | Put an array and its hosts in the same physical availability zone when they are in different subscriptions |

## Before You Start

- Run `Get-Help .\<script>.ps1 -Full` for parameters and examples, or `./initialize-iscsi-linux.sh --help` on Linux.
- The Windows scripts need an elevated PowerShell session. Those that change something support `-WhatIf`.
- `Get-AzZoneMapping.ps1` needs the `Az` modules and a `Connect-AzAccount` sign-in.

More samples: [purestoragecloud-scripts](https://github.com/PureStorage-OpenConnect/purestoragecloud-scripts)

## License

[Apache 2.0](LICENSE)

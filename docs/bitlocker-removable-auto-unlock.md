# BitLocker removable drives: auto-unlock and write access

Background for `scripts/bitlocker/Enable-RemovableDriveAutoUnlock.ps1`.

## The symptom

A user inserts a BitLocker To Go drive and unlocks it with its password, but the drive stays
read-only with:

> Group policy requires that for this drive to be writable, either auto-unlock must be set or a
> smart card must be used. A password alone is not sufficient.

The Group Policy settings for removable data drives can deny write access to drives that are not
protected in a way the policy accepts. Other policy settings can further limit which protectors
count.

## What auto-unlock changes

Auto-unlock stores a key for the removable drive on the **computer's** BitLocker-protected
operating system volume. After it is enabled, the drive unlocks automatically on that computer,
and the policy treats it as unlocked by an approved method. Consequences:

* It applies to **one computer**. The same drive still needs its password on other computers.
* The OS volume must be BitLocker-protected (the script checks this and exits with code 11 if it
  is not).
* Anyone who can sign in to that computer can read the drive without the password. Only enable it
  on computers where that is acceptable.
* On multi-user hosts (for example RDS session hosts), any user who can start the self-service
  action can enable auto-unlock for a drive that another user unlocked. Do not publish the action
  on shared hosts.
* Only drives that Windows reports as removable (`Win32_LogicalDisk` DriveType 2) are handled.
  USB hard disks and SSDs that report as fixed drives are skipped.

## Running it as a self-service action

The script is designed to run as SYSTEM from an endpoint management tool's self-service portal:

1. The user inserts the approved drive and unlocks it with its password.
2. The user runs the self-service action, which calls:
   `powershell.exe -NoProfile -ExecutionPolicy Bypass -File Enable-RemovableDriveAutoUnlock.ps1 -Confirm:$false`
3. The action output shows which drives were changed. Exit code 10 means no eligible drive was
   found, and the output explains why for each removable drive (locked, not encrypted, or already
   enabled).

Enabling auto-unlock normally requires administrative rights, which is why the tool runs as
SYSTEM rather than as the user.

## When the drive is still read-only

Auto-unlock satisfies only the BitLocker policy check. Other controls can still block writes:

* device control or data-loss-prevention software that allows a drive model read-only;
* the "Deny write access to removable drives not protected by BitLocker" setting combined with a
  drive encrypted under settings the current policy does not accept: re-encrypting the drive under
  the current policy can be required;
* hardware-encrypted USB drives, which BitLocker does not manage and which this tool does not
  apply to.

## Microsoft references

* [BitLocker policy settings: removable data drives](https://learn.microsoft.com/windows/security/operating-system-security/data-protection/bitlocker/configure)
* [Enable-BitLockerAutoUnlock](https://learn.microsoft.com/powershell/module/bitlocker/enable-bitlockerautounlock)
* [manage-bde autounlock](https://learn.microsoft.com/windows-server/administration/windows-commands/manage-bde-autounlock)

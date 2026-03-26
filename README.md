# Remote-CleanProfiles.ps1

**Safely delete inactive "numeric" user profiles** (e.g., `1234A`) on remote Windows PCs via PsExec. Scans Recent/Temp/Explorer timestamps (>30 days default). Removes folders **and** registry entries as SYSTEM. **No WinRM or file copies needed.**

## 🚨 **CRITICAL WARNINGS**
- **IRREVERSIBLE**: Permanently deletes data. No backups/Recycle Bin.
- **TEST FIRST**: Run on VM/lab PC. Loaded profiles skipped.
- **Admin Only**: Requires Domain Admin + SMB 445 access.
- **Reboot recommended** post-run for full cleanup.

## Usage
```powershell
.\remoteclean.ps1 -InactiveDays 60 -ComputerName remotehost
```

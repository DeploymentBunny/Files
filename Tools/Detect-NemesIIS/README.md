# Detect-TSxNemesIIS

Read-only triage for CVE-2026-142748 (NemesIIS), affecting IIS with ASP.NET **Framework**. Run from 64-bit Windows PowerShell 5.1:

```powershell
# Check the local server.
.\Detect-TSxNemesIIS.ps1

# Check several remote servers using PowerShell Remoting.
.\Detect-TSxNemesIIS.ps1 -ComputerName SERVER01,SERVER02

# Save a CSV report for the local server or remote servers.
.\Detect-TSxNemesIIS.ps1 -ComputerName SERVER01,SERVER02 -CsvOutput
```

Without `-ComputerName`, the local server is checked. Remote checks require PowerShell Remoting/WinRM and administrator access on each target; run elevated for a local check. A failed remote connection is included as an unknown result rather than omitted. Results are collected one server at a time.

By default, the script shows only a color-coded text summary. `-Since (Get-Date).AddDays(-90)` changes the log search period from its default of 30 days. With `-CsvOutput`, it writes `Detect-TSxNemesIIS.csv` beside the script, replacing an existing file of that name. The script directory must be writable.

The CSV uses the local Windows list separator and UTF-8 so it can be opened in Excel. Each server has a summary row followed by rows for files, process and IIS log findings, log coverage, and warnings. Long evidence is split across numbered rows. Text that could be interpreted as an Excel formula is prefixed with an apostrophe.

It does not send requests to IIS or modify the target server. Reports can contain sensitive process command lines and user names; protect them accordingly.

## Color-coded summary

In interactive mode, an English summary is shown in the console; no report object is emitted.

| Color | Meaning |
|---|---|
| Cyan | Files on disk are updated and no direct IIS child executable or suspicious request was found. |
| Red | Files are older than the security update, a direct IIS child executable or suspicious request was found, or the update status cannot be determined. |

Cyan does not prove that the server is clean or that IIS is using the updated files. Check the restart and any warnings about missing logs. A shell finding may be legitimate and needs investigation. When a shell or suspicious request is found, the summary also shows local accounts and scheduled tasks created in the last 24 hours.

## Pending restart and active log files

The text summary and CSV report show pending restart status as `Yes`, `No`, or `Unknown`. The check reads Windows Update and component servicing restart markers and pending file rename operations. Reasons and read errors are included. These markers do not cover every product-specific restart requirement. A pending restart does not prove an attack, and no marker does not prove IIS has loaded the updated files.

IIS configuration and log files are opened read-only with read/write/delete sharing, allowing access while a compatible writer is using them. The script does not modify the files or stop the writer. A process that denies read sharing, an exclusive lock, or insufficient permissions can still prevent access; those failures are reported. Files being written may change during the scan, so this is not a consistent forensic snapshot.

## Exposure assessment

The script compares installed Framework and GAC `System.Web.dll` file versions with the December 2026 fixed versions for known OS builds and .NET versions. A file below the threshold is **PotentiallyVulnerable**: the check is deliberately conservative and does not prove that ASP.NET is enabled, reachable, or actually using that file. Apply the appropriate Microsoft update.

**UpdatedOnDiskVerifyRestart** only means all discovered files are at or above the known fixed versions. It does not verify loaded assemblies, pending updates, application configuration, reachability, or every possible servicing layout. Restart the server as recommended by Microsoft and verify patching against its advisory. **Unknown** requires manual investigation; unsupported OS/build/version combinations, missing files, or read errors must never be treated as patched. **IISNotDetected** means the W3SVC service registration was not found, not that every possible web server has been assessed.

The version table reflects available information on 9 December 2026 and must be maintained as Microsoft updates its guidance. Later security updates may supersede these versions.

## Shell evidence

The script looks for any executable started directly by `w3wp.exe`, in Security event 4688, Sysmon event 1, and currently running processes. Review event times, parent, user, command line and record IDs with other telemetry. Such processes can be legitimate, including ASP.NET compiler processes, and do not by themselves prove exploitation or link it to NemesIIS.

It also scans accessible IIS W3C log files in the default and configured log directories for request URLs containing recognizable process-start code. It reads the configured `#Fields` for each log and applies `-Since` to the UTC event time. The report includes the source address, HTTP status, file and line; the CSV also contains the original log entry. An HTTP 200 response means the request received a successful HTTP response, **not** that the command definitely ran. Treat the request as an incident indicator and corroborate execution using process, EDR and application evidence.

URI paths and queries are also checked for references to `powershell.exe`, `pwsh.exe`, `cmd.exe`, `wsh.exe`, `wscript.exe`, `cscript.exe`, `whoami.exe`, `bash.exe`, `sh.exe`, `mshta.exe`, `rundll32.exe`, and `regsvr32.exe`. Common command forms without `.exe`, such as `cmd /c`, `powershell -Command`, and script-host calls with script filenames, are checked too, along with `WScript.Shell` and `Shell.Application`. Matching is case-insensitive, with two URL-decoding passes, `%u` decoding and Unicode normalization. These deliberately broad indicators can include legitimate downloads or documentation requests: they trigger red investigation results, not a claim that a shell ran. They cannot detect every obfuscated or unknown invocation.

Only recognizable patterns in locally available, uncompressed W3C logs are checked. Disabled logging, missing URI fields, non-W3C formats, deleted or archived logs, HTTPERR logs, upstream proxy or WAF logs, encoded or different payloads and in-memory execution can be missed. Configured directories and read errors are reported. A missing finding is not evidence that an attack did not occur.

**NoDirectChildFoundNotProofOfSafety** is not a clean bill of health. Logs may be disabled, missing, inaccessible, cleared, overwritten or lack process-creation auditing. `EventLogs` reports errors, event counts and oldest retained event, but even an apparently complete log cannot prove that auditing was enabled throughout the period. Security 4688 needs process-creation auditing; command lines require the corresponding audit policy. Sysmon must have recorded process creation. Logging and EDR/WAF telemetry may reside elsewhere.

This is not a general web-shell or incident-compromise scanner: it cannot find in-process code execution, indirect descendants, processes that exited without recorded events, or all web shells. Investigate suspected compromise with incident-response and EDR tooling; patching does not remove a compromise.

## Follow-up after a shell finding

When a direct shell child or suspicious IIS request is found, the script searches the **local** logs for the last 24 hours, independently of `-Since`:

- Security event 4720: user account created.
- Security event 4698 and Task Scheduler Operational event 106: scheduled task created.

The report includes event data, timestamp and record ID for each finding. A task may appear in both logs; neither event establishes that the shell created it or that it is malicious. Creation and subsequent deletion are visible only if the corresponding events were recorded and retained. The Security log needs the relevant account-management and scheduled-task audit policies; the Task Scheduler Operational log must be enabled. Check each log's `Issues` and retention information. No events does not prove that no accounts or tasks were created.

The script does not query other hosts, domain controllers or cloud directories. Domain account creation may appear only on a domain controller; investigate those logs separately. If no shell is found, the follow-up is not run and its status is `NotRunNoShellFinding`.

## Sources

- [Microsoft security advisory](https://msrc.microsoft.com/update-guide/vulnerability/CVE-2026-142748)
- [Microsoft guidance and WAF mitigations](https://techcommunity.microsoft.com/blog/azurenetworksecurityblog/addressing-cve-2026-142748-upgrade-guidance-and-azure-waf-mitigations/4580359)
- [Microsoft KB5137282 and its file information](https://support.microsoft.com/help/5137282)
- [Searchlight Cyber disclosure](https://www.slcyber.io/research/nemesiis)

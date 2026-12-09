# Detect-TSxNemesIIS

Read-only triage for CVE-2026-142748 (NemesIIS), affecting IIS with ASP.NET **Framework**. Run from 64-bit Windows PowerShell 5.1:

```powershell
# Check the local server.
.\Detect-TSxNemesIIS.ps1

# Check several remote servers using PowerShell Remoting.
.\Detect-TSxNemesIIS.ps1 -ComputerName SERVER01,SERVER02

# Save a CSV report for the local server or remote servers.
.\Detect-TSxNemesIIS.ps1 -ComputerName SERVER01,SERVER02 -CsvOutput

# Search the last 90 days instead of the default 30 days.
.\Detect-TSxNemesIIS.ps1 -Since (Get-Date).AddDays(-90)
```

Without `-ComputerName`, the local server is checked. Remote checks require PowerShell Remoting/WinRM and administrator access on each target; run elevated for a local check. A failed remote connection is included as an unknown result rather than omitted. Results are collected one server at a time.

| Parameter | What it does |
|---|---|
| `-ComputerName` | Checks one or more remote servers using the current credentials. Omit it to check locally. |
| `-Since` | Sets the start of the historical process, IIS/HTTPERR, service and file-change search. Defaults to 30 days ago; future dates are rejected. Account/task follow-up always covers the last 24 hours. |
| `-CsvOutput` | Writes the detailed CSV report instead of the interactive text summary. |

By default, the script shows only a color-coded text summary. `-Since (Get-Date).AddDays(-90)` changes the log search period from its default of 30 days. With `-CsvOutput`, it writes `Detect-TSxNemesIIS.csv` beside the script, replacing an existing file of that name. The script directory must be writable.

Progress messages show the Windows event log being checked and the number of events examined during large searches. IIS scanning shows directory enumeration, file counts and line counts. A large log collection can take time; `-Since` filters entries by their timestamp, not by the log filename. Progress messages can also appear in CSV mode, but no report objects are printed.

## Reading the CSV in Excel

The CSV uses the exporting computer's Windows list separator and UTF-8. Open it in Excel, enable filters, and start with rows where `Type` is `Summary`. If Excel opens it in a single column, import it using **Data > From Text/CSV** and select the separator used on the exporting computer.

Each server has a summary row followed by rows for files, process and IIS log findings, log coverage, pending restart reasons, and warnings. The server-level status is repeated on each row so filtering does not lose that context.

| Column | Meaning |
|---|---|
| `Server` | Computer that was checked. |
| `Result` | `INVESTIGATE`, `UPDATE REQUIRED`, `RESTART AND VERIFY`, `INCOMPLETE CHECK`, `UPDATED ON DISK`, or `UNKNOWN`. |
| `Update` | Whether the checked files contain the security update. |
| `Shell` | Whether an executable in an observed IIS process chain was found. Suspicious HTTP requests and persistence-review findings are listed separately. |
| `PendingReboot` | `Yes`, `No`, or `Unknown`. |
| `Coverage` | `Limited` when collection has gaps or historical continuity cannot be established; never treat it as a clean result. |
| `Type` | Summary, file check, process, suspicious request, account/task creation, coverage, or warning. |
| `Time` | Timestamp for the row, formatted as `yyyy-MM-dd HH:mm:ss`. IIS and HTTPERR request times are UTC; other timestamps retain their source time basis. |
| `Item` | File, process, account/task name, or request client, HTTP status and detection indicators. |
| `Source` | Log file and line number, event log and record ID, or another evidence source. |
| `Details` | Evidence or explanation, including the original IIS log entry for suspicious requests. |
| `Action` | Recommended next step for the server. |

`INVESTIGATE` takes priority when a process, suspicious request or persistence-review finding is found, even if an update is also missing. `RESTART AND VERIFY` indicates an older mapped ASP.NET module when no higher-priority finding applies. `INCOMPLETE CHECK` means the absence of findings is inconclusive, not that an attack was found. Check `Update`, `PendingReboot` and the coverage rows. Long evidence is split into numbered rows of up to 30,000 characters per details field. Text that could be interpreted as an Excel formula is prefixed with an apostrophe.

It does not send requests to IIS or modify the target server. Reports can contain sensitive process command lines and user names; protect them accordingly.

## Color-coded summary

In interactive mode, an English summary is shown in the console; no report object is emitted.

| Color | Meaning |
|---|---|
| Cyan | Updated disk files, no investigation findings, and no reported coverage gaps. |
| Red | An update/restart needs attention, investigation findings exist, or collection is incomplete. Red alone does **not** mean compromise. |
| Yellow restart message | A restart is pending, or its status could not be determined. |

Cyan does not prove that the server is clean. This read-only scan cannot establish uninterrupted historical logging, so normal assessments currently report limited coverage and use red, even when disk files are updated and no attack evidence is found. The text explains the reason. The main status color does not change just because a restart is pending; read the separate restart message. Process and persistence findings may be legitimate. Account/task follow-up is shown after process, request or persistence-review findings. Displayed timestamps use `yyyy-MM-dd HH:mm:ss`; request timestamps are explicitly labelled UTC.

## Pending restart and active log files

The text summary and CSV report show pending restart status as `Yes`, `No`, or `Unknown`. The check reads Windows Update and component servicing restart markers and pending file rename operations. Reasons and read errors are included. These markers do not cover every product-specific restart requirement. A pending restart does not prove an attack, and no marker does not prove IIS has loaded the updated files.

IIS configuration and log files are opened read-only with read/write/delete sharing, allowing access while a compatible writer is using them. The script does not modify the files or stop the writer. A process that denies read sharing, an exclusive lock, or insufficient permissions can still prevent access; those failures are reported. Files being written may change during the scan, so this is not a consistent forensic snapshot.

## Exposure assessment

The script compares installed Framework and GAC `System.Web.dll` file versions with the December 2026 fixed versions for known OS builds and .NET versions. A file below the threshold is **PotentiallyVulnerable**: the check is deliberately conservative and does not prove that ASP.NET is enabled, reachable, or actually using that file. Apply the appropriate Microsoft update.

**UpdatedOnDiskVerifyRestart** only means all discovered files are at or above the known fixed versions. Loaded modules are assessed separately; the disk status does not establish runtime status, application configuration, reachability, or every servicing layout. Restart the server as recommended by Microsoft and verify patching against its advisory. **Unknown** requires manual investigation; unsupported OS/build/version combinations, missing files, or read errors must never be treated as patched. **IISNotDetected** means the W3SVC service registration was not found, not that every possible web server has been assessed.

### Running IIS workers

The script enumerates visible `System.Web.dll` and `System.Web.ni.dll` modules in each running `w3wp.exe`. It opens the process with read/query rights and reads the **mapped PE version resource from memory**, rather than assuming the current file at the module path is the loaded version. It compiles a small in-memory Windows API helper using `Add-Type`; it does not inject code, attach a debugger, stop workers, or write process memory.

`OlderModuleReported` means the mapped resource version is below the known fixed version. This can reveal an old worker after disk files have been updated: patch/restart and verify again. `UpdatedModuleReported` describes version metadata, not code integrity. Access denial, exited workers, inaccessible/discarded resources, unsupported versions, module-enumeration/bitness restrictions, and workers without a visible System.Web module are reported as unknown or coverage gaps. No running workers means runtime patching could not be checked. Hidden/manual mappings, modified code and unobservable CLR assemblies remain outside this check.

The version table reflects available information on 9 December 2026 and must be maintained as Microsoft updates its guidance. Later security updates may supersede these versions.

## Shell evidence

The script reconstructs executable descendant chains rooted in `w3wp.exe`, using Security event 4688, Sysmon event 1, and currently running processes. For example, `w3wp.exe -> cmd.exe -> powershell.exe -> whoami.exe` is reported with the available commands and record IDs. Such processes can be legitimate, including ASP.NET compiler processes, and do not by themselves prove exploitation or link it to NemesIIS.

Sysmon ancestry uses process/parent GUIDs. Security ancestry uses normalized hexadecimal/decimal PIDs, image names and event order; a newer creation record replaces an earlier use of that PID. This is best-effort correlation, not an immutable identity: missing events can conceal PID reuse. Live ancestry requires parent creation times no later than their children and rejects cycles/reused newer parents. Roots/ancestors that exited or started before the window, missing parent images/IDs, unrecorded events, parent spoofing and in-process execution can prevent or mislead reconstruction. Chains are built within each event source, not guessed across unrelated logs.

It also scans accessible IIS W3C log files in the default and configured log directories for request URLs containing recognizable process-start code. It reads the configured `#Fields` for each log and applies `-Since` to the UTC event time. The report includes the source address, HTTP status, file and line; the CSV also contains the original log entry. An HTTP 200 response means the request received a successful HTTP response, **not** that the command definitely ran. Treat the request as an incident indicator and corroborate execution using process, EDR and application evidence.

The IIS scan runs two independent checks:

- **Command or process reference**: shell/tool names or recognizable process-start code.
- **CVE-2026-142748 exploit pattern**: a compiler-directive breakout pattern adapted from Microsoft's Front Door WAF guidance. This can flag an exploitation attempt even when no shell name appears in the URL.

Each suspicious entry shows one or both indicators in the console and CSV. The exploit-pattern check examines the original request and up to two decoded forms, including Unicode and selected legacy single-byte character representations. It is a pattern match, not an active exploit test or proof of successful exploitation. Suspicious entries with an unreadable timestamp are retained with a warning instead of silently discarded.

URI paths and queries are also checked for references to `powershell.exe`, `pwsh.exe`, `cmd.exe`, `wsh.exe`, `wscript.exe`, `cscript.exe`, `whoami.exe`, `bash.exe`, `sh.exe`, `mshta.exe`, `rundll32.exe`, and `regsvr32.exe`. Common command forms without `.exe`, such as `cmd /c`, `powershell -Command`, and script-host calls with script filenames, are checked too, along with `WScript.Shell` and `Shell.Application`. Matching is case-insensitive, with two URL-decoding passes, `%u` decoding and Unicode normalization. These deliberately broad indicators can include legitimate downloads or documentation requests: they trigger red investigation results, not a claim that a shell ran. They cannot detect every obfuscated or unknown invocation.

Only recognizable patterns in locally available, uncompressed logs are checked. Disabled logging, missing URI fields, non-W3C formats, deleted or archived logs, upstream proxy or WAF logs, encoded or different payloads and in-memory execution can be missed. Configured directories and read errors are reported. A missing finding is not evidence that an attack did not occur.

### HTTPERR and coverage

HTTP.sys error logs are scanned with the same two independent request checks. The default directory is `%windir%\System32\LogFiles\HTTPERR`. When `HKLM:\SYSTEM\CurrentControlSet\Services\HTTP\Parameters\ErrorLoggingDir` is set, its `HTTPERR` subdirectory is checked instead. `EnableErrorLogging=0`, missing directories, unreadable settings/files, malformed rows and timestamps are reported. These registry values describe configured settings, not proof that the driver has reloaded them.

HTTPERR uses its own `#Fields` header, particularly `cs-uri`; request times are UTC and filtered using `-Since`. Findings include client, status, rejection reason and source file/line. These rejected requests can be absent from IIS W3C logs. They indicate an attempt, **not successful execution**.

Both request readers retain row counts and the oldest/newest readable timestamps, including rows before `-Since`. CSV coverage rows show the observed ranges. Event coverage reports enabled state, records examined and oldest retained event. Missing data, retention shorter than the requested window, parse failures, unreadable live processes/modules and incomplete persistence discovery are explicit coverage gaps. An earliest/latest pair cannot establish continuous coverage between those times, and today's audit policy cannot prove past auditing. The console highlights gaps and the CSV includes each gap separately.

The legacy internal status **NoDirectChildFoundNotProofOfSafety** now covers the expanded chain search and is still not a clean bill of health. Logs may be disabled, missing, inaccessible, cleared, overwritten or lack process-creation auditing. Security 4688 needs process-creation auditing; command lines require the corresponding audit policy. Sysmon must have recorded process creation. Logging and EDR/WAF telemetry may reside elsewhere.

This is not a general web-shell or incident-compromise scanner: it cannot find all in-process execution, processes that exited without recorded events, or all web shells. Investigate suspected compromise with incident-response and EDR tooling; patching does not remove a compromise.

## Persistence review

These read-only checks run on every assessment, independently of a shell finding, over the `-Since` period:

- **New services:** Security 4697 and System 7045, with service name, binary/account details, timestamp and record ID. Current service inventory is not mistaken for creation history; duplicate records from both logs may describe the same installation.
- **IIS configuration:** recent `applicationHost.config` modification.
- **IIS modules:** recently modified native module images registered in that configuration, including location-scoped registrations.
- **Web roots:** recently modified configuration, web-code and executable/script files under discovered site/application virtual-directory roots. Included extensions are `.config`, `.asp`, `.aspx`, `.ascx`, `.ashx`, `.asmx`, `.asax`, `.cshtml`, `.vbhtml`, `.php`, `.jsp`, `.jspx`, `.js`, `.dll`, `.exe`, `.ps1`, `.vbs`, `.bat` and `.cmd`.

These are **changes requiring review**, not malware verdicts or proof that a shell caused them. Patching, deployments and normal administration can generate findings. File checks use last-write times, not an authoritative creation/change journal or a known-good baseline. Deleted/timestomped files, removed registrations, managed modules, delegated configuration and changes in other locations may be missed. Reparse points are skipped with warnings; inaccessible paths are reported. Large web roots can make this review slow. No files are altered, quarantined or deleted.

## Follow-up after a process or request finding

When an IIS process-chain, suspicious IIS/HTTPERR request or persistence-review finding is found, the script searches the **checked server's local** logs for the last 24 hours, independently of `-Since`:

- Security event 4720: user account created.
- Security event 4698 and Task Scheduler Operational event 106: scheduled task created.

The report includes event data, timestamp and record ID for each finding. A task may appear in both logs; neither event establishes that the shell created it or that it is malicious. Creation and subsequent deletion are visible only if the corresponding events were recorded and retained. The Security log needs the relevant account-management and scheduled-task audit policies; the Task Scheduler Operational log must be enabled. Check each log's `Issues` and retention information. No events does not prove that no accounts or tasks were created.

The follow-up does not automatically query other hosts, domain controllers or cloud directories. Domain account creation may appear only on a domain controller; investigate those logs separately. Without any of the triggering findings above, follow-up is not run and its legacy internal status is `NotRunNoShellFinding`.

## External WAF validation

`Validate-TSxNemesIIS.ps1` is a separate, optional check of an HTTP or HTTPS endpoint you are authorized to test, including local IIS at `http://localhost`. It sends a baseline request and two non-executable quote/separator signature probes, not shell commands or a full exploit. It does not replace the server-side assessment. Testing IIS directly does not validate an upstream WAF that the requests bypass.

```powershell
.\Validate-TSxNemesIIS.ps1 -TargetUrl http://localhost

.\Validate-TSxNemesIIS.ps1 -TargetUrl https://example.com -OutputCsv .\requests.csv

# After correlating the TestId values with your WAF logs:
.\Validate-TSxNemesIIS.ps1 -TargetUrl https://example.com `
    -ResultsCsv .\requests.csv -EvidenceCsv .\waf-evidence.csv -OutputCsv .\verified.csv
```

Each request has a unique `TestId` in the `X-WAF-Validation-ID` header. Correlate it with the timestamp and URL in your WAF logs. Evidence CSV columns are `TestId,Action,Rule`. `PASS` requires a correlated block/deny action with a named rule; a correlated allow action is `FAIL`. An HTTP status alone, missing evidence or a connection/TLS failure is `INCONCLUSIVE`. The baseline checks connectivity only. Offline evaluation with `-ResultsCsv` sends no requests. The CSV includes URLs, status, verdict, reason and request errors; redirects are not followed. Default output is `nemesiis-waf-results.csv` in the current directory and is replaced on each run.

## Sources

- [Microsoft security advisory](https://msrc.microsoft.com/update-guide/vulnerability/CVE-2026-142748)
- [Microsoft guidance and WAF mitigations](https://techcommunity.microsoft.com/blog/azurenetworksecurityblog/addressing-cve-2026-142748-upgrade-guidance-and-azure-waf-mitigations/4580359)
- [Microsoft KB5137282 and its file information](https://support.microsoft.com/help/5137282)
- [Searchlight Cyber disclosure](https://www.slcyber.io/research/nemesiis)
- [Microsoft HTTP Server API error logging configuration](https://learn.microsoft.com/en-us/windows/win32/http/configuring-http-server-api-error-logging)

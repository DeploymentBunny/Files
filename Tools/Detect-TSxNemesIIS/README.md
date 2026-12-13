# Detect-TSxNemesIIS

Read-only triage for CVE-2026-142748 (NemesIIS) and the separate CVE-2026-105519 IIS vulnerability published 10 December 2026. Run from 64-bit Windows PowerShell 5.1:

### Full assessment

```powershell
# Check the local server.
.\Detect-TSxNemesIIS.ps1

# Check several remote servers using PowerShell Remoting.
.\Detect-TSxNemesIIS.ps1 -ComputerName SERVER01,SERVER02

# Suppress the text summary; a CSV report is still saved automatically.
.\Detect-TSxNemesIIS.ps1 -ComputerName SERVER01,SERVER02 -CsvOutput

# QuickMode is enabled by default. Disable it to scan older IIS log files too.
.\Detect-TSxNemesIIS+.ps1 -QuickMode:$false
.\Detect-TSxNemesIIS+.ps1 -ComputerName SERVER01,SERVER02 -QuickMode:$false

```

Without `-ComputerName`, the local server is checked. Remote checks require PowerShell Remoting/WinRM and administrator access on each target; run elevated for a local check. A failed remote connection is included as an unknown result rather than omitted. Results are collected one server at a time.

| Parameter | What it does |
|---|---|
| `-ComputerName` | Checks one or more remote servers using the current credentials. Omit it to check locally. |
| `-CsvOutput` | Suppresses the interactive text summary; the CSV report is written with or without this switch. |
| `-QuickMode` | Enabled by default. Reads only IIS log files whose creation time **or** last-write time is on or after 1 December 2026 at 00:00 local time on the target. Use `-QuickMode:$false` to disable it. Other checks, including HTTPERR, are unchanged. |

The script displays its version and writes `<server name>-Detect-TSxNemesIIS.log` beside the script for each server, replacing its previous log. Each log contains the shared execution transcript (including output for other targets) and that server's detailed results in CSV format, including when `-CsvOutput` is not used. If collection fails, the log records the error and an unknown failure report. A temporary transcript is created before collection and removed after the server logs are written; if writing a log fails, the transcript is retained and its path is reported. The script directory must be writable. Parameter-binding errors occur before the script starts and cannot be captured in its log. Protect logs and temporary transcripts: they may contain sensitive server details, command lines and request data.

All historical checks use a fixed start of **1 December 2026 at 00:00 local time** on the checked server. This includes account and scheduled-task follow-up. The start date cannot be changed through a parameter.

`-QuickMode` filters IIS log files by filesystem timestamps before opening them, not by their filenames. Either timestamp qualifies, including an older file modified after the cutoff. With `-QuickMode:$false`, files created before 1 December 2016 are excluded instead. Request timestamps are still checked against the normal search window. The log and CSV coverage identify QuickMode and the number of files skipped. File timestamps can be altered, so excluded files may still contain relevant requests.

Every normal invocation writes `<server name>-Detect-TSxNemesIIS.csv` beside the script for each server, replacing an existing file of that name. Each CSV contains only that server's results. By default, the script also shows a color-coded text summary; `-CsvOutput` suppresses that summary. If collection fails, the CSV records an unknown result and the error, and the invocation still fails. Parameter-binding errors, failure to start logging, and unwritable output paths can prevent CSV creation. CSV export errors are reported and fail the run; collected results remain in the log. For remote checks, the CSV is written on the computer running the script, not on the targets.

After a successful assessment the script creates `<server name>-Detect-TSxNemesIIS.zip` beside the script for each server, replacing an existing archive with that name. Each ZIP contains the server's identically named CSV and execution log, plus entire `.log` files from the default and configured IIS log directories whose creation or last-write time is on or after 1 December 2026 at 00:00 local time on the target. It also contains every file found recursively in each `.NET Framework*\<version>\Temporary ASP.NET Files` directory on the target, if present; these entries are stored under `TemporaryAspNetFiles/<framework>/<version>/`. This collection has no timestamp or file-type filter and can increase archive size substantially. IIS directory structure is preserved under numbered `IISLogs` roots. The IIS log selection is independent of `-QuickMode`; timestamps can be altered and older files can contain newer requests. For remote checks, a new PowerShell Remoting session copies the files to the computer running the script. Temporary copies are made on both the target and the local computer and removed after transfer; sufficient disk space is needed on both. Protect the unencrypted archives, reports and temporary files because they can contain sensitive request data. Active logs can change during collection. Archive failures are reported and fail the run; an earlier archive is not replaced by a failed collection.

Progress messages show the Windows event log being checked and the number of events examined during large searches. Major progress messages are also written as text to the execution transcript; transient per-file progress updates are not. IIS scanning shows aggregate file and row counts rather than listing each log file; findings and errors still identify their source. A large log collection can take time; entries are filtered by timestamp, not by the log filename. Progress messages can also appear in CSV mode, but no report objects are printed. For remote checks, the log is created on the computer running the script, not on the targets.

### Parsing a CSV with PowerShell

`Invoke-TSxParseNemesIIS.ps1` reads the local computer's named CSV beside it by default, falling back to the legacy `Detect-TSxNemesIIS.csv` if the local report is absent, and returns one object per server summary. Specify `-Path` to read a remote server's report or another older report. Comma, semicolon and tab separators are detected automatically; use `-Delimiter` for another separator.

```powershell
$report = .\Invoke-TSxParseNemesIIS.ps1 -Path .\SERVER01-Detect-TSxNemesIIS.csv
$report | Format-Table Server, Result, Coverage, PendingReboot
$report[0].FindingCounts
$report[0].Findings | Format-List
$report[0].CoverageGaps | Format-List
```

`Findings` contains process, request, account, task and persistence-review findings; `Evidence` also retains other and unrecognized row types. `Warnings` includes event parse errors. Long details are retained in order in `DetailsParts`, including any Excel-safety apostrophes added by the exporter. Counts represent findings, not CSV parts. Timestamps remain strings with their original time basis. Neither a finding nor a lack of findings proves compromise or safety; always review coverage and the original evidence.

#### Extracting IIS log lines

From the `Detect-TSxNemesIIS` directory, display just the exported IIS log lines from the CSV beside the parser:

```powershell
.\Invoke-TSxParseNemesIIS.ps1 -IisLogRows |
    Select-Object -ExpandProperty Details
```

To keep the server, timestamp and source alongside each CSV row, specify the report path and retain the objects instead:

```powershell
$iisRows = .\Invoke-TSxParseNemesIIS.ps1 -Path .\SERVER01-Detect-TSxNemesIIS.csv -IisLogRows
$iisRows | Format-Table Server, Time, Source, Details
$iisRows | Select-Object -ExpandProperty Details
```

These are only the IIS requests flagged by detection, not all entries from the IIS logs; HTTPERR requests and coverage rows are excluded. For the new CSV format the parser reconstructs the original report rows from `Verbose`, including Excel-safety apostrophes and numbered parts of long entries. Keep the report's coverage gaps in mind when interpreting an empty result.

Use `-IisLogObject` to parse requests into fields when the report includes their `IisFields` headers. For older reports without those headers, use `-IisLogRows` instead; field names and order cannot be determined reliably from the raw values alone.

## Windows and System.Web patch status

`.\Check-TSxPatchStatus.ps1` compares the local Windows build against the CVE-2026-105519 update thresholds and checks the four standard Framework/Framework64 `System.Web.dll` paths against the CVE-2026-142748 file-version thresholds. Every returned object starts with `ComputerName`, followed by `OSAndDllVersions`, `RestartedAfterUpdates`, and `OverallStatus`, so results for multiple computers are easy to distinguish; for example, use `.\Check-TSxPatchStatus.ps1 | Where-Object OverallStatus -ne 'OK'`. Specify one or more remote computers with `-ComputerName SERVER01,SERVER02`, or pipe computer names or objects with a `ComputerName` property to the script (for example, `$servers | .\Check-TSxPatchStatus.ps1`). Remote checks run sequentially through PowerShell Remoting using the current credentials and require WinRM access. Without `-ComputerName` or pipeline input, the local computer is checked. When the result is not OK it also displays diagnostic details, including detected and minimum versions. Use `.\Check-TSxPatchStatus.ps1 -AsObject` to return the detailed assessment (including the same summary properties) without displaying the diagnostics. Unknown OS builds, missing build revisions, unsupported DLL branches and read errors remain inconclusive. An absent file means only that it was not found at that path. The script does not check GAC copies or loaded worker modules.

The script displays its version on every run; the version is also available as `ScriptVersion` on the detailed object.

The Windows hotpatch and standard thresholds are distinguished for build 26100 and applicable client builds. A build at or above a threshold does not prove that the correct update is installed or active; verify servicing and restart requirements. Updated DLLs are an on-disk result only. Update events and reboot indicators provide context, not proof of a security fix or a clean system.

The overall patch and restart assessment is `OK` when the Windows build meets the standard threshold, all detected DLL versions pass, the last boot is strictly after both the latest detected Windows and .NET update installation events, and the checked restart indicators show no pending restart or errors. Otherwise it reports `UPDATE REQUIRED`, `RESTART REQUIRED`, or `INCONCLUSIVE` with reasons. Hotpatch builds remain inconclusive until verified. The event selection depends on retained Windows Update events and English update titles; absent or unrecognized events cannot establish restart timing. `OK` summarizes only these checks and does not prove every update was detected or that the server is secure.

Threshold sources: [Microsoft's December 2026 security update guide](https://api.msrc.microsoft.com/cvrf/v3.0/cvrf/2026-Dec), the Windows update articles (for example [Server 2022 KB5143584](https://support.microsoft.com/help/5143584), [Server 2025 KB5143580](https://support.microsoft.com/help/5143580), and [Server 2025 hotpatch KB5143588](https://support.microsoft.com/help/5143588)), and the `System.Web.dll` file-information CSVs linked from the applicable .NET update articles (for example [Server 2022 .NET 4.8 KB5137287](https://support.microsoft.com/help/5137287) and [Server 2025 .NET 4.8.1 KB5137282](https://support.microsoft.com/help/5137282)).

## Reading the CSV in Excel

The CSV uses semicolons and UTF-8. Open it in Excel, enable filters, and start with rows where `Event` is `Summary`. If Excel opens it in a single column, import it using **Data > From Text/CSV** and select the semicolon separator.

Each server has one summary row followed by rows for files, process and IIS log findings, log coverage, pending restart reasons, and warnings. `LocalHostname` identifies the assessed server on each row. Log entries without findings do not produce individual CSV rows. The CSV uses semicolons, including a trailing semicolon on each record, and UTF-8.

| Column | Meaning |
|---|---|
| `Timestamp` | Time in UTC, formatted `yyyy-MM-ddTHH:mm:ssZ`; empty if unknown. |
| `Event` | Summary, file check, process, suspicious request, account/task creation, coverage, or warning. |
| `EventDetails` | File, process, account/task name, or request client, status and indicators. |
| `LocalHostname` | Computer that was checked. |
| `LocalIP` | IIS server IP when present in the request log. |
| `RemoteHostname` | Empty when not available. |
| `RemoteIP` | Request client IP when available. |
| `User` | IIS user or recorded event actor when available. |
| `DataSource` | Log path and line, event log and record ID, or another evidence source. |
| `Comment` | Evidence or explanation; summary rows include status and recommended action. |
| `Verbose` | JSON retaining the original structured report row for the report parser. |

`INVESTIGATE` takes priority when a process or suspicious request is found, even if an update is also missing. IIS 8.5 or older produces `UPGRADE REQUIRED` unless investigation takes priority; its warning and upgrade advice remain visible in either case. `RESTART AND VERIFY` indicates an older mapped ASP.NET module when no higher-priority finding applies. `REVIEW CHANGES` identifies persistence-related changes that may be legitimate; it is not an attack verdict. Update, restart and unknown states take priority over changes, which remain in the detailed rows and action. `INCOMPLETE CHECK` means the absence of findings is inconclusive, not that an attack was found. Review the separate `Coverage` column even for other results. Long evidence is split into numbered rows of up to 30,000 characters per details field. Text that could be interpreted as an Excel formula is prefixed with an apostrophe.

It does not send requests to IIS or change the target server's configuration. The Windows optional-feature query may write normal DISM servicing logs. Reports can contain sensitive process command lines and user names; protect them accordingly.

## Color-coded summary

In interactive mode, an English summary is shown in the console; no report object is emitted.

Before the results title block, the summary shows the target computer name, Windows operating system name and version (from `Win32_OperatingSystem`), and the registry build number including its update revision. Unavailable information is explicitly shown as unknown, and collection errors are retained in the report.

The summary ends with the full path of the server-named CSV containing the detailed file versions, findings and errors; the same detailed results are also appended to the log.

ASP.NET feature information lists only each feature name and state (for example, `IIS-ASPNET: Disabled` and `IIS-ASPNET45: Disabled`), without an aggregate feature-status heading.

After the common IIS and ASP.NET feature information, the summary has three distinct sections:

- **CVE-2026-142748 (NemesIIS)**: .NET Framework disk-file assessment, loaded System.Web module versions, and counts of matching NemesIIS request indicators in IIS and HTTPERR logs.
- **CVE-2026-105519 (IIS path equivalence)**: a system-level Forms Authentication presence check, a plain-English update decision, next step and counts of requests flagged for review. Forms Authentication presence produces a yellow warning regardless of application settings, ASP.NET IIS feature state or update build.
- **Shared evidence, restart and coverage**: restart status, process findings, request details, coverage gaps and conditional follow-up. These findings do not establish which CVE, if any, was exploited.

Each CVE section states what is checked. A request matching both CVE indicator sets is counted in both sections but its details are displayed once in the shared section. Command references alone are not attributed to either CVE. Zero indicators only describes the readable logs, not proof of safety. CSV rows and collection behavior are unchanged by this presentation.

The main results title block and closing separator line are always yellow. The closing line ends with `(\_/)` at the right edge of the 60-character border. Both CVE headings and the shared-evidence heading, including the dashed lines above and below them, are also yellow. Status messages retain their severity colors.

The no-process-found message uses the console's default color, independent of update warnings. It does not indicate that the server is clean.

The CVE-2026-142748 disk-update message uses the console's default color for updated files, red for outdated files and yellow for an unknown assessment. Its color is independent of other findings and the other CVE's update status; restart verification and loaded-module checks still apply.

For CVE-2026-105519, `UPDATE REQUIRED` shows the current and minimum required Windows builds and advises updating and restarting. `VERIFY UPDATE` means a possible hotpatch needs confirmation; `RESTART REQUIRED` means the checked build meets the threshold but a restart is pending. `VERIFY RESTART` still requires confirmation of the applicable update and restart; it is not a declaration of protection. Unknown or unassessed builds are stated explicitly. Detailed product type, revision thresholds and hotpatch limitations remain in the CSV and detailed log.

### Forms Authentication system presence

The script inspects `System.Web.dll` metadata for `System.Web.Security.FormsAuthenticationModule` without executing the module. Candidates are the standard .NET Framework 2.0/4.x paths for both bitnesses, plus System.Web copies discovered by the existing Framework/GAC file inventory. The presence check stops after the first verified match; it is not an inventory of every installed copy. This check is independent of whether the ASP.NET IIS features are enabled. No application configuration is read for this check.

- `Present`: the module type was found. The console displays `WARNING: Forms Authentication is present on this system`, and CSV/log output includes a `Forms Authentication warning` row with the matching file path. Presence alone does not prove application use, vulnerability or exploitation; it is a warning to review possible exposure.
- `NotFound`: the module was not found in the checked installations and file discovery completed without reported errors. This is limited to the inspected locations, not proof of system safety.
- `Unknown`: file discovery or metadata inspection was incomplete and no presence evidence was found. Failures are retained as warnings and coverage gaps, never interpreted as absence.

The presence warning does not by itself trigger incident follow-up, label the host as compromised or override a higher-priority update/request finding. It prevents a cyan console status, while the CSV keeps the existing update result and adds the warning and review advice.

| Color | Meaning |
|---|---|
| Cyan | Updated disk files, no Forms Authentication presence warning, no investigation findings, and no reported coverage gaps. |
| Red | Legacy IIS, an update or loaded module needs attention, or process/request investigation indicators exist. Red alone does **not** mean compromise. |
| Yellow | The check is incomplete or unknown, changes need review, or a restart is pending/unknown. |

Cyan does not prove that the server is clean: this read-only scan cannot establish uninterrupted historical logging. General limitations are separate from observed gaps and appear in the detailed report as `Coverage limitation` rows. Missing optional Sysmon or HTTPERR logs and an idle server with no IIS workers are informational, not gaps; the corresponding history or loaded versions remain unavailable. Access failures, disabled logging, unreadable events and other actual collection problems remain gaps. Multiple event parse failures are summarized in the console, with every record ID and error retained in the detailed log and CSV. The CVE-2026-105519 build assessment can change the main color when an update is below threshold, uncertain or pending restart; always read the separate restart message. Process and persistence findings may be legitimate. Service, persistence, account and task follow-up runs only after a process or request indicator; the summary records when it was skipped. Displayed timestamps use `yyyy-MM-dd HH:mm:ss`; request timestamps are explicitly labelled UTC.

## Pending restart and active log files

The text summary and CSV report show pending restart status as `Yes`, `No`, or `Unknown`. The check reads Windows Update and component servicing restart markers and pending file rename operations. Reasons and read errors are included. These markers do not cover every product-specific restart requirement. A pending restart does not prove an attack, and no marker does not prove IIS has loaded the updated files.

IIS configuration and log files are opened read-only with read/write/delete sharing, allowing access while a compatible writer is using them. The script does not modify the files or stop the writer. A process that denies read sharing, an exclusive lock, or insufficient permissions can still prevent access; those failures are reported. Files being written may change during the scan, so this is not a consistent forensic snapshot.

## Exposure assessment

The installed IIS version comes from `HKLM:\SOFTWARE\Microsoft\InetStp`; the separate W3SVC state indicates whether the IIS service is currently running. A stopped service still has an installed version and can be restarted. Missing, invalid or unreadable version data is `Unknown`, not a safe result. IIS 8.5 and older produce a prominent upgrade warning: IIS 8.5 corresponds to the Windows Server 2012 R2 generation, whose extended security update period ended in October 2026. This tool has no fixed-version assessment for these legacy builds. Upgrade Windows Server and IIS and check [Microsoft's advisory](https://msrc.microsoft.com/update-guide/vulnerability/CVE-2026-142748) for the applicable .NET Framework updates and support; the IIS version alone cannot establish patch availability for every configuration.

The script queries the Windows optional features `IIS-ASPNET` and `IIS-ASPNET45` for ASP.NET **Framework** support in IIS. `Enabled` means at least one feature is enabled, `Disabled` means both are disabled or removed, and `Unknown` means neither is known enabled and a state could not be determined. Each feature's state is also reported; missing, pending or unreadable states are coverage gaps. These are IIS feature states, not proof that an application is configured, reachable or loaded. Framework `System.Web.dll` files may be present even when these IIS features are disabled. ASP.NET Core and non-IIS installations are outside this check. The query requires the Windows DISM PowerShell module and may be slow; errors are reported.

### CVE-2026-105519

Microsoft describes improper path-equivalence resolution; successful exploitation requires an affected application using ASP.NET Forms authentication and configuration-based access restrictions on a protected endpoint. This script does not inspect those settings or establish exposure. Install the applicable out-of-band Windows update and restart as directed by the [MSRC advisory](https://msrc.microsoft.com/update-guide/vulnerability/CVE-2026-105519) and [December CVRF](https://api.msrc.microsoft.com/cvrf/v3.0/cvrf/2026-Dec); the advisory says protection requires a completed restart. Microsoft's [KB5143588 hotpatch notes](https://support.microsoft.com/help/5143588) describe an exception for that specific hotpatch: follow the applicable servicing guidance.

The separate console and CSV build assessment compares registry build, UBR and Windows product type against the lowest published fixes, including hotpatch builds: 14393.9784, 17763.9625, 19044/19045.7943, 20348.6019, server 26100.33922, workstation 26100/26200/26300.10187 and workstation 28000.3782. The standard Server 2025 update is 26100.34034 and the standard 26100/26200/26300 workstation update is .10251. Product/build combinations outside the table and missing information are `Unknown`. A build below the applicable minimum is `BelowFixedBuild`. A build at or above the hotpatch minimum but below the standard minimum is `HotpatchBuildVerifyUpdate`, not a confirmed update: check hotpatch eligibility and the installed update separately. `BuildUpdatedRestartPending` or `BuildUpdatedVerifyRestart` is only a build indicator, not proof that the correct update is installed or active; build numbers alone do not identify servicing branch or completed restart. Verify the actual update, applicability and restart separately. No restart marker does not establish protection.

### CVE-2026-142748

The script compares installed Framework and GAC `System.Web.dll` file versions with the December 2026 fixed versions for known OS builds and .NET versions. A file below the threshold is **PotentiallyVulnerable**: the check is deliberately conservative and does not prove that ASP.NET is enabled, reachable, or actually using that file. Apply the appropriate Microsoft update.

**UpdatedOnDiskVerifyRestart** only means all discovered files are at or above the known fixed versions. Loaded modules are assessed separately; the disk status does not establish runtime status, application configuration, reachability, or every servicing layout. Restart the server as recommended by Microsoft and verify patching against its advisory. **Unknown** requires manual investigation; unsupported OS/build/version combinations, missing files, or read errors must never be treated as patched. **IISNotDetected** means the W3SVC service registration was not found, not that every possible web server has been assessed.

### Running IIS workers

The script enumerates visible `System.Web.dll` and `System.Web.ni.dll` modules in each running `w3wp.exe`. It opens the process with read/query rights and reads the **mapped PE version resource from memory**, rather than assuming the current file at the module path is the loaded version. It compiles a small in-memory Windows API helper using `Add-Type`; it does not inject code, attach a debugger, stop workers, or write process memory.

`OlderModuleReported` means the mapped resource version is below the known fixed version. This can reveal an old worker after disk files have been updated: patch/restart and verify again. `UpdatedModuleReported` describes version metadata, not code integrity. Access denial, exited workers, inaccessible/discarded resources, unsupported versions, module-enumeration/bitness restrictions, and workers without a visible System.Web module are reported as unknown or coverage gaps. No running workers means runtime patching could not be checked. Hidden/manual mappings, modified code and unobservable CLR assemblies remain outside this check.

The version table reflects available information on 9 December 2026 and must be maintained as Microsoft updates its guidance. Later security updates may supersede these versions.

## Shell evidence

The script reconstructs executable descendant chains rooted in `w3wp.exe`, using Security event 4688, Sysmon event 1, and currently running processes. For example, `w3wp.exe -> cmd.exe -> powershell.exe -> whoami.exe` is reported with the available commands and record IDs. Such processes can be legitimate, including ASP.NET compiler processes, and do not by themselves prove exploitation or link it to NemesIIS.

Sysmon ancestry uses process/parent GUIDs. Security ancestry uses normalized hexadecimal/decimal PIDs, image names and event order; a newer creation record replaces an earlier use of that PID. This is best-effort correlation, not an immutable identity: missing events can conceal PID reuse. Live ancestry requires parent creation times no later than their children and rejects cycles/reused newer parents. Roots/ancestors that exited or started before the window, missing parent images/IDs, unrecorded events, parent spoofing and in-process execution can prevent or mislead reconstruction. Chains are built within each event source, not guessed across unrelated logs.

For each Security 4688 event, the script needs `NewProcessName` and either `ParentProcessName` or the legacy `ProcessName` to reconstruct ancestry. Missing, blank or `-` values are reported with the event record ID and field names in the detailed log and CSV; malformed event XML can also cause a parse failure. The reason for a particular event cannot be determined without inspecting that record. Sysmon is optional; when its log is absent, its historical events are unavailable, but the Security and live-process checks still run.

It also scans accessible IIS W3C log files in the default and configured log directories for request URLs containing recognizable process-start code. It reads the configured `#Fields` for each log and compares the UTC event time with the fixed local start time converted to UTC. The report includes the source address, HTTP status, file and line; the CSV also contains the original log entry. An HTTP 200 response means the request received a successful HTTP response, **not** that the command definitely ran. Treat the request as an incident indicator and corroborate execution using process, EDR and application evidence.

The IIS scan runs independent checks:

- **Command or process reference**: shell/tool names or recognizable process-start code.
- **CVE-2026-142748 exploit pattern**: a compiler-directive breakout pattern adapted from Microsoft's Front Door WAF guidance. This can flag an exploitation attempt even when no shell name appears in the URL.
- **CVE-2026-105519 heuristic**: generic traversal, encoded and mixed separator path variants, including protected-looking paths. These are hunting heuristics, not verified or complete CVE signatures and not proof of bypass or exploitation.

Each suspicious entry shows its indicators in the console and CSV. The checks examine the original request and up to two decoded forms; the NemesIIS check also handles Unicode and selected legacy single-byte character representations. They are pattern matches, not active exploit tests or proof of successful exploitation. Suspicious entries with an unreadable timestamp are retained with a warning instead of silently discarded.

URI paths and queries are also checked for references to `powershell.exe`, `pwsh.exe`, `cmd.exe`, `wsh.exe`, `wscript.exe`, `cscript.exe`, `whoami.exe`, `bash.exe`, `sh.exe`, `mshta.exe`, `rundll32.exe`, and `regsvr32.exe`. Common command forms without `.exe`, such as `cmd /c`, `powershell -Command`, and script-host calls with script filenames, are checked too, along with `WScript.Shell` and `Shell.Application`. Matching is case-insensitive, with two URL-decoding passes, `%u` decoding and Unicode normalization. These deliberately broad indicators can include legitimate downloads or documentation requests: they trigger red investigation results, not a claim that a shell ran. They cannot detect every obfuscated or unknown invocation.

Only recognizable patterns in locally available, uncompressed logs are checked. Disabled logging, missing URI fields, non-W3C formats, deleted or archived logs, upstream proxy or WAF logs, encoded or different payloads and in-memory execution can be missed. Configured directories and read errors are reported. A missing finding is not evidence that an attack did not occur.

### HTTPERR and coverage

HTTP.sys error logs are scanned with the same request checks. The default directory is `%windir%\System32\LogFiles\HTTPERR`. When `HKLM:\SYSTEM\CurrentControlSet\Services\HTTP\Parameters\ErrorLoggingDir` is set, its `HTTPERR` subdirectory is checked instead. A missing directory, no log files or empty log files are informational: they do not prove that no errors occurred. `EnableErrorLogging=0`, unreadable settings/files, malformed rows and timestamps remain coverage gaps. These registry values describe configured settings, not proof that the driver has reloaded them.

HTTPERR uses its own `#Fields` header, particularly `cs-uri`; request times are UTC and filtered using the fixed start time converted to UTC. Findings include client, status, rejection reason and source file/line. These rejected requests can be absent from IIS W3C logs. They indicate an attempt, **not successful execution**.

Both request readers retain row counts and the oldest/newest readable timestamps, including rows before the cutoff, to describe retention; dated entries before the cutoff are not checked for indicators. Files can span the cutoff, so they are read regardless of their filename or modification time. Suspicious entries with unreadable timestamps remain findings with a warning because their date cannot be established. CSV coverage rows show the observed ranges. Event coverage reports enabled state, records examined and oldest retained event. Missing data, retention shorter than the requested window, parse failures, unreadable live processes/modules and incomplete persistence discovery are explicit coverage gaps. An earliest/latest pair cannot establish continuous coverage between those times, and today's audit policy cannot prove past auditing. The console highlights gaps and the CSV includes each gap separately.

The legacy internal status **NoDirectChildFoundNotProofOfSafety** now covers the expanded chain search and is still not a clean bill of health. Logs may be disabled, missing, inaccessible, cleared, overwritten or lack process-creation auditing. Security 4688 needs process-creation auditing; command lines require the corresponding audit policy. Sysmon must have recorded process creation. Logging and EDR/WAF telemetry may reside elsewhere.

This is not a general web-shell or incident-compromise scanner: it cannot find all in-process execution, processes that exited without recorded events, or all web shells. Investigate suspected compromise with incident-response and EDR tooling; patching does not remove a compromise.

## Persistence review

These read-only checks run from 1 December 2026 only when an initial IIS process-chain or suspicious IIS/HTTPERR request indicator is found:

- **New services:** Security 4697 and System 7045, with service name, binary/account details, timestamp and record ID. Current service inventory is not mistaken for creation history; duplicate records from both logs may describe the same installation.
- **IIS configuration:** recent `applicationHost.config` modification.
- **IIS modules:** recently modified native module images registered in that configuration, including location-scoped registrations.
- **Web roots:** recently modified configuration, web-code and executable/script files under discovered site/application virtual-directory roots. Included extensions are `.config`, `.asp`, `.aspx`, `.ascx`, `.ashx`, `.asmx`, `.asax`, `.cshtml`, `.vbhtml`, `.php`, `.jsp`, `.jspx`, `.js`, `.dll`, `.exe`, `.ps1`, `.vbs`, `.bat` and `.cmd`.

These are **changes requiring review**, not malware verdicts or proof that a shell caused them. Patching, deployments and normal administration can generate findings. File checks use last-write times, not an authoritative creation/change journal or a known-good baseline. Deleted/timestomped files, removed registrations, managed modules, delegated configuration and changes in other locations may be missed. Reparse points are skipped with warnings; inaccessible paths are reported. Large web roots can make this review slow. No files are altered, quarantined or deleted.

## Follow-up after a process or request finding

When an IIS process-chain or suspicious IIS/HTTPERR request indicator is found, the script searches the **checked server's local** logs from 1 December 2026:

- Security event 4720: user account created.
- Security event 4698 and Task Scheduler Operational event 106: scheduled task created.

The report includes event data, timestamp and record ID for each finding. A task may appear in both logs; neither event establishes that the shell created it or that it is malicious. Creation and subsequent deletion are visible only if the corresponding events were recorded and retained. The Security log needs the relevant account-management and scheduled-task audit policies; the Task Scheduler Operational log must be enabled. Check each log's `Issues` and retention information. No events does not prove that no accounts or tasks were created.

The follow-up does not automatically query other hosts, domain controllers or cloud directories. Domain account creation may appear only on a domain controller; investigate those logs separately. Without an initial process or request indicator, service, persistence, account and task follow-up is not run and its status is `NotRunNoInitialFinding`. An outdated file or older loaded module alone does not trigger it. Missing or incomplete initial evidence may hide indicators, so a skipped follow-up is not proof that no changes occurred or that the server is clean.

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

### Standalone .NET Framework and Windows update check

Run `.\Test-TSxIisCveUpdates.ps1` in elevated 64-bit PowerShell to return one flat overview object per computer without generating a report:

```powershell
# Check several remote computers using PowerShell Remoting.
$results = .\Test-TSxIisCveUpdates.ps1 -ComputerName SERVER01,SERVER02
$results | Format-Table
$results | Where-Object IssueCount -gt 0 | Format-List ComputerName, DiskStatus, LoadedStatus, WindowsStatus, RestartStatus, IssueDetails
$results | Export-Csv -Path .\DotNetResults.csv -NoTypeInformation

# Request detailed file and issue rows for selected computers.
$details = .\Test-TSxIisCveUpdates.ps1 -ComputerName SERVER01 -Detailed
$details | Where-Object Check -eq 'Windows' | Format-List
$details | Where-Object Type -eq 'File' | Format-Table ComputerName, Check, Status, Version, FixedVersion, Path
$details | Where-Object Type -eq 'Issue' | Format-List ComputerName, Check, Details
```

Without `-ComputerName`, the local computer is checked. Remote checks run sequentially using PowerShell Remoting/WinRM and the current credentials; they require administrative access and 64-bit PowerShell on each target for the best coverage. A failed connection or remote check returns `Unknown` statuses and error details, and does not stop the remaining checks.

The overview contains separate `DiskStatus` and `LoadedStatus` for CVE-2026-142748 and `WindowsStatus` for CVE-2026-105519. `RestartStatus`, `WindowsVersion`, `WindowsFixedVersion`, `WindowsStandardFixedVersion`, `IssueCount` and `IssueDetails` are also available. The Windows status uses the same build, product, IIS registration and pending-restart checks as the main script. `BelowFixedBuild` requires an update; `HotpatchBuildVerifyUpdate` requires confirmation of the applicable hotpatch; `BuildUpdatedRestartPending` requires a restart. `BuildUpdatedVerifyRestart` is not proof that the update is installed or active; verify servicing and restart requirements. `Unknown`, `IISNotDetected` and `LegacyNotAssessed` are not patched results. Restart detection can itself be `Unknown`; inspect issues and verify manually.

Use `-Detailed` to recheck selected computers and obtain `Summary`, `File` and `Issue` rows. When all discovered disk files are updated and there are no coverage gaps, only the disk summary and file count are returned; individual disk paths and versions are not included. Otherwise each discovered disk file has its own row. Loaded file rows include the process ID. The loaded summary reports an older module if one was found; otherwise it is `Unknown` when there are coverage gaps. `NoRunningWorkers` and `Unknown` do not mean the loaded modules are updated. These checks cover only the stated CVEs and known builds, not the latest .NET or Windows release. Their thresholds must be maintained alongside the main script. File and mapped-module versions do not prove code integrity or complete coverage; see the limitations above.

## Sources

- [Microsoft security advisory](https://msrc.microsoft.com/update-guide/vulnerability/CVE-2026-142748)
- [Microsoft guidance and WAF mitigations](https://techcommunity.microsoft.com/blog/azurenetworksecurityblog/addressing-cve-2026-142748-upgrade-guidance-and-azure-waf-mitigations/4580359)
- [Microsoft KB5137282 and its file information](https://support.microsoft.com/help/5137282)
- [Searchlight Cyber disclosure](https://www.slcyber.io/research/nemesiis)
- [Microsoft HTTP Server API error logging configuration](https://learn.microsoft.com/en-us/windows/win32/http/configuring-http-server-api-error-logging)

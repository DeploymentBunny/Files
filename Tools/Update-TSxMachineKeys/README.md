# Get-TSxMachinekey

Read-only inventory of explicit **ASP.NET Framework** `machineKey` values present in IIS application configuration. Run as an administrator in Windows PowerShell 5.1 on the IIS server:

```powershell
.\Get-TSxMachinekey.ps1

# Run a copy already present on each server.
Invoke-Command -ComputerName WEB01,WEB02 -ScriptBlock { & 'C:\Tools\Get-TSxMachinekey.ps1' }

# Optionally save the local inventory.
.\Get-TSxMachinekey.ps1 | Export-Csv -Path .\MachineKeyInventory.csv -NoTypeInformation -Encoding UTF8
```

IIS management components, .NET Framework and read access to IIS and inherited ASP.NET configuration are required. The script does not change IIS settings or rotate keys. Results and file paths may reveal sensitive deployment details; protect reports and access to them.

Only explicit `Validation` and `Decryption` key values found in effective configuration are returned as rows. `KeyId` is the full SHA-256 fingerprint of the decoded key bytes, allowing configured keys to be compared between servers without printing the key itself. The key material exists in configuration, but this does not prove that ASP.NET is enabled, that the application uses it, or that a running worker loaded it. Identical fingerprints do not by themselves prove application compatibility. Fingerprints can expose weak keys to guessing and must be protected.

`AutoGenerate` is an instruction, not a key: it is **not** returned as a key row. The script cannot verify whether an automatically generated key exists or identify it from configuration. It summarizes these settings in one warning and warns separately about other unverified keys; an empty result therefore does not prove that no keys exist.

`GeneratedAt` is always empty and `GenerationTimeStatus` is `NotRecorded`: ASP.NET `machineKey` configuration does not provide a reliable generation timestamp. A configuration file's creation or modification time is not the key's generation time. If rotation dates are needed, use a separately maintained, trusted rotation record.

The script reads effective configuration through the .NET Framework configuration system, including inherited configuration when accessible. `ConfigurationSource` is the source reported for the individual attribute, when available. It describes configuration, not proof that ASP.NET is enabled, that the application uses it, or that a running worker has loaded it. Custom key providers or application-specific cryptography may use other keys.

Only IIS application pools configured for CLR v4.0 and matching the PowerShell process bitness are assessed. On a 64-bit server, run 64-bit and 32-bit Windows PowerShell separately to cover both pool types. CLR v2.0, unmanaged pools, missing pools, inaccessible or unrecognized configuration, and protected sections that cannot be read generate warnings and no key rows; they are not treated as absent or safe. Error messages deliberately omit raw configuration exception text because it may contain secrets. ASP.NET Core data-protection keys and non-IIS hosting are outside this tool's scope.

The script writes its code version and run number as `version 1.0.0.1+run.N`, and appends the version, progress, warnings, errors and detailed inventory to `Get-TSxMachinekey.log` beside the script. The run number increases with each invocation using that log; deleting or moving the log resets it. Existing log entries from earlier script versions remain historical. The code version changes when the script changes, not when it runs. Concurrent invocations against the same log are rejected. The script stops if it cannot start or write its log.

The log can contain fingerprints, application names and configuration paths but not key values. Restrict its permissions. Parameter-binding errors occur before the script starts and cannot be captured. For remote use, the script must exist as a file on each target, where its log is created; `Invoke-Command -FilePath` does not provide a target-side script path and is not supported. The tool returns structured pipeline objects but does not automatically create a separate CSV file.

# Crash-Event Forensics — re-runnable query set + worked case

Companion to SKILL.md **Chapter 8**. Everything here is READ-ONLY (event queries, file stats,
registry reads). No writes, no config changes — report first, then wait for the user's go-ahead.

All commands are written to be run from **WSL bash** via `powershell.exe -NoProfile -Command "..."`.
Quoting rules: outer **double** quotes, escape `$` as `\$`, **no backticks anywhere** (bash eats them).

---

## 1. Timeline: unclean shutdowns, boots, clean shutdowns

```bash
# The four event IDs that matter: 41 (unclean), 6008 (previous shutdown unexpected),
# Kernel-Boot 18, Kernel-General 12/13 (OS start / OS shutdown)
powershell.exe -NoProfile -Command "Get-WinEvent -FilterHashtable @{LogName='System'; Id=12,13,6005,6006,6008,41; StartTime=(Get-Date).AddDays(-7)} -EA SilentlyContinue | Sort-Object TimeCreated | Select TimeCreated,Id,ProviderName,@{n='M';e={((\$_.Message -replace '\s+',' ')).Substring(0,[Math]::Min(110,(\$_.Message -replace '\s+',' ').Length))}} | Format-Table -AutoSize -Wrap"
```

`Kernel-General 12`'s message carries the **UTC** system time (`?2026?-?09?-?06T04:34:22.500Z`) —
on IST that reads 10:04 local, a handy sanity check that local = UTC+5:30.

## 2. Event 41 — the raw field dump (do this FIRST, always)

The rendered message is useless; the EventData names the failure class.

```bash
powershell.exe -NoProfile -Command "Get-WinEvent -FilterHashtable @{LogName='System'; Id=41; StartTime=(Get-Date).AddDays(-30)} -EA SilentlyContinue | ForEach-Object { \$x=[xml]\$_.ToXml(); \$h=@{}; \$x.Event.EventData.Data | ForEach-Object { \$h[\$_.Name]=\$_.'#text' }; [pscustomobject]@{Time=\$_.TimeCreated; Bugcheck=\$h['BugcheckCode']; P1=\$h['BugcheckParameter1']; PwrBtn=\$h['PowerButtonTimestamp']; Sleep=\$h['SleepInProgress']; Chkpt=\$h['Checkpoint']; WHEA=\$h['WHEABootErrorCount']} } | Format-Table -AutoSize"

# full raw XML for the newest 2 (all fields incl. LidState, LongPowerButtonPressDetected)
powershell.exe -NoProfile -Command "Get-WinEvent -FilterHashtable @{LogName='System'; Id=41; StartTime=(Get-Date).AddDays(-2)} -EA SilentlyContinue | Select -First 2 | ForEach-Object { Write-Output ('--- ' + \$_.TimeCreated); Write-Output (\$_.ToXml()) }"
```

## 3. Bugcheck code + dump path (real BSODs)

```bash
powershell.exe -NoProfile -Command "Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-WER-SystemErrorReporting'} -MaxEvents 10 -EA SilentlyContinue | Select TimeCreated,Id,@{n='M';e={\$_.Message -replace '\s+',' '}} | Format-List"
```

## 4. Dump inventory + dump configuration

```bash
powershell.exe -NoProfile -Command "Get-ChildItem C:\Windows\Minidump -EA SilentlyContinue | Select Name,Length,LastWriteTime | Format-Table -AutoSize; Get-ChildItem C:\Windows\MEMORY.DMP -EA SilentlyContinue | Select Name,Length,LastWriteTime | Format-Table -AutoSize; 'LiveKernelReports:'; Get-ChildItem C:\Windows\LiveKernelReports -Recurse -File -EA SilentlyContinue | Select FullName,LastWriteTime | Format-Table -AutoSize; Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl' | Select CrashDumpEnabled,DumpFile,MinidumpDir,AutoReboot | Format-List"
```

- `CrashDumpEnabled 3` = kernel minidump, correctly configured. If it is 3 and there is still no
  dump and no bugcheck code → the OS never reached the dump path.
- Do **not** list the same property twice in one `Select-Object` (e.g. `MinidumpDir`) — it throws
  "the property already exists" and aborts the **whole** pipeline, so the other values print blank.
- `LiveKernelReports` empty ⇒ no GPU live-dump ⇒ rules out the engine-hang class
  (LiveKernelEvent `0x141`, nvlddmkm Event 153).

## 5. WHEA (hardware machine-check errors)

```bash
powershell.exe -NoProfile -Command "Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-WHEA-Logger'} -MaxEvents 20 -EA SilentlyContinue | Select TimeCreated,Id,LevelDisplayName,@{n='M';e={\$_.Message -replace '\s+',' '}} | Format-List"
```

Empty output = no *reported* machine-check error. It does **not** clear the hardware — a power cut
never gives WHEA a chance to flush. Say it that way.

## 6. Power source & battery health

```bash
powershell.exe -NoProfile -Command "Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus -EA SilentlyContinue | Select InstanceName,PowerOnline,RemainingCapacity,Voltage,DischargeRate,Charging | Format-List; Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity -EA SilentlyContinue | Select FullChargedCapacity | Format-List; 'Power source change history:'; Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-Kernel-Power'; Id=105; StartTime=(Get-Date).AddDays(-7)} -EA SilentlyContinue | Select TimeCreated,@{n='M';e={\$_.Message -replace '\s+',' '}} | Format-Table -AutoSize"
```

Kernel-Power **105** history is the quick answer to "was it on battery / did the plug move?".
A long gap with no 105 events = the source never changed, so a plug/cable event is ruled out.

## 7. Config state worth capturing before theorizing

```bash
powershell.exe -NoProfile -Command "Get-CimInstance Win32_VideoController | Select Name,DriverVersion,DriverDate | Format-List; Get-CimInstance Win32_BIOS | Select SMBIOSBIOSVersion,ReleaseDate | Format-List; Get-ChildItem C:\Windows\System32\DriverStore\FileRepository -Filter 'nv*' -Directory -EA SilentlyContinue | Select -First 5 Name,LastWriteTime | Format-Table -AutoSize; Get-Content 'C:\ProgramData\GHelper\config.json' -Raw -EA SilentlyContinue"
```

- NVIDIA `DriverVersion 32.0.16.1664` → display driver **616.64**: strip the leading `1` from the
  second field and concatenate (`32.0.15.6636` → `566.36`).
- DriverStore folder mtime = when the driver was **installed** (may be weeks after `DriverDate`).
- G-Helper enums: `performance_mode` 0=Balanced / 1=Turbo / 2=Silent; `gpu_mode` 0=Eco / 1=Standard / 2=Ultimate.

---

## Worked case — G14 GA403, 11 Sept 2026, "crashed while playing STALKER 2"

**Verdict: two hardware-level power cuts, not software crashes.**

| | Crash #1 | Crash #2 |
|---|---|---|
| Last System event before death | 04:45:03 | 05:24:01 |
| Game running | launched 04:45:47, last log flush **04:47:22** | launched **05:01:54** (after crash #1's reboot) |
| 6008 reported shutdown time | 4:42:12 (coarse, 5 min early) | **05:50:32** |
| Reboot | 05:00:05 | 05:57:09 |
| 41 fields | BugcheckCode 0, all params 0x0, PwrBtn 0, Sleep 0, Checkpoint 0, WHEABootErrorCount 0 | identical |

Supporting facts:
- `C:\Windows\Minidump` held only `080626-32281-01.dmp` and `080726-26609-01.dmp` (6–7 Aug). No
  `MEMORY.DMP`. `CrashDumpEnabled 3`. `LiveKernelReports` empty.
- **Zero** WHEA-Logger events; **zero** Display/nvlddmkm TDR events (no 4101, no 153).
- On AC (`PowerOnline True`, `DischargeRate 0`), battery ~69.6 Wh full-charge, no 105 power-source
  change since 09-09 20:51 → not a battery/cable cause.
- Separate failure the day before: **10 Sept 09:02 BSOD `0x9F` DRIVER_POWER_STATE_FAILURE**, which
  also wrote **no** dump, followed by four reboot transitions 09:03→09:06.
- Earlier instances of the same bugcheck-0 signature: **22 Aug 13:21** and **20 Aug 09:00**
  (both `Checkpoint 16`).
- Config at the time: G-Helper `performance_mode 1` (Turbo, `auto_apply_1 1`) with
  `gpu_core_1 300` (+300 MHz GPU core offset), `limit_cpu_1 32`, `fan_max_1 72`;
  `gpu_mode 1` (Standard); NVIDIA 616.64 installed 06-09-2026; BIOS `GA403WR.309` (310 available
  since 2026-07-22, includes PD_FW 0002).

**Why the two-clocks confusion got resolved** (the trap worth remembering): the 6008/41 shutdown
time is a periodically-refreshed last-alive timestamp and read 5 min early. The `ls` mtime of
`Stalker2.log` in WSL is **UTC**; the log's `[...]` brackets are UTC and its `Log file open` header
is local, so `23:32:28Z` bracket + `05:01:54` header ⇒ 04:47:22 / 05:02:28 local death points.
A "was the machine even up then?" question was settled by pulling *all* System+Application events in
the window: no boot burst between 04:19 and 05:00 ⇒ no boot happened ⇒ the machine was continuously
up and died at ~04:47, meaning the 6008 time was stale.

**Ranked hypotheses presented to the user (labelled as hypotheses, no fix applied):**
1. Power-delivery transient (adapter/DC jack browning out under Turbo + Dynamic Boost) — best fit
   for instant, silent, dump-less failure. Test: power meter, and reproduce at Balanced/stock clocks.
2. EC/VRM firmware protection trip — lever: BIOS 310 + PD_FW.
3. Unstable +300 MHz GPU core offset — partially fits but would normally produce TDRs /
   `VIDEO_DXGKRNL_FATAL_ERROR`, of which there are **zero**. Cheap to rule out.
4. Driver power-transition bug (ties to the `0x9F`) — but `0x9F` normally writes a dump.

## External sources for this symptom class (not proof for any one machine)

- Microsoft Q&A — ASUS laptop unexpected shutdowns, identical 41 fields (BugcheckCode 0,
  PowerButtonTimestamp 0, Checkpoint 16):
  https://learn.microsoft.com/en-us/answers/questions/3882707/my-asus-laptop-keeps-shutting-down-unexpectedly-an
- LTT — "Gaming laptop hard shutdowns while gaming", BugCheckCode 0 / PowerButtonTimestamp 0 / no
  WHEA: https://linustechtips.com/topic/1641823-gaming-laptop-hard-shutdowns-while-gaming/ (403s to
  direct fetch)
- ROG Forum — unresolved random shutdowns across multiple RMAs:
  https://rog-forum.asus.com/t5/gaming-notebooks/unresolved-random-shutdown-issues-after-multiple-rmas/td-p/1001229
- ROG Forum — GA403WR GPU power-state issues:
  https://rog-forum.asus.com/t5/gaming-notebooks/gpu-power-state-issues-on-zephyrus-g14-2025-ga403wr/td-p/1102131
- ROG Forum — GA403 (5070 Ti) BSOD `VIDEO_DXGKRNL_FATAL_ERROR`:
  https://rog-forum.asus.com/t5/gaming-notebooks/zephyrus-g14-2025-ga403-bsod-video-dxgkrnl-fatal-error/td-p/1146328

ROG Forum + Reddit block direct fetch (403 / Cloudflare) — use the Wayback pattern in Chapter 5.
Note the Microsoft Q&A "answer" on that thread blames a failed Windows update; it is a low-quality
volunteer reply and was **not** used as evidence.

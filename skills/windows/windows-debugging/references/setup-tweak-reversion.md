# Setup-tweak reversion: first thing to check when power behaviour "changes after an update"

**Rule: before any kernel-level investigation, check whether a third-party setup tool's tweak
was silently reverted.** Windows cumulative updates routinely rewrite `Control\Power` values,
and debloat/setup utilities (Chris Titus WinUtil, O&O, NTLite, Atlas) set exactly the values
that change Modern Standby behaviour.

Symptom that should trigger this check: *"it used to work, nothing changed, then an update
landed and now it behaves differently"* — especially wake/sleep, fast startup, hibernation,
or "the laptop never really slept before".

## The values these tools set

| Tool path | Registry value | Effect |
|---|---|---|
| WinUtil "S3 Sleep" toggle (`WPFToggleS3Sleep`) | `HKLM\SYSTEM\CurrentControlSet\Control\Power\PlatformAoAcOverride = 0` | **disables Modern Standby entirely**; no S0 session, no S0i3 entry notification |
| WinUtil "Standby Fix" (`WPFToggleStandbyFix`) | `HKCU\SOFTWARE\Policies\Microsoft\Power\PowerSettings\f15576e8-98b7-4186-b944-eafa664402d9\ACSettingIndex = 1` | network connectivity during S0 |
| WinUtil "Hibernation" (`WPFTweaksHiber`) | `HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Power\HibernateEnabled = 0` | disables hibernation |
| Common debloat tweaks | `HiberbootEnabled = 0` | disables Fast Startup |

`PlatformAoAcOverride` missing/absent means **Modern Standby is ENABLED** (the Windows default).
Present with `0` means **disabled**.

## Verification recipe (read-only, no admin)

```powershell
# 1. Is the override present?
(Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' -Name PlatformAoAcOverride -EA SilentlyContinue).PlatformAoAcOverride
#    <blank> = Modern Standby ON   |   0 = Modern Standby OFF

# 2. What sleep states does Windows actually report?
powercfg /a
#    "Standby (S0 Low Power Idle)" listed  => Modern Standby active
#    S1/S2/S3 "not available"              => firmware has no S3; disabling S0 means NO sleep at all

# 3. Proof a setup tool was used at all (leftover tweak)
(Get-ItemProperty 'HKCU:\SOFTWARE\Policies\Microsoft\Power\PowerSettings\f15576e8-98b7-4186-b944-eafa664402d9' -Name ACSettingIndex -EA SilentlyContinue).ACSettingIndex
```

On an S0-only laptop (most AMD/Intel laptops since 2022), `PlatformAoAcOverride=0` does **not**
enable S3 — it removes sleep. That is often exactly the state the user remembers as working:
display blanks, machine stays awake, input always wakes it.

## Why this matters for wake bugs

Modern Standby's screen-off phase is what triggers the input-suppression path
(`PopEvaluateInputSuppressionRequired` → `WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX` → `hidclass.sys`).
If Modern Standby is disabled, that whole path never runs:

- no S0 session → no S0i3 entry notification → no "clamshell" platform state
- display timeout still blanks the panel
- input wakes the display as expected

So a user who had `PlatformAoAcOverride=0` from a setup tool, then lost it to a cumulative
update, experiences a perfect "regression" with no driver or OS-behaviour change at all.
Check this **before** decompiling anything.

### But prove the tweak was ever applied — absence is not evidence

A missing value means *never set* **or** *removed*; the registry cannot tell you which.
Proposing "restore your setup-tool setting" on an unproven premise gets retracted, and that
cost a full round-trip in the GA403WR investigation: WinUtil's leftover `StandbyFix`
`ACSettingIndex = 1` proved the tool ran, but `PlatformAoAcOverride` was absent and the user
insisted they never disabled Modern Standby.

The behavioural test that settles it — count Modern Standby entries in the **working** period:

```powershell
$ev = Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-Power';Id=506} -MaxEvents 4000 -EA SilentlyContinue
$ev | Group-Object { $_.TimeCreated.ToString('yyyy-MM') } | Sort-Object Name | % { "$($_.Name): $($_.Count)" }
```

Result here: **761 entries from 2026-09-17 onward** (232 in Sep, 395 in Oct), i.e. Modern
Standby was entering the machine throughout the weeks when waking still worked. That falsifies
"MS was disabled before the update" outright. **If 506 events exist during the period the user
describes as working, the setup tweak is not the differentiator — drop the branch immediately**
and go to `references/kernel-build-diffing.md`.

Reference detail for the deeper chain lives in:
`references/modern-standby-wake-path-decompile.md`, `references/pep-platform-state-attribution.md`,
`references/wnf-state-lookup.md`, `references/kernel-symbol-resolution.md`.

## Driver-version verification (do not trust file names)

Never attribute behaviour to a driver version read from `C:\Windows\System32\drivers\*.sys` —
that copy is often stale after a DriverStore update. Resolve the **loaded** binary first:

```powershell
$d = Get-CimInstance Win32_SystemDriver -Filter "Name='amdmicropep'"
$d.PathName                       # e.g. C:\Windows\system32\DriverStore\FileRepository\...\AmdMicroPEP.sys
(Get-Item $d.PathName).VersionInfo.FileVersion
```

Seen this session: `System32\drivers\AmdMicroPEP.sys` = 1.0.44.0 while the *running* driver was
1.0.47.0 from DriverStore. Nearly produced a wrong "outdated driver" conclusion.

## Working discipline (user-corrected, applies to all chapters)

- **Label every claim `verified` vs `inferred`.** The user pushed back hard on inferences stated
  as fact ("why do you believe it's a flag?", "do we have this bug?"). Say what was measured, what
  was read from a binary, and what is a model that fits the evidence.
- **One falsifiable hypothesis at a time**, with the discriminating test stated up front. Long
  theory churn with shifting explanations reads as guessing and burns trust.
- **When the user says "what was different before?" — stop proposing fixes and run a diff.**
  Three consecutive "try disabling X" proposals earned *"I am not convinced, we are going in
  circles"*. The productive move is a **differential**: compare the pre-regression binary
  (WinSxS keeps old kernels), compare event-history windows, and prove whether the claimed
  setting ever existed. See `references/kernel-build-diffing.md`. A fix proposal is only
  credible once you can name the thing that changed.
- **Do not spawn repeated UAC prompts.** Use `scripts/run-elevated-via-task.ps1` — one prompt to
  register a SYSTEM/highest task, then trigger it as often as needed. Prefer read-only queries.
- **Do not propose boot/security changes** (`bcdedit /debug on`, disabling HVCI, disabling Secure
  Boot) without an explicit ask; on modern laptops they are blocked anyway (see
  `references/kernel-dump-and-debug-access.md`).
- **`/tmp` is tmpfs and gets wiped** (reboots, cleanup). Write disassembly/analysis artifacts to
  `~/tmp`, not `/tmp`.
- **User-mode polling dies at Modern Standby entry** — desktop processes are suspended, so a
  monitor-topology poller stops mid-run. Absence of samples is not evidence of "no change".
  Use kernel-side traces or the event log instead.

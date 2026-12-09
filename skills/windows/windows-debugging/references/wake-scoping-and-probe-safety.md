# Scope the symptom before instrumenting a "won't wake" complaint

Do this FIRST. Two completely different failure classes hide behind "it doesn't wake
up", and instrumenting the wrong one burns hours (this cost a 10-hour session).

## The two states

| | panel off, system AWAKE | real sleep (S0ix) |
|---|---|---|
| 506 enter reason | `Video Idle Timeout` | idle timeout / explicit sleep |
| 507 exit payload | `SleepEntered=false`, `SleepDurationInUs=0`, `DripsResidencyInUs=0` | `SleepEntered=true`, DRIPS residency > 0 |
| What is needed to restore the display | nothing — the OS is running; ANY input should just turn the panel on | device must be wake-capable (`CM_POWER_DATA` deepest wake) AND routed (GPE/EC) |
| Relevant layers | input suppression → lock screen → display power-on request | device arm → controller → GPE/EC wake mask |

**Rule:** if the user says "clicking used to turn the screen back on" / "not deep sleep,
just screen off", the answer lives in the *display power-on* path. Do not spend time on
wake arming, `_PRW`, `_S0W`, EC wake masks, or GPE routing — none of that is exercised.

Before theorising, check the known-regression catalogue in
`modern-standby-known-regressions.md`: (a) input suppression engaging with the lid open and an
external display attached — a Microsoft-acknowledged 25H2 regression with no fix; (b) 24H2
*austerity mode*, where excessive standby drain disables most wake sources and leaves only the
power button/lid — same symptom, different cause, distinguishable via `Info.AusterityMode` in
the sleepstudy JSON.

## Wake-capability audit (cheap, and it kills wrong theories)

`root\WMI` is authoritative for Device Manager's two checkboxes; scanning
`HKLM\SYSTEM\CurrentControlSet\Enum\<dev>\Device Parameters` for `MSPower_*` usually
returns nothing.

```powershell
Get-CimInstance -Namespace root\WMI -ClassName MSPower_DeviceEnable      # "turn off to save power"
Get-CimInstance -Namespace root\WMI -ClassName MSPower_DeviceWakeEnable  # "allow to wake"
powercfg -devicequery wake_armed / wake_programmable
```

`CM_POWER_DATA` (DEVPKEY_Device_PowerData) decode: byte[] ≥56, `PD_Capabilities` at
offset 8 (DWORD), `PD_DeepestSystemWake` at offset 52 (DWORD: 0=Unspec,1=S0,4=S3,5=S4,6=S5).

| caps | meaning |
|---|---|
| `0x0009` | D0/D3 only — **cannot wake anything** |
| `0x007F` | D0–D3, WkD0/D1/D2, deepest **Working(S0)** — cannot wake from a low-power state |
| `0x0089` | D0/D3, **WkD3**, deepest **S4** — genuine platform wake capability |

Interpretation traps:
- An internal USB keyboard at `deepest=Working(S0)` **cannot** wake the machine from
  S0ix by its own descriptors. Its silence is a limitation, not a symptom — don't chase it.
- A BLE mouse with no `WakeEnable` entry and absent from `wake_programmable` likewise
  cannot wake it. Also not a symptom.
- In the *panel-off-but-awake* state NONE of this matters — any reporting device can
  restore the display.

## Probe safety (a user-alarming mistake, avoid it)

- **Never** `SendMessageTimeout(HWND_BROADCAST, WM_SYSCOMMAND, SC_MONITORPOWER, …)` on a
  locked or blanked session. The call blocks ~60 s and returns `err=5` (access denied) —
  to the user it looks like the machine misbehaving. Only safe on an unlocked, active desktop.
- Use `SetThreadExecutionState(ES_CONTINUOUS|ES_DISPLAY_REQUIRED)` instead: instant, no
  message pump, auto-releases on process exit. `powercfg /requests` then shows
  `DISPLAY: [PROCESS] …\probe.exe`, proving the request was accepted by the power manager.
- Observe state transitions rather than inferring them:
  `RegisterPowerSettingNotification(hwnd, GUID_CONSOLE_DISPLAY_STATE {6fe69556-704a-47a0-8f24-c28d936fda47}, 0)`
  → `WM_POWERBROADCAST 0x0218` / `PBT_POWERSETTINGCHANGE 0x8013`, data 0=OFF, 1=ON, 2=DIM.
  See `scripts/display-state-probe.cs`.
- **Announce on-screen effects before running anything** ("panel will blank for ~10 s").
  Unannounced screen changes destroy user trust mid-investigation.
- Reading: request held 25 s with no OFF→ON transition = the display-on path is being
  ignored even by an explicit request → OS/panel power path, not the input path.
- **Do not reach for elevation by default.** This user objects to repeated UAC prompts
  ("I hate giving permissions all the time"). Read-only work that needs **no** elevation:
  `Get-WinEvent` on the System channel, `powercfg /a`, `powercfg /q`, `powercfg -devicequery`,
  `Get-CimInstance Win32_PnPSignedDriver`, `Get-PnpDeviceProperty`, and custom
  `RegisterPowerSettingNotification` probes. These **do** require admin:
  `powercfg /requests`, `powercfg /sleepstudy`, `powercfg /energy`, `logman`, and any `HKLM`
  write. Batch every elevated step into ONE call, state what it is for, and prefer a
  non-elevated substitute whenever one exists.

## Falsify a community "known root cause" before applying its fix

Community repos often attribute G14 wake bugs to Kernel-PnP **Event 219**
(`\Driver\WUDFRd failed to load`, `0xC0000365`) on an ASUS HID collection, with a fix of
unchecking "allow the computer to turn off this device".

Falsification test — **does the event predate the regression?**

```powershell
Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-Kernel-PnP'; Id=219} |
  Group-Object { $_.TimeCreated.ToString('yyyy-MM-dd') } | Select Name, Count
```

Measured outcome here: 122 events from 2026-09-06 onward, 61 per device, firing at every
boot — *while input wake worked 24 times through Oct 26*. The event is a constant, so it
cannot be causal. Fix rejected, no setting changed.

General rule: any claimed root cause must explain the **onset date**. If the log line,
state, or error exists before onset, it is background, not cause. Also: Event 219 is
per-device (one UMDF host failing to load one driver) and has no mechanism to gate a
different device's wake.

## Do not assert a BIOS option exists — grep the firmware image

Before telling a user "toggle X in the BIOS", verify the label exists:

```python
# ASCII and UTF-16LE both — UEFI setup labels are UTF-16LE
for pat in (b'Sleep Mode', 'Sleep Mode'.encode('utf-16-le'),
            'Modern Standby'.encode('utf-16-le'), b'S0i3', b'ModernStandby'):
    print(pat, [m.start() for m in re.finditer(re.escape(pat), blob)][:5])
```

On `GA403WRAS.312` (capsule → FVs → LZMA-decompress main 20 MB FV):
- `ModernStandby` ASCII: only AMD CPM PCD tokens (`PcdModernStandbyEnable`) + `CrbModernStandbySmm`
- `Modern Standby` UTF-16: only inside an AMD **CBS security-level** description ("Level 3 … SecureBoot, Modern Standby")
- `Sleep State` UTF-16: only a generic AMI "ACPI Settings" page ASUS doesn't expose
- `Low Power S0 Idle`, `Sleep Mode`: **0 hits**

→ No user-facing sleep-mode toggle. The widely-repeated "disable/re-enable Low Power S0
Idle in BIOS" fix does not exist on this platform.

## powercfg report parsing

- `powercfg /systemsleepdiagnostics` is **deprecated** → redirects to `/systempowerreport`.
- Output is an ~11 MB HTML page whose data is an embedded JSON array under
  `"ScenarioInstances":[{"Type","SessionId","EnterReason","ExitReason",
  "EntryTimestampLocal","Duration",…}]`. Regex-extract the objects; naive bracket matching
  fails on the surrounding page.
- **`Duration` is 100-ns ticks** — divide by 1e7 for seconds (÷1e9 silently gives nonsense).
- **Austerity mode is per-session** and decisive for ruling out the 24H2 "drain budget" theory:
  find `"Key":"Info.AusterityMode","Value":<0|1>` in the embedded JSON and walk *backwards* from
  that offset to the nearest `"EntryTimestampLocal"` to date the session. `0` = austerity off →
  that mechanism is not your cause. Cross-check with 506/507 messages containing
  `Reason: Austerity Battery Drain Budget Exceeded` / `Restricted Standby Battery Drain…`.
- **`Kernel-Power` 566 is a session state machine, not a lock event.** State advances
  `n → n+1` at Modern Standby entry with reason string **`SessionUnlock`**, then `n+1 → n+3`
  at exit with `Unknown`. Seeing "SessionUnlock" at display-off is *normal* — it does not mean
  the session locked, and it does not mean user input was received.

## ETW provider selection for GPE / wake work

| Provider | GUID | Use |
|---|---|---|
| `Kernel-Acpi` | `{C514638F-7723-485B-BCFC-96565D735D4A}` level 5 | **the one that works**: ID 2 unexpected GPE (payload = GPE bit), ID 7 ACPI method evaluation, ID 23 high-frequency method, ID 24/25 button IRP |
| `ACPI Driver Trace` | `{DAB01D4D-2D48-477D-B1C3-DAAD0CE6F06B}` | produced **zero events** — don't rely on it |
| `Kernel-Power` | `{331C3B3A-2005-44C2-AC5E-77220C37D6B4}` level 4 | **firehose**: 86k events in 20 s. Omit; read 506/507 from the event log instead |

`logman` mechanics:
- one `-p` per invocation only → use `-pf prov.txt` with lines `{GUID} 0xFFFFFFFFFFFFFFFF 5`
- `-max N` is MB **per file** and silently stops recording when hit — a 60 MB cap killed a
  trace before the target window (happened twice). Size to duration, or start the trace
  immediately before the event.
- **Size the window to the display timeout, not to your patience.** The blank is driven by the
  power plan (300 s here), so a capture must run ≥ timeout + action + margin. A 510 s window
  launched at 17:14 was still running when the panel would have blanked at ~17:25 — i.e. the
  capture ends *before* the event it exists to record. Use ≥ 20 min, or shorten
  `monitor-timeout-ac` first (`powercfg /change`, works unelevated) so the cycle is 60–90 s.
- **Verify the capture is live before asking the user to act.** `logman query` needs admin, so a
  non-elevated check answers "Access is denied" — that is *not* evidence the trace failed. Check
  the artefact instead: `ls -la /mnt/c/Users/<u>/AppData/Local/Temp/<name>*.etl` and confirm the
  size is growing. A trace launched through `Start-Process -Verb RunAs` whose UAC prompt is
  dismissed produces **no ETL at all** while the wrapper exits silently — that happened here and
  the user, quite reasonably, asked why nothing was logged.
- After a dismissed or failed elevation, **do not re-spawn the prompt.** Say what failed, offer the
  manual command, and let the user decide; repeated UAC pop-ups read as nagging.

- `tracerpt <etl> -o out.csv -of CSV`: `Clock-Time` is column 16 (FILETIME, ÷10 = µs).
  Stream-parse; don't load a multi-hundred-MB CSV whole.

Useful payloads seen in `Kernel-Acpi` ID 23: `\_SB.NPCF._DSM` hammered ~9×/s (vendor/PMF
polling), `\_SB.DBTP._ON` (display/backlight power resource), `\_TZ.THRM`.

## Windows Update silently drifts vendor packages mid-investigation

ASUS SCI packages and PD firmware arrive via Windows Update, sometimes bundled inside a
Microsoft Store app that runs the vendor's Inno installer (observed: `ASUSPCAssistant`
4.0.80.0 → `ASUSSystemControlInterfacev3_…_3.1.73.0` eleven minutes after it appeared).
A rollback can be undone within a day.

Before any driver A/B test:
```powershell
Get-AppxPackage *ASUSPCAssistant* | Remove-AppxPackage
reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching" /v SearchOrderConfig /t REG_DWORD /d 0 /f
reg add "HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate" /v ExcludeWUDriversInQualityUpdate /t REG_DWORD /d 1 /f
Set-Service ASUSSoftwareManager -StartupType Manual; Stop-Service ASUSSoftwareManager
```
Trace the chain from WU client events **43/19**, `C:\Windows\INF\setupapi.dev.log`
(`DriverVer`, `Installing best driver (oemNNN.inf)`), and DriverStore folder mtimes.
EC DLL version history lives in `C:\ProgramData\ASUS\EC_Logs\EC_Update.txt`
(`EC_GetDLLVersion Version: x.y.z.w` with timestamps).

## Reporting discipline for hardware debugging with the user as tester

- Label every claim **verified / hypothesis / withdrawn**, and say what would falsify it.
  Asserting causation from a timing correlation ("X changed 83 s earlier, therefore X is
  the cause") invites — correctly — "how did we arrive at that conclusion?".
- When new evidence kills your leading theory, say so in the first line and name the
  theory explicitly. Churning through theories silently reads as thrashing.
- If a component predates the onset and never changed, it cannot be the regression —
  state that arithmetic instead of re-theorising.
- Prefer one clean discriminator over a battery of instruments. Three failed ETW runs in a
  row cost more trust than one well-chosen 10-second test.
- **When the user restates the symptom, stop generating hypotheses.** "Dude, I just told you the
  power button is what wakes it" / "forget HDMI, it happens regardless" are stop signals, not new
  data to theorise around. At that point: restate the confirmed chain in ≤5 lines, list what is
  eliminated, and put 2 concrete options in front of them (e.g. remove the standby state entirely
  vs. stop and file with the vendor). Do not open a new avenue in the same breath.
- **One theory at a time, and name the one that just died.** This session burned trust by
  cycling suppression → clamshell → lid → external-display → topology, each presented with
  confidence. Say "that theory is dead because X" before introducing the next one, and never
  present a modifier (topology, HDR, driver version) as *the* cause.
- Budget: after ~3 inconclusive discriminators on the same layer, switch from *measuring* to
  *deciding* — either an invasive-but-reversible state change (e.g. `PlatformAoAcOverride=0`) or a
  vendor report. Endless measurement is itself a failure mode.

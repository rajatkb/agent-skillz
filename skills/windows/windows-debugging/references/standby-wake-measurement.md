# Measuring "input won't wake the display" — what actually works

For Modern Standby / screen-off bugs where only the power button restores the panel.
Goal: replace inference with two measurements — **does input reach user mode?** and
**does any platform GPE fire?** — plus one state check (**was the machine ever asleep?**).

---

## 0. First: was it asleep at all?

```powershell
Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-Power';Id=506,507} -MaxEvents 6 |
  Sort-Object TimeCreated | % { $_.TimeCreated.ToString('HH:mm:ss.fff') + ' Id=' + $_.Id }
```

* `SleepEntered=false`, `SleepDurationInUs=0`, `DripsResidencyInUs=0` ⇒ the machine
  **never slept**; the panel is off but the OS is fully awake. Then "wake" is the wrong
  frame — the fault is display/session-level, not firmware wake routing.
* `507` message carries `Reason:` — `Power Button` vs `Input Mouse/Touchpad/Keyboard`
  is the one-line pass/fail for any test.
* **Duration units in the 507 payload are 100 ns ticks** — divide by `1e7`, not `1e9`.
  (`/systempowerreport` JSON `Duration` is the same unit.)

Deprecated: `powercfg /systemsleepdiagnostics` → use `powercfg /systempowerreport -output x.html`.
Its HTML embeds JSON; extract sessions with a regex over the file, not by stripping tags:

```
\{"Type":(\d+),"SessionId":(\d+),"ActivityLevel":\d+,"EnterReason":"([^"]*)","ExitReason":"([^"]*)",
 "EntryTimestamp":"[^"]*","EntryTimestampLocal":"([^"]*)","ExitTimestamp":"[^"]*",
 "ExitTimestampLocal":"[^"]*","Duration":(\d+)
```

---

## 1. HID report reader (does input reach user mode while dark?)

Reads HID device handles directly — works regardless of focus, desktop or lock screen,
unlike low-level hooks (session-bound) or Raw Input (needs the focused window).
Script: `scripts/hid-report-reader-registry-paths.cs` (compile with `csc.exe`).

### Path enumeration — the pitfall that costs hours

Enumerate `HKLM\SYSTEM\CurrentControlSet\Control\DeviceClasses\{4d1e55b2-f16f-11cf-88cb-001111000030}`.
Subkey names look like `##?#HID#ASCE1206&Col01#4&b24e9bc&0&0000#{guid}`.

* Convert **only the `##?#` prefix** to `\\?\`.
* **Keep the remaining `#` separators.** Replacing every `#` with `\` yields
  `\\?\HID\...` → `CreateFile` fails with **err=3 (ERROR_PATH_NOT_FOUND)**.
* Build the prefix without backslash literals to dodge escaping bugs:
  `char bs=(char)92; new string(new[]{bs,bs,(char)63,bs}) + n.Substring(4)`
* Open with `GENERIC_READ`, `FILE_SHARE_READ|WRITE`, `OPEN_EXISTING`, then loop `ReadFile`.
* **err=5 / err=32** = a collection is held exclusively (e.g. the precision touchpad while
  `AsusPTPService` runs). Not fatal — cover that device with the `SPB-HIDI2C` ETW trace instead.
  Expect roughly 2/3 of collections to open, and the touchpad's main one to fail.

### Always run the awake control

Record the same keystrokes **screen on**, then again **screen off**, and compare
`(interface, report length, first bytes)` signatures. Without the control you cannot tell
"the device reports in a vendor format" from "background vendor chatter while input is dropped".
Real example: 33-byte `5D 0A …` frames looked like vendor noise until the awake control
produced the identical signature — they were the keyboard's key-event channel.

---

## 2. GPE / ACPI trace (does the platform raise an event?)

```
# provider file: "{GUID} flags level" — NEVER multiple -p args (logman rejects them)
{C514638F-7723-485B-BCFC-96565D735D4A} 0xFFFFFFFFFFFFFFFF 5      # Kernel-Acpi  ← the useful one
logman create trace gpet -pf prov.txt -o gpetrace.etl -f bin -max 200 -bs 64 -ct perf
logman start  gpet
logman stop   gpet -ets
tracerpt gpetrace.etl -o gpe.csv -of CSV -y
```

### Provider selection — two ways to waste a cycle

| Provider | Verdict |
|---|---|
| `Kernel-Acpi` `{C514638F-…}` lvl 5 | **use this** — logs GPE + ACPI method evaluation; small (~1.7 MB / 12 s) |
| `ACPI Driver Trace` `{DAB01D4D-…}` lvl 5 | emitted **nothing** in practice — do not rely on it |
| `Kernel-Power` `{331C3B3A-…}` lvl 4 | firehose: **86 k events in 20 s**, no GPE content — leave it out |

### Size cap silently truncates — check coverage, not just "Running"

`-max 60` = 60 MB **per file**; the trace stops recording when it hits the cap, while
`logman query` still says `Running` and a `_000001.etl` remains. A 63 MB ETL that ends
3 minutes before the test window is the tell. Use `-max 500` and verify the ETL's time span
(from `tracerpt` output) covers the dark window *before* concluding "no events".

### Kernel-Acpi event IDs (observed)

| ID | Meaning | Notes |
|---|---|---|
| 2 | `Unexpected GPE event … on GPE bits that should be disabled` | payload = GPE bit; `0x2` = SD-reader port (`GPP4`, `GPRW(0x2,0x4)`), benign |
| 7 | `ACPI method %2 evaluation has %3` | payload = method name + status; 40–150/s is normal background |
| 23 | `ACPI method %2 has high frequency` | payload names the method; `\_SB.NPCF._DSM` hammered ~9/s is worth logging |
| 24 / 25 | button notification / button IRP completed | power button; proves the button bypasses the input path |
| 4 | thermal trip-point notify | benign |

Parse: `Clock-Time` is FILETIME at **column 16**, `User Data` at **column 19**;
convert with `datetime(1601,1,1) + timedelta(microseconds=int(v)/10)`.

---

## 3. Interpretation matrix

| HID reports while dark | GPEs in window | State | Meaning |
|---|---|---|---|
| no | no | slept (DRIPS>0) | input path powered down — controller/device suspend |
| yes | none | **DRIPS=0** | machine awake, input processed, **display never re-enabled** → session/display-level (input suppression, secure desktop), *not* firmware |
| yes | GPE fires but no wake | slept | platform sees the event, wake mask rejects it → EC/ACPI firmware |

Corroborating signals for the `DRIPS=0` row: user-mode hooks see nothing, `GetLastInputInfo`
never resets, Caps-Lock LED does not change — all because input lands in the secure desktop,
not the caller's session. `Win32k 700` (input suppression) events correlate with display-off;
check their first-ever burst time against the problem's onset minute.

---

## 4. Evidence discipline for this class (the user WILL audit it)

A strong timestamp ("the binary changed 83 s before the first failure") feels like proof and is not.
In the Oct 2026 case three successive "mechanisms" were announced and then withdrawn. Keep a
two-column ledger in every report and never blur it:

| Link | Status |
|---|---|
| `EC_Update.txt`: DLL 2.0.0.1 → 2.0.0.4 at 04:45:28; first failure 04:46:51.891 | verified |
| 2.0.0.4 rewrote EC access (physmem mapping → HID + challenge/response) | verified (binary diff) |
| …therefore EC commands are rejected and wake state is never written | **hypothesis — never observed** |

Rules that came out of it:

* Label every claim by evidence type: log line, measurement, binary diff, or inference.
* Before explaining a mechanism, spend two minutes on a **falsifier** — for EC theories that is
  Fn+F5 / Fn+F7 (fan, backlight). One keypress can delete a whole hypothesis chain.
* Withdraw promptly and say so ("that was wrong, here's what changed") instead of layering
  supporting detail onto a broken story.
* Coincidence trap: several unrelated components can change in the same minute (SCI package +
  EC DLL + OS enablement package). Test the ones you can revert before building on the one you can't.
* The cheap falsifier is usually a **control run** of the same measurement in the working state
  (awake vs dark signatures), not a new instrument.

## 5. Driving elevated PowerShell from WSL — non-blocking pattern

* `zsh` eats `$var` in double-quoted `powershell.exe -Command "…"` → always ship the script as
  `-EncodedCommand <base64(utf-16-le)>` (or write a `.ps1`).
* `Start-Process … -Verb RunAs -Wait` **hangs** (UAC + modal) and blocks the tool call for
  minutes. Use **no `-Wait`**, have the elevated script write results to a status file, then
  poll that file from a normal shell.
* `logman stop <name> -ets` can report `Data Collector Set was not found` after `-max`
  truncation — the ETL still exists and is convertible; verify by file size, not by exit text.

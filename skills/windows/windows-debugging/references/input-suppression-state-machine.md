# Input suppression: the published state machine (verified on 26H2 / build 26300.9974)

Companion to the WNF lookup + wake-path decompile references. This file records what the
suppression state *means*, how it is produced, and which investigations are dead ends.

## The three published values (measured, not inferred)

`WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX` = `0x41C6013DA3BD3075` (id1 `A3BD3075`, id2 `41C6013D`).
Payload is 4 bytes; byte 0 is the state, byte 1 is a veto-ish flag (observed 0 throughout).

| byte0 | Meaning | Input delivered? | Display-on request issued? |
|---|---|---|---|
| 0 | not suppressed | yes | yes |
| 1 | suppressed | **no** (dropped in hidclass/win32k) | never |
| 2 | "would suppress, disabled by policy" | yes | **still no** |

Value 2 is the trap: `EnableInputSuppression=0` moves 1 → 2, so the keyboard comes back and the
panel stays dark. Any test that only checks "does typing work" will mis-read this as progress.

## Live probe (no admin, no driver, no reboot)

`scripts/wnf-state-probe.cs` → `csc /target:exe /platform:x64 wnf-state-probe.cs`, run as
`probe.exe <seconds>`. Measured timeline that reproduced the bug end to end:

```
18:44:15  state = 0   screen on
18:49:29  state = 1   exactly at the 300 s video-idle timeout
18:49:46  state = 0   power button only
```

A mouse click during that window produced **no state transition at all** — that is the definitive
signal that suppression, not a display/hardware fault, is blocking the wake.

Companion channel: `Microsoft-Windows-Kernel-Pep/Diagnostic` exists but is `enabled: false`
(Analytic, admin to enable). Prefer it over touching drivers when you need to see PEP activity.

## Who produces it

`PopEvaluateInputSuppressionRequired` (nt, Adaptive Standby). Conditions that short-circuit to
"no suppression": suppression-off flag `[nt+0xe67b00] != 0`; clamshell/lid byte `[nt+0xe0b564] != 0`;
`bl == 0`; veto `sil != 0`. Fall-through publishes 1, or 2 if `EnableInputSuppression == 0`.

The clamshell byte `[nt+0xe0b564]` has a **compiled default of 1** (".data" initialiser), i.e. the
safe "lid open" state. Anything that writes 0 there creates suppression.

## Upstream driver path (AmdMicroPEP.sys 1.0.47.0)

```
GUID_CONSOLE_DISPLAY_STATE = 0 (display off)
  → 0x140026d10(cl = 1)
      → notify type 4 (5 for display on)
      → call [vtable + 0x58](this, 1, cl)     ← enters the platform power interface
GUID_CONSOLE_DISPLAY_STATE = 1 (display on) → same path with cl = 0
```

The driver registers three power-setting callbacks, all on one handler:
`GUID_CONSOLE_DISPLAY_STATE` {6FE69556-…}, `GUID_MONITOR_POWER_ON` {02731015-…}, and
`786E8A1D-B427-4344-9207-09E70BDCBEA9`. It contains **no** `GUID_LIDSWITCH_STATE_CHANGE` — so any
"the lid is being misread" theory is wrong on this platform; it is display state that is forwarded.

## EnableInputSuppression has a feature-rule override

Boot init at `nt+0xc49ab2` queries a feature rule with GUID `8B664DB5-6865-493D-9E90-24DCC58F5B7E`:

```
state == 2  →  EnableInputSuppression = 1   (registry value ignored entirely)
otherwise   →  read registry [nt+0xe0b7f8]
```

Therefore a useful discriminator: set `HKLM\SYSTEM\CurrentControlSet\Control\Power\EnableInputSuppression = 0`
and probe at display-off. Result 2 ⇒ registry is in control, no feature is forcing suppression.
Result 1 ⇒ a feature is forcing it, and the feature set is the culprit.

## Feature IDs: SOLVED — see `windows-feature-staging-ids.md`

An earlier revision of this file claimed feature IDs were not derivable. **That was wrong and is
superseded.** The Overrides registry key *is* a fixed transform of the raw feature ID, verified
against 1615 real entries and then cross-checked against a published ID list:

```
key = rol1( bswap(raw_id ^ 0x74161A4E) ^ 0x8FB23D4F ) ^ 0x833EA8FF
```

and the ID → name map ships **on disk** in `C:\Windows\System32\featurestaging-ext-1*.dll`
(JSON blobs: `{"43507710":"Feature_AggressiveInputSuppression", …}`, 9743 pairs observed).
The transform was found in the `EnterpriseTempControls` path builder (`%s\%lu` format string) —
same function, same transform, also keys `Overrides`.

Full procedure, live-store queries and the `STATUS_NOT_FOUND` trap:
`windows-feature-staging-ids.md`.

Still true, and worth not re-testing: hashing a **GUID** does not yield an ID, and GUID-keyed
kernel features that appear in no catalog are not addressable from user mode at all.

## Registry shape + enumeration pitfalls

```
HKLM\SYSTEM\CurrentControlSet\Control\FeatureManagement\Overrides\<priority>\<FeatureID>
        EnabledState = 2 (on) / 1 (off), EnabledStateOptions = 0
```

- Enumerate with **`-Recurse`**. The top level holds junk keys named `0,1,3,4,5,6,8,9,15` with no
  values; a non-recursive scan makes it look like nothing is configured.
- Real distribution on a 26H2 machine after the enablement package: priority 0 → 1173 (705 on),
  4 → 569 (290), 9 → 2738 (2711), 15 → 531 (183), 1 → 14, 5 → 3, 8 → 5. Total ≈ 5033 / 3860 on.
- Snapshot before experimentation: `scripts/feature-override-snapshot.ps1`.

## Structural identity checks (mistake to avoid)

A GUID found adjacent to battery-related ASCII strings is a **power-setting table**, not a feature
descriptor. Before assigning a role to a GUID in `.data`, dump ~96 bytes of neighbourhood and check
whether it is a 16-byte-stride GUID array (feature table) or a GUID followed by description strings
(power settings). One field alone is not identification.

## Dead ends already burned (do not re-run)

- `IgnoreLidStateForInputSuppression` — absent on this machine, and setting it makes suppression worse.
- WinUtil's "S3 Sleep" toggle (`PlatformAoAcOverride=0`) as the *cause*: Kernel-Power 506 counts by month
  (232 / 395 / 134 across Sep–Nov) prove Modern Standby was running throughout the healthy period.
- "Modern Standby came back" as the explanation: MS was on before and after the regression.
- Repair-install / reset: an identical-signature TUF F16 survived clean install + OEM drivers + BIOS.

## Safe vs unsafe experiments

- Safe, no admin: WNF probe; `powercfg /a`; registry reads; WinSxS kernel diff (read-only copy).
- Safe, one UAC: enabling an existing ETW diagnostic channel (`Kernel-Pep/Diagnostic`, `Kernel-Power/Diagnostic`).
- **Never propose stopping/disabling a Boot-start platform driver** (`amdmicropep`, `amdpmf`) as a
  "quick test". It brokers platform power/perf states; the user rejected it outright and rightly.
  If a driver-level confirmation is needed, capture the passive channel instead.

## Mine telemetry field names to learn what a gate reads

`ntoskrnl` carries ETW **telemetry field-name blobs** next to the emitting code. Searching the raw
binary for one candidate name dumps the complete input list of the decision — far faster than
reversing the gate's register flow:

```python
raw = open('/mnt/c/Windows/System32/ntoskrnl.exe','rb').read()
i = raw.find(b'lidPolicyAllowsAcSuppression'); print(raw[i-400:i+400])
```

Yielded the `InputSuppressionAction` block:

```
InputSuppressionAction
    isLidStateIgnored
    isLidClosed
    isPowerStateDc
    isDisplayOff
    isNoExternalMonitorPresent
    isInputSuppressionOptedIn
    inputSuppressionFinalAction
    CsSessionId
    lidPolicyAllowsAcSuppression
```

Two previously *guessed* variables were named by this: `isDisplayOff` = `[nt+0xe67b18]` (proven
because its setter logs `GUID_CONSOLE_DISPLAY_STATE` {6FE69556-704A-47A0-8F24-C28D936FDA47} and
`GUID_MONITOR_POWER_ON` {02731015-4510-4526-99E6-E5A17EBD1AEA} to ETW), and
`isInputSuppressionOptedIn` = `EnableInputSuppression`. The same trick works for any decision that
carries a telemetry event.

## AC power: `lidPolicyAllowsAcSuppression` — the clamshell / G-Helper interaction

Microsoft's `EnableInputSuppression` doc: *"For Windows 10 through Windows 11, version 23H2, input
suppression applies **only on DC power**. Starting with 24H2, input suppression can apply on both DC
and AC."* The widely-circulated `modernStandbyFix.reg` gist (gulsoy83) predates that and still
states the old contract: *"EnableInputSuppression and IgnoreLidStateForInputSuppression keys does
not effect system behaviour when plugged-in."* Treat the gist as history, not current behaviour.

On 24H2+ the AC branch is gated by `lidPolicyAllowsAcSuppression`, and the "lid policy" is the power
plan's **lid-close action**:

```
Sub-buttons GUID 4f971e89-eebd-4455-a8de-9e59040e7347
LIDACTION GUID   5ca83367-6e45-459f-a27b-476b1d01c936
HKLM\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes\<scheme>\4f971e89-…\5ca83367-…
    ACSettingIndex / DCSettingIndex   0=Do nothing  1=Sleep  2=Hibernate  3=Shut down
```

**Measured 30 Nov 2026 — the reading below is FALSIFIED, and Microsoft documents the opposite.**
From the `EnableInputSuppression` page (MS Learn):

> *"Input suppression does not engage when the lid is closed and the lid close action (for the
> current power source) is set to **Do nothing**. If the system enters standby for any other
> reason, input suppression remains disengaged even if all other conditions are met."*

So "Do nothing" is the value under which suppression is supposed to stay **off**, and "Sleep" is
where it is *allowed*. The earlier claim here — that Do-nothing *permits* AC suppression and
explains "clamshell users only" — was backwards and is withdrawn.

Test that killed it: LIDACTION AC = 1 (Sleep), no reboot. Probe still went `0 → 1` at the 300 s
timeout (`08:01:33.289`), `Kernel-Power 506` logged Modern Standby entry at `08:01:33.221`, and the
only exit was the power button (`507` at `08:01:48.434`). **Lid policy is not the AC gate on this
platform.** Note the no-reboot form is inconclusive by construction (power-policy values are copied
into kernel globals at PM init) — if revisited, put the reboot inside the loop and say so *before*
the user waits through a timeout.

What survives as the strongest citable defect: with LIDACTION = **Do nothing** and the lid
physically **open**, suppression must not engage at all — yet it does. That one-sentence
contradiction against a published rule is worth more in an OEM case than any mechanism theory.

Reversible A/B used (still fine as a documented-behaviour check, not as a fix):

```powershell
powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS 5ca83367-6e45-459f-a27b-476b1d01c936 1
powercfg /setactive SCHEME_CURRENT      # run wnf-state-probe, let the panel time out
powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS 5ca83367-6e45-459f-a27b-476b1d01c936 0
powercfg /setactive SCHEME_CURRENT      # restore
```

Predicted if the lid-policy theory held: probe stays `0` and the mouse wakes the panel.
**Observed: probe went to `1` anyway** ⇒ theory dead; do not spend another user cycle on it without
a reboot in the loop. Tell the user not to close the lid while the temporary value is set (it would
sleep instead of staying on).
Note `powercfg /query … SUB_BUTTONS` often omits LIDACTION (hidden attribute) — read the registry
path above instead.

## "What changed that day": package install time ≠ file date

The install moment is the **DriverStore folder creation time**, not the DLL's embedded date (a
package can be staged weeks before it binds):

```powershell
Get-Item 'C:\Windows\System32\DriverStore\FileRepository\<inf>_amd64_<hash>' | Select CreationTime
```

On the GA403WR investigation the only thing that actually installed in the regression minute was an
OEM package — not Windows:

```
asussci2.inf_amd64_40d9f1ecf566b220  folder 2026-09-15 03:29  AsusEC_X64.dll 2.0.0.1
asussci2.inf_amd64_197d319fab43e0fe  folder 2026-10-27 04:45  AsusEC_X64.dll 2.0.0.4  ← regression
asussci2.inf_amd64_01a5341a45b84f7d  folder 2026-10-29 11:01  AsusEC_X64.dll 2.0.0.4
```

Cross-check with `C:\ProgramData\ASUS\EC_Logs\EC_Update.txt` — it records
`[date] [EC_GetDLLVersion] Version: x.y.z` on every service start, giving a version timeline for
free. First `Win32k 700` followed 83 s later; **zero** kernel/driver files were written in that
window. Conclusion: "the update did it" can mean an OEM package landing in the same run. Always
price OEM packages into the timeline before blaming the OS.

## The other documented way to get "only the power button works"

`Modern Standby Wake Sources` (MS Learn) documents a **second, independent** restriction that
produces the identical symptom:

> *"Starting in Windows 11, version 24H2 … If excessive battery drain is detected, **most wake
> sources will be disabled**. In this state, the device can be woken from Modern Standby by pressing
> the power button or opening the lid."*

That sentence describes "only the power button works" verbatim, and it is not the suppression path:
restricted Modern Standby removes wake sources rather than publishing a suppression state. Kernel
side it is the Adaptive Standby budget machinery
(`PopAdaptiveStandbyCheckRestrictedStandbyBudgetAction`, battery-region reasons
`High / MedHigh / MedLow / Budget / Alert`). The two can be active at once, so state which one the
measurement shows before naming a cause: a suppression-state probe that stays `0` through the dark
window while only the power button works points at **this** mechanism, not at suppression.

## Display-off *is* Modern Standby entry on this platform (kills the "it never sleeps" premise)

Do not accept "it never really slept on AC" from the sleep timer alone. On GA403WR with
`STANDBYIDLE (sleep) AC = 0` — i.e. "never" — `VIDEOIDLE AC = 300` still produced
`Kernel-Power 506 "entering Modern Standby"` **at the same second** as the suppression flip
(`08:01:33.221` vs `08:01:33.289`). On a Modern Standby system the panel timeout *is* the standby
entry; the separate sleep timer does not gate it.

Consequences to hold onto:

- A dark keyboard backlight is not a separate mystery — G-Helper (`keyboard_sleep=1`) and the EC
  react to the sleep transition. Backlight-off **after** entry is normal and is not the trigger.
- Read `STANDBYIDLE` and `VIDEOIDLE` from the active scheme before theorising:
  `HKLM\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes\<scheme>\238c9fa8-…\29f6c1db-…`
  (sleep) and `…\7516b95f-…\3c0bc021-…` (display); `powercfg /query` hides some of these.
- Because entry happens at display-off, "never wake while the panel is dark" and "never wake from
  standby" are the same failure on this fleet — do not split them into two investigations.

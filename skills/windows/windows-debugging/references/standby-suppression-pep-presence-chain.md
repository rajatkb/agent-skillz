# Modern Standby input suppression — the PEP "user presence → clamshell" chain

Session: ASUS ROG Zephyrus G14 GA403WR (Ryzen AI 9 HX 370), build 26300.9974 (26H2).
Symptom: screen blanks at display timeout, `Kernel-Power 506` fires, keyboard backlight dies,
mouse/keyboard/touchpad/lid never wake it — only the power button.
Related chapter: (10) wake-from-standby in SKILL.md.

## Decisive root cause (measured, not inferred)

```
display timeout (300 s AC)  ──►  Modern Standby entry            [Kernel-Power 506]
  Windows sets GUID_global_user_presence = 0                     [screen off == no user]
  AmdMicroPEP receives it (3rd power-setting GUID it registers)
    786E8A1D-B427-4344-9207-09E70BDCBEA9 = GUID_global_user_presence
    presence == 0  →  call nt platform interface (state id = 2, value = 0)
  nt writes clamshell byte [nt+0xe0b564] = 0   (SOLE writer: 0x140acc217)
  Windows now believes LID CLOSED while the lid is physically open
  PopEvaluateInputSuppressionRequired → WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX = 1
  hidclass consumes it, input stops counting as user presence
  win32k never reaches PoSetUserPresent → panel never lit
```

Microsoft's contract this violates (learn.microsoft.com, *Modern Standby Wake Sources*):
"User input … must always wake the SoC from the deepest idle state and turn on the display,
unless the lid is closed and input suppression is engaged."

## Key addresses (build 26300.9974 / ntoskrnl 10.0.26100.9974)

| Item | Value |
|---|---|
| clamshell byte | `[nt+0xe0b564]`, compiled default `0x01` (open) |
| its only writer | `0x140acc217`, reached only via PEP iface table slot `+0x20` (`0x140acc1d0`) |
| display-state var | `[nt+0xe67b18]`, setter logs ETW with `GUID_CONSOLE_DISPLAY_STATE` + `GUID_MONITOR_POWER_ON` |
| policy boot init | `0x140c49a1c` — reads `[0xe0b7fc]` (IgnoreLid), `[0xe0b7f8]` (EnableInputSuppression), also sets `[0xe67948]=1`; gated by FACP read via `ZwQuerySystemInformation(0x4C)` |
| gate | `0x14076f664` (3 callers: `0x14076f651`, `0x14076f8bf`, `0x140ab8339`) |
| hidclass subscribe | `0x180042412` `ExSubscribeWnfStateChange` |
| hidclass callback | `0x180018320` → `ExQueryWnfStateData` (size 4) → `0x18001e218` → stores state at `[collection+0x6f0]` |
| win32k PoSetUserPresent | `win32kfull` IAT `0x1403e1ca8`; both call sites guarded by `cmp word [session+0xdc08],0` (protocol type, `SetProtocolType` in win32kb) — non-console sessions skip it |

## Decision fields (mined from the kernel's telemetry metadata blob)

Look for the ASCII run containing `InputSuppressionAction` in ntoskrnl; it enumerates every gate input:

```
isLidStateIgnored  isLidClosed  isPowerStateDc  isDisplayOff
isNoExternalMonitorPresent  isInputSuppressionOptedIn
inputSuppressionFinalAction  CsSessionId  lidPolicyAllowsAcSuppression
```

That list is the authoritative "what can change the verdict" checklist — use it instead of guessing.
(`lidPolicyAllowsAcSuppression` is NOT the lid-close-action power setting; changing LIDACTION does
not clear it, and live `powercfg` edits don't apply to boot-cached policy anyway.)

## Feature-flag work: verify existence FIRST

26H2 ships 5028 feature-store entries. `Feature_AggressiveInputSuppression` (43507710) and
`Feature_PowerButtonSuppression` (20297339) are **dead names in 26H2** — both
`RtlQueryFeatureConfiguration` and `RtlQueryInternalFeatureConfiguration` return
`0xC0000225 STATUS_NOT_FOUND`. An override for them is a no-op and costs a reboot.

Rule: before any `FeatureManagement\Overrides` change, query the ID and confirm a state comes back.

Mapping names → IDs → registry keys:
1. `C:\Windows\System32\featurestaging-ext-101/102/103.dll` embed JSON `{"<id>":"Feature_Name"}` (≈9743 pairs).
2. registry override key = `h(id)`, where `h(x) = rol1(bswap(x ^ 0x74161A4E) ^ 0x8FB23D4F) ^ 0x833EA8FF`
   (verified: 1615 of 4938 keys decode to a real name).
3. cross-check IDs against `riverar/mach2` build dumps and the daaximus 24H2 gist.

## ACPI side (all clean — rules it out cleanly)

`HKLM\HARDWARE\ACPI` holds `DSDT`, `FADT`, `FACS`, `RSDT`, `SSDT` **and `SSD1` … `SSDJ`**
(19 SSDTs on this board — enumerating only `SSDT` misses the AMD/VGA/PEP tables).
Dump the multi-value keys in ascending name order, concatenate, `iasl -d`.

- `FADT`: rev 6, `Preferred_PM_Profile` (0x2D) = 2 (Mobile). nt reads exactly this:
  `cmp byte [FACP+0x08],3` then `movzx eax,[FACP+0x2D]`.
- `LID0._LID` returns 0 (closed) only when EC register `LIDS` is set, and **1 (open) on any EC
  failure** — fails safe, correct.
- `\_SB.LID._LID` referenced by the AMD VGA SSDT does not exist on this board → dead code.
Conclusion: no clamshell concept exists in ACPI on this machine; the false "closed" can only come
from the PEP path above.

## Diagnostics that actually separated hypotheses

- `Kernel-Power 506/507` timestamps vs. the probe log: proved MS entry happens **at the display
  timeout** (300 s) even with `STANDBYIDLE(AC) = 0` ("never"). On MS systems display-off *is*
  standby entry — the sleep timer is irrelevant. "Sleep = never" does not prevent it.
- `powercfg /devicequery wake_armed` + `MSPower_DeviceWakeEnable`: only the touchpad was armed
  (mouse/keyboard not wake sources at all) — see `scripts/wake-armed-audit.ps1`.
- G-Helper `keyboard_sleep=1` kills the backlight on the MS transition → backlight-off is a
  reliable visual confirmation that real MS entry happened, not just display blanking.

## Pitfalls (each cost a round trip)

1. **Never test a boot-cached policy live.** `EnableInputSuppression`, `IgnoreLidStateForInputSuppression`,
   the lid policy: all read once at boot (`0x140c49a1c`). A `powercfg`/reg change without a reboot
   proves nothing.
2. **Check the doc's polarity before designing the test.** MS: input suppression *does not engage*
   when lid action = "Do nothing" and is *allowed* when it is "Sleep". A test that sets "Sleep" can
   never fix anything — it tests the permissive case.
3. **Relocate all artefacts before starting.** The user forbids work under `C:\` root (`C:\Tools`,
   `C:\Temp`). Use `C:\Users\<user>\tools\...` and `%LOCALAPPDATA%\Temp\...`, or WSL `~/tmp`.
4. **Announce every system change** — what, where, old value, new value, and the revert command —
   before/after the command. Omitting this is the fastest way to lose the user's trust.
5. Kernel diff first: 9711 vs 9974 were instruction-identical → the change was runtime/vendor,
   not Microsoft code. That is what redirected the search to the EC package (`asussci2` DriverStore
   folder `CreationTime` = 2026-10-27 04:45, `AsusEC_X64.dll` 2.0.0.1 → 2.0.0.4) and then the PEP.

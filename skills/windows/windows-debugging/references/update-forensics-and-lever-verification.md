# Update forensics + feature-lever verification

Two disciplines learned the hard way debugging a "regression that started on date X"
(ASUS G14, Modern Standby input suppression, Nov 2026). Both generalise to any
"it broke after an update" investigation.

---

## 1. Pin the DATE before theorising about the CAUSE

The user's version of events ("the 26H2 update did it") is a hypothesis. Prove what
actually changed *on that date* with filesystem timestamps before touching anything.

Ladder, cheapest first:

| Step | What it gives |
|---|---|
| `Get-WinEvent` counts by month (Kernel-Power 506/507, Win32k 700/701) | onset date to the second |
| Files written in the window: `Get-ChildItem C:\Windows\System32,C:\Windows\System32\drivers -File \| ? {LastWriteTime -ge 'T0' -and -le 'T1'}` | whether ANY binaries landed (enablement packages install ZERO files) |
| `C:\Windows\WinSxS\amd64_microsoft-windows-os-kernel_*` | retained old kernel builds → diff the gate logic between pre/post builds |
| **`C:\Windows\System32\DriverStore\FileRepository\*` → `(Get-Item $dir).CreationTime`** | **driver packages staged on that minute — often the real diff** |
| `C:\ProgramData\<vendor>\**` logs (ASUS: `EC_Logs\EC_Update.txt`, SCI `.etl.zip`) | vendor component version switches with timestamps |
| `C:\Windows\Servicing\Packages\*` + `WinSxS\Manifests` | eKB / feature packages; `.mum` is a 1 KB wrapper, payload is a separate "Deployment" component |
| Registry | **no timestamps** — useless for "when did this change". Do not pretend otherwise |
| `Microsoft-Windows-FeatureConfiguration/Operational` | often `numberOfLogRecords: 0` (cleared); don't count on it |

Worked example — the diff was NOT Windows:

```
asussci2.inf_amd64_40d9f1ecf566b220   folder 2026-09-15 03:29   AsusEC_X64.dll v2.0.0.1
asussci2.inf_amd64_197d319fab43e0fe   folder 2026-10-27 04:45   AsusEC_X64.dll v2.0.0.4  <-- installed that minute
WinSxS ntoskrnl 9711 (14 Oct) vs 9974 (12 Nov): gate byte-identical, same 3 callers, same default
files written 27 Oct 04:00-06:00 in System32+drivers: NONE
```

Diagnostic value: when the enablement package installs nothing and the kernel is
byte-identical, "the update did it" can only mean *runtime state*, not code. Then the
only candidates are (a) a feature/flag, (b) a registry policy value, (c) a vendor
driver package staged the same minute, (d) firmware/EC.

Version-diff two staged copies of a vendor DLL by string set (fast, no disassembly):
extract ASCII + UTF-16LE strings ≥6 chars from both, diff the sets, filter by keyword.

---

## 2. NEVER propose a feature-flag override without verifying the ID exists

The killer mistake of this session: `Feature_AggressiveInputSuppression` and
`Feature_PowerButtonSuppression` are present as **symbols** (`Feature_*__private_featureState`
in the PDB) and in 24H2-era feature-ID lists — but on the 26H2 build they return
**`0xC0000225` STATUS_NOT_FOUND** from the live store. A registry override for them is a
no-op, and the "test" would have made the user reboot for nothing.

Mandatory pre-flight, before writing ANY `Overrides\<priority>\<key>` value:

```
featstate.exe            # RtlQueryFeatureConfiguration(Id, Runtime) per candidate
                         #   rc=0xC0000225  -> feature does not exist here, ABORT
featinternal.exe         # RtlQueryInternalFeatureConfiguration + RtlQueryAllInternalFeatureConfigurations
                         #   internal store == same 5028 entries on this build; check both
```

Signals that a flag is dead / renamed in the current build:
- symbol exists in PDB, but store says NOT_FOUND
- mach2 dumps show the name with ID `0` (unresolved) rather than a number
- a public gist gives an ID that resolves fine on the older build but not this one

Corroborate an ID across ≥2 independent sources before acting (local
`featurestaging-ext-10x.dll` map + a public feature-ID list). Matching IDs across
different builds/eras is strong; a lone `name=id` is not.

---

## 3. Feature IDs are ASSIGNED, not derivable

Do not burn time trying to compute them. Evidence from this session:

- ViVeTool does **not** compute IDs: `ViVeTool/FeatureNaming.cs` reads a shipped
  `Extra/FeatureDictionary.pfs` of `name,id` lines (17k entries, ~2023 vintage,
  nothing for 2026 features).
- Tried and failed: SHA256/SHA1/MD5/CRC32 over GUID (`bytes_le`, `bytes_be`, dashed
  upper/lower strings, braced) × LE/BE; the kernel's own obfuscated hash applied to
  every GUID dword / xor-fold / sum; and the same hashes over the feature *name*
  string (utf16 + ascii) validated against 40 known dictionary pairs → **0/40**.
- `RtlQueryAllFeatureConfigurations` returns `{FeatureId, CompactState, VariantPayload}`
  with **no GUID field**, so there is no user-mode GUID→ID path either.

What IS derivable and useful: the **registry key** for a feature ID.

```
key = rol1( bswap(id ^ 0x74161A4E) ^ 0x8FB23D4F ) ^ 0x833EA8FF     (32-bit, rol1 = ror 0x1F)
```

Found in ntoskrnl by the `"%s\%lu"` format string used to build the override path.
Validated: 1615 of 4938 registry keys decode to a known feature name; 0 hits for
identity/bswap, and the ID space is sparse (0/2000 random collisions), so a real match
is unambiguous.

`CompactState` layout (`RTL_FEATURE_CONFIGURATION`): `& 0x0F` = priority,
`(x & 0x30) >> 4` = EnabledState (0 default, 1 disabled, 2 enabled).
Priority enum: 0 ImageDefault, 1 EKB, 2 Safeguard, 3 ImageDefaultEditionOverride,
4 Service… — but do **not** assume priority 1 = the enablement package's switches;
on this machine priority 1 held only 14 `KeyTest`/`E2EProxy1xx` test features, and
the real 26H2 switches were in priority 0 and 9.

---

## 4. Identify unknown kernel globals by the ETW GUIDs in their setter

When a gate reads `[nt+0xADDR]` and you don't know what the variable is, find its
**setter** and read the GUIDs it logs with. Concrete win from this session:

```
setter for [nt+0xe67b18] passes  -> 6FE69556-704A-47A0-8F24-C28D936FDA47 = GUID_CONSOLE_DISPLAY_STATE
                                   02731015-4510-4526-99E6-E5A17EBD1AEA = GUID_MONITOR_POWER_ON
=> [0xe67b18] IS the console display state; gate condition (x==0) means "display is off"
```

Same trick for a driver you can't symbolise: dump the `PoRegisterPowerSettingCallback`
call sites, `rep movsb` of 0x10 bytes immediately before each call is the GUID being
copied — read it at that VA and name it.

---

## 5. Behavioural discipline for long root-cause hunts

The user pushed back three times on this class of failure. Encode it:

- **Never lead with mitigations.** "Disable the driver / never let the screen sleep /
  disable Modern Standby" as the *opening* answer reads as giving up. Establish cause
  first, then offer mitigations ranked by collateral.
- **Don't re-propose a test that was already run** (check the transcript before
  suggesting `EnableInputSuppression=0` again; the user will remember).
- **Don't propose anything that can't be undone in one command**, and say the undo
  command explicitly.
- **Say what result falsifies the hypothesis before running it.** A test whose outcome
  cannot change your mind is theatre.
- When the user says "we're going in circles" — stop generating hypotheses, go back to
  the diff (section 1) or the decompiled control flow, and report what is *verified*
  vs *inferred* in separate columns.
- Corrections must be explicit and early: if a decompilation detail changes the model
  (e.g. a GUID table turned out to be a power-setting table, not a feature descriptor),
  retract it in the same message, don't quietly drop it.

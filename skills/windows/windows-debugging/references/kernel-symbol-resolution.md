# Naming kernel internals — public PDB workflow

Raw `llvm-objdump` output gives you `nt+0x76f6b6` and a byte at `[nt+0xe0b564]`. That is a fact with no
meaning: the byte could be a lid state, a clamshell mode, a power-source flag, anything. The step that
converts addresses into meaning is the **public PDB**, and it should be done *before* you start
theorising about what a global means.

Miracle example from a real session: two `ln` lookups turned "mystery byte fed by a PEP callback" into
`nt!PopEvaluateInputSuppressionRequired` inside a subsystem called **Adaptive Standby**, with the
distinct `nt!PopLidStateForInputSuppressionOverride` proving the byte was *not* the lid override.

---

## 1. Get a debugger that can load symbols

The WinDbg Store package ships the console debuggers:

```
C:\Program Files\WindowsApps\Microsoft.WinDbg_*\amd64\cdb.exe   (and kd.exe, ntsd.exe)
```

- Listing `C:\Program Files\WindowsApps` is denied, but **direct execution by full path works**.
- `Get-AppxPackage -Name '*WinDbg*'` gives you the exact install folder.
- If a tool needs a normal path (e.g. `LiveKD -k` cannot launch a debugger out of WindowsApps), copy the
  whole `amd64` folder — not just the exe — to e.g. `C:\Tools\Dbg\amd64`; `kd.exe` needs its
  `dbgeng.dll` / `dbghelp.dll` / `symsrv.dll` next to it.
- Confirm with `cdb.exe -version`.

Install if missing: `winget install --id Microsoft.WinDbg --accept-source-agreements --accept-package-agreements --disable-interactivity` (no admin needed, ~1 min).

## 2. You need a target

`cdb -z <dump>` loads symbols for the **build of that dump**, not the build now running. Any minidump
you analysed earlier will do — that is enough to learn the *vocabulary* of the subsystem.

```powershell
$cdb='C:\Program Files\WindowsApps\Microsoft.WinDbg_<ver>_x64__8wekyb3d8bbwe\amd64\cdb.exe'
$sym='srv*C:\Symbols*https://msdl.microsoft.com/download/symbols'
& $cdb -y $sym -z 'C:\Temp\kd\some.dmp' -c 'lm m nt; x nt!*Suppress*; q'
```

Always pass the symbol path as a **separate argument** (`-y $sym`). Putting `.sympath ...; .reload;`
inside the `-c` command string silently mangles the path and the session hangs on "Loading User Symbols".

## 3. The four commands that matter

| command | use |
|---|---|
| `lm m nt` | module base/end. `RVA = symbol_VA − base`. Needed to relate a dump's addresses to a file's. |
| `x nt!*Pattern*` | wildcard symbol listing. The single highest-value command: `x nt!*Suppress*`, `x nt!*Pep*`, `x nt!*Adaptive*`, `x nt!*Lid*`, `x nt!*Feature_*Suppression*` |
| `ln <abs addr>` | nearest symbol before/after an address — "which function contains this RVA" |
| `dpp <symbol> L20` | dereference an array of pointers; string contents show up as UTF-16 qwords in the second column (`00650072` = "er" → read as text) |

## 4. Caveats that cost time

- **Public PDBs are per build.** Preview branches (e.g. 26H2 / `26300.9974`) can 404 on
  `msdl.microsoft.com` for every key form. That does **not** block the method — a cached PDB from an
  older dump still names the same subsystems. Use names for semantics; never transfer an address.
- **RVA drift is real and large** (tens to hundreds of bytes between adjacent builds). An `ln` at an
  old-build RVA can land in a totally unrelated function (`MmDeleteProcessAddressSpace` for a PEP
  callback). If the neighbour symbols look unrelated, the RVA is stale — trust nothing from it.
- Symbol-server key = RSDS GUID + Age from the debug directory. If the plain form 404s, try the
  byte-swapped GUID form too, but do not spend long: go to an older dump instead.
- Old PDBs live in `C:\Symbols\ntkrnlmp.pdb\<KEY>\` once any `!analyze -v` has run — check there first.

## 5. Faster than symbols for vocabulary: strings

Before symbol hunting, scan the binary for subsystem vocabulary:

```python
import re
raw = open(r'C:\Windows\System32\ntoskrnl.exe','rb').read()
for enc,pat in (('ascii', rb'[ -~]{6,}'), ('utf16', rb'(?:[ -~]\x00){6,}')):
    for m in re.finditer(pat, raw):
        s = m.group().decode('utf-16-le' if enc=='utf16' else 'ascii', 'ignore')
        if 'Suppress' in s: print(s)
```

This is how `InputSuppressionMonitorOnRequestUserInputRejected`, `lidPolicyAllowsAcSuppression`,
`inputSuppressionFinalAction` and `isInputSuppressionOptedIn` surfaced — i.e. the telemetry names for the
exact symptom, before any symbol was loaded.

## 6. Symbol map: the Modern Standby / input-suppression subsystem

Build-independent (names persist across builds; addresses do not).

| symbol | meaning |
|---|---|
| `PopEvaluateInputSuppressionRequired` | the suppression gate (reads lid/clamshell, external display veto, policy flags) |
| `PopInputSuppressionRequired` / `PopIsInputSuppressionEngaged` | gate output / query |
| `PopEnableInputSuppression`, `PopIgnoreLidStateForInputSuppression`, `PopInputSuppressionIgnorePowerSource` | registry-backed policy flags (also present as `…Override` runtime variables) |
| `PopLidStateForInputSuppressionOverride`, `PopEnableInputSuppressionOverride` | **separate** override variables — if a byte is being blamed for lid state, check whether the override exists before assuming |
| `WNF_PO_INPUT_SUPPRESS_NOTIFICATION` / `…_EX` | the WNF state the gate publishes. **Consumer is `hidclass.sys`**, not win32k — it imports `ExSubscribeWnfStateChange` / `ExQueryWnfStateData` and *no* update API. So suppression is enforced in the HID stack and the published state is the only control point. Values: 1 = suppress, 2 = suppressed-but-policy-disabled, 0 = normal |
| `PopPdcCsDeviceNotification`, `PopPdcUpdateDeviceCompliance` | display power notification path (PDC = power dependency coordinator) |
| `PopAdaptiveStandby*` family | the owning subsystem: `ActionWorker`, `ActivatorCallback`, `WnfCallback`, `CheckRestrictedStandbyBudgetAction`, `RejectReasonStrings`, `Regions`/`RegionsOEM`/`RegionStrings` (battery tiers: High/MedHigh/MedLow/Budget/Alert) |
| `Feature_AggressiveInputSuppression__private_featureState`, `Feature_PowerButtonSuppression…`, `Feature_Sx_PEP_Notification_Synchronization…` | staged feature flags — behaviour can change with identical binaries |
| `PopPepPlatformState`, `PopPepPlatformStateRegistered`, `PopPepLowPowerEpoch`, `PopNetInLpePhase` | platform state supplied by the PEP (firmware/ACPI side) |
| `SetProtocolType` (win32kbase) | writes the session protocol word (`+0xdc08`), i.e. console vs remote |

### Why the feature-flag row matters

"Same binaries, different behaviour from a specific date" is the signature of a feature-staging flip,
not a code change. That reframes a regression hunt: check `Feature_*` symbols and
`HKLM\SYSTEM\CurrentControlSet\Control\FeatureManagement\Overrides` before concluding the code changed.

**But do not turn a `Feature_*` symbol into a registry write you cannot justify.** A feature *name* is a
PDB symbol only; the binary stores a GUID, and the key name is a 32-bit FeatureID Microsoft assigns —
not derivable from the GUID by any verified hash. A GUID sitting next to a feature-API call is not
necessarily a feature descriptor either (one such GUID turned out to be a power-setting table). The
retraction and the two rules to check before proposing a flag override are in
`references/modern-standby-wake-path-decompile.md` §2. When the ID is unknown, say "unverified" instead
of producing a plausible number.

## 7. Say what the method cannot do

Static analysis + symbols answers **"which gates exist, what they are called, and which of them are
open"**. It cannot answer **"which value is in memory right now"**. Two radically different root causes
(a platform lying about the lid vs Windows misusing a platform idle state) compile to identical bytes.
When that is the state of the investigation, say so plainly and offer the runtime options
(diagnostic channels → crash dump → debugger) rather than implying the decompile finished the job.

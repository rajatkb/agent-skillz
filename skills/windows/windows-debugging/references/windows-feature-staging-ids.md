# Windows feature staging: ID ↔ name map, registry overrides, how to flip ONE named feature

Answers the question "which feature did the update silently switch on?" without bisecting
thousands of overrides. Verified on Windows 11 26H2 (build 26300.9974).

## 1. The ID → name map lives on disk, in plain JSON

`C:\Windows\System32\featurestaging-ext-1*.dll` embed JSON blobs of the form:

```json
{"43507710":"Feature_AggressiveInputSuppression","20297339":"Feature_PowerButtonSuppression", ...}
```

Extract every blob (9743 pairs observed on 26300.9974):

```python
import re, json, glob
mapping = {}
for f in glob.glob('/mnt/c/Windows/System32/featurestaging-ext-*.dll'):
    raw = open(f, 'rb').read()
    for m in re.finditer(rb'\{"\d+":"Feature_[^"]*"(?:,"\d+":"Feature_[^"]*")*\}', raw):
        try: mapping.update(json.loads(m.group(0).decode('ascii')))
        except Exception: pass
```

Notes:
- These are the **raw** feature IDs (~8 digits). Registry keys are a *different* number (see §3).
- Several `featurestaging-ext-1xx.dll` exist (101/102/103 ~ release waves); parse all.
- ViVeTool does **not** compute IDs: `ViVeTool/FeatureNaming.cs` reads `Extra/FeatureDictionary.pfs`
  (`name,id` per line). Its 2023-era copy has 17k entries but none for 2025-26 features, so it is
  useless for new bugs. The staging DLLs above are current and local.

### 1b. Cross-validate before trusting your own extraction

Two independent public sources make a local derivation checkable — use them **before** asserting a mapping:

- **`daaximus` gist, "Windows 11 <build> Feature IDs"** —
  `https://gist.github.com/daaximus/f920abae5286d23ddc5817998838003b`
  Lines look like `Feature_AggressiveInputSuppression=43507710 ; ref(s): ntoskrnl.exe`. The
  `ref(s)` column names **which binaries reference the feature** — the fastest confirmation that a
  flag lives in the module you are disassembling.
- **`riverar/mach2` per-build dumps** — `features/ge_release/amd64/<build>.txt` and
  `features/ge_prerelease/amd64/<build>.txt`. Entries look like `AggressiveInputSuppression: 0`,
  i.e. the **build default state**. Diffing builds shows whether a default flipped (observed
  `26100.1` → 0 and `26200.5001` → 0) — the only evidence available when a feature has no
  registry override at all.

Both agreed with the locally cracked mapping (same IDs, same referencing module), which is what
turned a plausible hash into a verified one. Without that cross-check, present the mapping as
*inferred*, not verified.

### 1c. Name collisions: match exact names, never prefixes

`Feature_PEP` (62753472, present in the catalog, **explicitly disabled** on 26300.9974) is **not**
`Feature_Sx_PEP_Notification_Synchronization` — the latter is an ntoskrnl private-descriptor
feature (`__private_featureState`, `__private_IsEnabledFallback`, `__private_requiresFeatures`)
that appears in **no on-disk catalog**: grepping all of `/mnt/c/Windows` for that name returns
nothing, it exists only in the PDB.

Consequences:
- A prefix/regex sweep on `pep|power|suppress` will hand back the wrong flag. Confirm the exact
  symbol name from the PDB before flipping anything.
- Some kernel feature gates are **not addressable by ID** (no catalog entry ⇒ no `h(id)` key ⇒ no
  override). For those the state can only change via a build that ships a different default —
  which is worth stating plainly instead of hunting for a registry knob that cannot exist.

## 2. Do NOT try to derive an *ID* by hashing — the registry *key* is a different thing (§3)

Tested and all negative: SHA1/SHA256/MD5/CRC32 over GUID raw bytes (LE+BE), GUID strings
(upper/lower/braced/no-dash), feature-name strings (utf16/ascii, with and without `Feature_`).
IDs are assigned in Microsoft's build system; only the catalogs know them.

Also: `ntoskrnl` keeps the runtime feature table keyed by **GUID** (linked list, 16-byte compare
in `EmClientQueryRuleState` → helper), so a GUID you see in a disassembly cannot be named from the
binary alone — you need the staging catalog + the registry transform below.

## 3. Registry override layout, and the key transform

```
HKLM\SYSTEM\CurrentControlSet\Control\FeatureManagement\Overrides\<priority>\<key>
      EnabledState        DWORD   2 = enabled, 1 = disabled
      EnabledStateOptions DWORD   usually 0
```

Observed priority buckets (26300.9974): 0, 1, 4, 5, 8, 9, 15 — priority 9 held the bulk defaults
(2711/2738 enabled), priority 0 held the enablement-package overrides (705/1173 enabled).

**Trap — the priority enum names lie.** `RTL_FEATURE_CONFIGURATION_PRIORITY` in ntdll/ViVe source
reads `{0=ImageDefault, 1=EKB, 2=Safeguard, 3=ImageDefaultEditionOverride, 4=Service, ...}`, so it
is tempting to read "priority 1 = the enablement package's own switches" and present those as
"what the eKB flipped". On 26300.9974 priority 1 held only **14** features and every one was test
scaffolding (`Feature_KeyTest`, `Feature_DependencyTest`, `Feature_IdTest`, `Feature_ValidateTest`,
`Feature_E2EProxy101..115`) — not the 26H2 payload. The real eKB overrides sat at **priority 0**.
Enumerate a bucket and *look at the names* before claiming it is the update's switch list.

Also: don't try to isolate the update by bucket size alone — the enabled set was spread across
priority 0 (705) and priority 9 (2711), with no bucket that is exclusively "the update".

**`<key> = h(raw_id)`**, verified against 1615/4938 real mappings:

```python
def rol(x, n): return ((x << n) | (x >> (32 - n))) & 0xFFFFFFFF
def bswap(x):  return int.from_bytes(x.to_bytes(4, 'little'), 'big')
def h(x):
    t = (x ^ 0x74161A4E) & 0xFFFFFFFF
    t = bswap(t)
    t ^= 0x8FB23D4F
    t  = rol(t, 1)          # the kernel encodes this as `ror ebx, 0xFF`
    t ^= 0x833EA8FF
    return t
```

Where it comes from (so it can be re-derived after a future build): in `ntoskrnl`, the
`EnterpriseTempControls` path builder around the `%s\%lu` format string computes exactly this
sequence before formatting a registry path. Same transform keys the Overrides store.

Useful anchors: `Feature_AggressiveInputSuppression` = 43507710 (key 4258386061),
`Feature_PowerButtonSuppression` = 20297339 (key 4144141450), `Feature_PEP` = 62753472
(key 2172355727).

## 4. Crucial semantic: ABSENT ≠ DISABLED

A feature with **no override** falls back to the **build default** baked into its descriptor.
That default can change between releases **without any registry write** — which is exactly how
"the update flipped something" can happen invisibly, and why diffing the registry alone finds
nothing. Corollary: when a suspicious feature has no override, test it by *adding* an explicit
disable, not by looking for a changed value.

## 4b. Query the LIVE store before flipping anything — the check that saves a wasted reboot

A name in `featurestaging-ext-*.dll` or in a public ID list describes **some** build, not necessarily
the one running. A feature can have a name, an ID and a public reference entry and still be
**absent from the live feature store**.

`ntdll` exposes exactly what ViVeTool uses:

```csharp
[StructLayout(LayoutKind.Sequential)]
struct CFG { uint FeatureId; uint CompactState; uint VariantPayload; }
// EnabledState = (CompactState & 0x30) >> 4   2 = on, 1 = off, 0 = default
// Priority     =  CompactState & 0x0F
// RTL_FEATURE_CONFIGURATION_TYPE: Boot = 0, Runtime = 1

[DllImport("ntdll.dll")]
static extern int RtlQueryFeatureConfiguration(uint id, uint type, ref ulong stamp, out CFG cfg);
[DllImport("ntdll.dll")]
static extern int RtlQueryAllFeatureConfigurations(uint type, IntPtr stamp, IntPtr buf, out int count);
```

Run `scripts/feature-state-query.cs` (this skill): `featstate.exe <id...>` for named lookups,
no args for the whole store (`ALL <id> <state> <priority> <variant>` lines).

Observed on 26300.9974:

```
AggressiveInputSuppression  43507710  NTSTATUS=0xC0000225   STATUS_NOT_FOUND
PowerButtonSuppression      20297339  NTSTATUS=0xC0000225   STATUS_NOT_FOUND
PEP                         62753472  state=1 (disabled)  priority=9
store: 5028 entries — 3900 enabled, 1114 disabled, 14 default
```

Rules:

- **`0xC0000225` (STATUS_NOT_FOUND) ⇒ the flag does not exist in this build.** An Overrides key for
  it is a silent **no-op**. Never ask the user to reboot to test a flag without this check first —
  a no-op test reads back as "flag innocent" and sends the investigation the wrong way.
- **Enumerate, then name.** The live store is what the kernel reads and it includes features that
  have *no* override at all; a registry snapshot only shows what someone wrote.
- Dead symbols are normal: `Feature_AggressiveInputSuppression__private_featureState` can still
  exist in `ntoskrnl` (and in a PDB) while the store never registers the feature — renamed, merged
  or retired between builds.

## 4c. The "internal" API is the same store — don't chase it

Private/descriptor features (`__private_featureState` symbols in `ntoskrnl`) look like they should
live in a separate internal configuration, and `ntdll` does export `RtlQueryInternalFeatureConfiguration`
and `RtlQueryAllInternalFeatureConfigurations` with the identical signature/struct. Verified on
26300.9974: the internal enumeration returns **the same 5028 entries** and the same results
(`AggressiveInputSuppression`/`PowerButtonSuppression` → `0xC0000225`; `PEP` → state 1).

So if a feature is absent from the regular store, it is absent from the internal one too. That
rules out the "maybe the private flags are in a hidden store we haven't queried" hypothesis in one
call instead of an hour of speculation — worth doing explicitly and reporting as a negative result.

What this *does* imply: GUID-keyed kernel features that appear in no catalog and return
`STATUS_NOT_FOUND` by ID are **not addressable at all** from user mode — their state is whatever
the build's descriptor default says. Say that plainly rather than hunting a registry knob that
cannot exist.

## 5. Workflow: name everything, then flip ONE feature

0. Query the live store for every candidate first (§4b, `scripts/feature-state-query.cs`). Drop the
   ones returning `0xC0000225` — they cannot be flipped, and testing them wastes a reboot.
1. Snapshot all overrides (`scripts/feature-override-snapshot.ps1` in this skill) → `<key> <state>`.
2. Build the reverse map `key → (raw_id, name)` using §1 + §3 — or just run
   `scripts/feature-id-name-map.py --snapshot <file> --filter power`, which does both and prints the
   named ENABLED / DISABLED candidates (it also works as `--dump` for a plain ID table).
3. Filter enabled (state=2) and disabled (state=1) entries by keyword — `power|display|pep|standby|
   sleep|wake|lid|suppress|idle|monitor|clamshell` — to get a shortlist of named candidates.
4. Test ONE named feature:
   ```powershell
   $k='HKLM:\SYSTEM\CurrentControlSet\Control\FeatureManagement\Overrides\0\<key>'
   New-Item -Path $k -Force | Out-Null
   New-ItemProperty -Path $k -Name EnabledState        -Value 1 -PropertyType DWord -Force | Out-Null
   New-ItemProperty -Path $k -Name EnabledStateOptions -Value 0 -PropertyType DWord -Force | Out-Null
   # reboot, then measure with the WNF probe
   ```
   Undo = delete the key. Priority 0 wins over lower-priority buckets.
5. Verify with `scripts/wnf-state-probe.cs` (live WNF state) rather than event-log archaeology.

Never open with "disable all 3860 and bisect" — name the candidates first, then flip one.

## 6. Timing artefacts worth grabbing during such an investigation

- `WinSxS` keeps **older kernel builds** (`amd64_microsoft-windows-os-kernel_..._10.0.26100.NNNN_*`),
  so you can disassemble the pre-regression kernel and diff the suspect function against the current
  one. If the code is identical, say so plainly: the difference is runtime state, not code.
- An enablement package installs **no files**: check "files written in System32+drivers during the
  install window" — an empty result proves the change was a switch (feature/build number), not code.
- `Microsoft-Windows-FeatureConfiguration/Operational` records feature config changes but is
  frequently found cleared (`numberOfLogRecords: 0`); don't rely on it.

# Resolving WNF state names (Windows Notification Facility)

When a kernel function publishes state with `ZwUpdateWnfStateData`, the first argument is a pointer to
an **8-byte state name** in `.rdata`. Naming it converts an opaque call into a documented behaviour
contract — this is how `WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX` was identified as the thing that makes a
Modern Standby machine treat *display-off* as *clamshell*.

---

## 1. Decode the 8 bytes

```
value = little-endian qword at the name pointer
id1   = value & 0xFFFFFFFF     (low dword)
id2   = value >> 32            (high dword)
```

Listings print them concatenated as `id2 || id1`:

```
41C6013DA3BD3075  →  id1 A3BD3075  id2 41C6013D  →  WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX
```

`id2` clusters by component — all `41C6013D…` names in this area are **power (PO)** states. So even
before a lookup, `id2 == 41C6013D` tells you the publisher is the power manager.

## 2. Look the name up in public lists

Names/descriptions are reverse-engineered, not in MSDN. In order of usefulness:

| Source | What it gives |
|---|---|
| `github.com/rbmm/WnfNames` → `Wnf.txt` | bulk `name + id + SDDL-ish descriptor + description` lines; best for scripted grep |
| `github.com/ionescu007/wnfun` → `WellKnownWnfNames.py` | well-known subset in Python, easy to import |
| `redplait.blogspot.com` (Windows deep internals) | prose descriptions per state, best for *meaning* |
| `scripts/wnf-lookup.py` (this skill) | decodes a VA/qword and greps a local `Wnf.txt` if present |

Search strategy that worked: put the **symbol or state name** in quotes
(`"WNF_PO_INPUT_SUPPRESS_NOTIFICATION"`, `"PopEvaluateInputSuppressionRequired"`). Symptom searches
return how-to blogspam; component-name searches return the one technical hit.

## 3. Known power (PO) states worth memorising

All `id2 = 41C6013D`:

| id1 | name | meaning |
|---|---|---|
| `A3BD1875` | `WNF_PO_INPUT_SUPPRESS_NOTIFICATION` | "sourced from **battery(DC)**, lid closed, **no external monitor**" — the classic rule |
| `A3BD3075` | `WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX` | suppression state "based on power source, lid state, **monitor state**, external monitor state, opted-in policy" |
| `A3BD1075` | `WNF_PO_PRESLEEP_NOTIFICATION` | fires minutes before idle-sleep |
| `A3BD2875` | `WNF_PO_OPPORTUNISTIC_CS` | opportunistic connectivity window |
| `A3BD0875` | `WNF_PO_WEAK_CHARGER` | weak charger detected |

The pair 1875/3075 is the one to know: if a machine's gate publishes **3075**, its suppression decision
includes *monitor state*, so blanking the screen can by itself put the box into "suppressed" — with the
lid open and on AC. That single fact resolves most "screen-off acts like clamshell" reports.

## 4. Caveats

- **Descriptions are third-party.** Treat them as strong, citable hints (they matched the decompiled
  gates exactly here), not as Microsoft documentation. Say "documented by reverse-engineering" in
  reports.
- **Do not assume the publisher is the decider.** `ntoskrnl` publishes this state; the *input* to it came
  from a PEP driver (`AmdMicroPEP.sys` importing `PoFxRegisterPlugin`, subscribing to
  `GUID_CONSOLE_DISPLAY_STATE` / `GUID_MONITOR_POWER_ON` and **not** `GUID_LIDSWITCH_STATE_CHANGE`).
  Publisher ≠ source of truth — always walk one layer further.
- **Writers are privileged.** Whether a given state accepts a user-mode write depends on its SDDL;
  PO_* states are effectively SYSTEM-only. Do not propose "just write 0 to the state" as a workaround
  without testing writability first, and never in place of a supported fix.

## 4.5 Reading the state at runtime (read-only) — observe 0 / 1 / 2 directly

Naming the state makes the *decision* observable without a kernel debugger. `NtQueryWnfStateData` is
callable from user mode (same API `hidclass.sys` uses):

```
NTSTATUS NtQueryWnfStateData(PWNF_STATE_NAME StateName, PWNF_TYPE_ID TypeId,
                             PVOID ChangeStamp, PVOID Buffer, PULONG BufferSize);
```

```csharp
// csc.exe /platform:x64 read only; state name is the decoded qword
[DllImport("ntdll.dll")]
static extern int NtQueryWnfStateData(ref ulong stateName, IntPtr typeId,
                                      IntPtr changeStamp, byte[] buffer, ref uint size);
// size = 4 on entry/exit; buffer[0] == 0 | 1 | 2  (see §3 semantics)
```

Use it to replace inference with measurement: sample before the screen blanks, after it blanks, and
after input. `1` ⇒ input dropped; `2` ⇒ input delivered but presence never published; `0` ⇒ healthy.
This is the cleanest way to evaluate a proposed fix (disable the writer, change policy) without
waiting for the wake to fail.

If the query returns `STATUS_ACCESS_DENIED`, the state's SDDL is restrictive — run the probe from the
SYSTEM task (`scripts/run-elevated-via-task.ps1`) rather than concluding the state is unreadable.

## 5. One-liner sanity check

If the symptom is "panel times out, only the power button wakes it", the fastest hypothesis test is:
record the state name published by the suppression gate (section 1) and compare its `id1` with the
table above. `A3BD3075` ⇒ monitor state is in the decision, so *any* developer can reproduce it by
letting the screen blank — and the external-display veto will not help, because the same platform
"displays off" notification clears it.

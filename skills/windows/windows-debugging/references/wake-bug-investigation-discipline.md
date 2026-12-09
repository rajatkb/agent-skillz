# Investigation discipline for deep OS/hardware root-cause work

Learned the hard way during a multi-session Modern Standby wake-bug hunt on an ASUS ROG
GA403WR. The user is technical, engaged, and rejects shallow remediation dressed up as analysis.

## What the user pushed back on (verbatim signals → rule)

| Signal | Rule |
|---|---|
| "Stop suggesting me dumb solutions. DIG IN!!!" | When a targeted static path exists (symbols → hash → named feature → one lever), take it. Do NOT offer "disable the component / bisect thousands / reinstall" as the headline move. |
| "We are going in circles here. We need to figure what was different before thats not now !" | Frame every round as a **diff**: what changed between working and broken. Prefer comparisons (old build vs new build, registry snapshot, file-install timeline) over new theories. |
| "We have already done that shananigan did u forget ?" | Keep an **experiment ledger** (what was run, when, result) and re-read it before proposing a test. Re-proposing a completed test destroys trust faster than a wrong theory. |
| "amdmicropep cannot just be stopped it controls critical items in the system !" | Never propose stopping/disabling a **Boot-start platform driver** (PEP/ACPI/PMF class) as a diagnostic. Use passive instrumentation (ETW analytic channels) or static tracing instead. |
| "Why do you believe its some flag?" | Label every claim **verified / inferred / hypothesis**. When a structure turns out misidentified (e.g. a power-setting GUID table read as a feature descriptor), withdraw it explicitly in the next message. |
| "I am not convinced / no no I am trying to understand how X works" | That is a request for mechanism, not remediation. Answer the mechanism question; hold the fix options until asked. |
| "I did not get it what did u find ?" | Findings spanning several layers (raw IDs vs hashed registry keys vs human names) need a **plain-language abstract first** — what was cracked, what it means for this machine — then the evidence tables. A dense table with no abstract reads as no answer at all. |
| "what change did u do ? wtf" | Answering this is an **inventory task, not a reassurance task**. List every value written (old → new), every file created, every service/driver touched — then read the current values back and show them beside the originals. Unlisted changes read as violations, and "I only reverted it" is not evidence until the dump proves it. |
| "Sorry i did not understand any of it" | A comprehension failure, not a request for more evidence. Rewrite as a numbered plain-language story (what Windows normally does → what changed → what that means for this machine) with **zero** identifiers, GUIDs, offsets or field names on the first pass; keep the evidence table for the follow-up turn. |
| (self-check) | **Before proposing anything that costs a reboot, confirm the target exists.** Query the live feature store (`scripts/feature-state-query.cs`): `0xC0000225` = the flag is not registered in this build and the override is a silent no-op — a no-op test reads back as "flag innocent" and misdirects the hunt. |
| (self-check, not user-stated) | **Cross-validate your own derivation against an independent public source before asserting it.** A hash that self-consistently reproduces 1615 entries can still be misattributed; one comparison against a published ID list converts "inferred" into "verified". See `windows-feature-staging-ids.md` §1b. |
| "can you check somewhere else over internet or in online available binaries or anything if we need to figure out anything else before we go this way. Just collect more evidence" | This is a request to **widen the source set before changing anything** — public ID lists, per-build feature dumps (`riverar/mach2`), live store APIs, on-disk catalogs — not to re-argue the hypothesis. Honour it literally: gather, then report. Doing so is what revealed the target flag did not exist in the build at all. |
| "no no no. we are missing something look back in your decompiled code again!" | Re-read the listing end-to-end and enumerate **every** input to the decision, not only the ones already hypothesised. That pass surfaced two inputs that had never been identified (a per-processor index and the console-display-state variable) and one of them reframed the theory. |

## Order the ladder before decompiling

Cheap gates first. Each of these is a single query and any one of them can explain the whole
symptom set; running the expensive path first is how a two-month hunt happens.

1. `reg query "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\OEM" /v DeviceForm` —
   `0x2E` (46) means Windows classifies the laptop as a **gaming handheld**, and a wake-intent
   filter then rejects keyboard/touchpad/lid/peripheral wakes while whitelisting the power
   button. Ten seconds. See `gaming-handheld-deviceform-misclassification.md`.
2. `powercfg /devicequery wake_armed` cross-checked with `MSPower_DeviceWakeEnable` — if no HID
   device on the path is armed, nothing can wake it whatever the suppression state says.
3. Live feature store (`scripts/feature-state-query.cs`) — confirm any flag you intend to
   override actually exists in this build (`0xC0000225` = no-op).
4. Only then: suppression-state probe → PEP attribution → PEP presence chain.

## Validating a third-party fix report

When a stranger hands you a root cause, verify in this order and label every line
verified / inferred:

- **the claimed machine state** — run the exact query they name (`reg query`, `powercfg`), not
  an equivalent-looking one
- **the claimed enum/document meaning** — fetch the vendor doc; never trust a number↔label pair
  from the report
- **existence of the named component** — feature catalog parse for a feature ID, PDB string scan
  for a kernel symbol
- **whether it is actually active** — live store query; "exists in the catalog" ≠ "enabled on
  this machine"
- **whether the cited tool really sets it** — grep the tool's own config (WinUtil's
  `tweaks.json` contains zero `DeviceForm` hits, so the value came from somewhere else)

Then state plainly which rows remain unproven. Corroboration on 4 of 5 axes is strong enough to
test; it is not strong enough to assert.

## Loop-breaking heuristics

- **Identical binaries ⇒ runtime state.** If you can prove the suspect code is byte-identical across
  the regression boundary, say it plainly and stop decompiling — the next step must be a state
  measurement (registry value, WNF state, driver-reported field), not more disassembly.
- **Do not re-derive what an existing tool already ships.** Check the tool's own data files first
  (e.g. ViVeTool's `FeatureDictionary.pfs`, on-disk feature-staging catalogs) before writing hash
  brute-forcers [see `windows-feature-staging-ids.md`].
- **Prefer one named lever over a bucket bisect.** A bisect over thousands of switches is a
  last resort and reads as giving up; naming the candidate set is usually one grep away.
- **Measurement beats archaeology.** A live probe (see `scripts/wnf-state-probe.cs`) that prints
  the state every 250 ms answers in one 5-minute run what event-log forensics takes hours to infer.
- **Always state the expected readout before a probe** ("state 0 = no suppression, 1 = suppressed,
  2 = policy-disabled") so a surprising value immediately falsifies the model instead of being
  rationalised.
- **Correction cadence.** When the user corrects a premise (AC vs battery, lid open vs closed,
  external display state), rewrite the model *from their observation outward* and say which earlier
  claim it kills. Never defend a superseded explanation.

## Designing one experiment (and the three ways it fails)

- **Check the documented polarity of the setting *before* the test, not after.** The lid-action
  experiment was run with "Sleep" on the assumption that a non-clamshell lid policy would stop
  suppression. Microsoft documents the reverse — *"input suppression does not engage when the lid
  close action … is set to Do nothing"* — so that test could never have passed, and its failure
  (14 minutes of the user's time, one "you were wrong") carried no information. Read the vendor doc
  for the specific setting, write the predicted readout, then run it.
- **Boot-cached policy values make live changes inconclusive.** Power controls
  (`EnableInputSuppression`, lid policy, `PlatformAoAcOverride`) are copied into kernel globals at
  power-manager init. A `powercfg`/registry change without a reboot reads back "unchanged" and looks
  like a falsification. Either put the reboot inside the loop, or label the run **inconclusive
  before** asking the user to sit through it — never after.
- **If both outcomes of a test explain nothing, it is not a test.** When the hypothesis and its
  negation predict the same observation, spend the user's time on a discriminating measurement
  instead.

## Where probes and artefacts may be written

This user has stated it twice and firmly: **never create files under the `C:\` root** — no
`C:\Tools`, no `C:\Temp`. Windows-side tooling goes under the user profile
(`C:\Users\<user>\tools\<topic>\`) and logs/dumps under
`C:\Users\<user>\AppData\Local\Temp\<topic>\`; anything that can live in Linux goes to WSL `~/tmp`.
Disassembly dumps are multi-hundred-MB — keep them in `~/tmp`, not on NTFS.

If a probe already exists at a root path, move it and re-point the commands; a stale path in a
later probe command is how a "the probe produced no log" mystery starts. Leaving the move to the
end of the session means the user finds the violation first.

## Reporting shape that worked

Per turn: (1) what the new evidence shows, (2) which hypotheses it rules in/out, (3) the single
next step with its expected result and its undo. Keep options to a small table with a stated
recommendation — long parallel option lists ("you could do A, B, C, D") were the main source of
"we are going in circles".

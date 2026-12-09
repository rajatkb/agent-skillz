# Attributing a power-state regression to a driver (no debugger available)

Companion to chapter 10. Use when a Modern Standby / wake / display-power behaviour changed
after an update, hardware is exonerated, and both kernel-debug routes are blocked.

## Epistemic rule (user requirement — do not skip)

This user pushes back hard on inference dressed as fact. Every claim in a report must be
labelled:

- **measured** — came from an artifact: event log timestamp, registry value, disassembly
  instruction, file version, our own probe output.
- **inferred** — a model that fits the evidence but is not read from memory. Say so.

They corrected this twice ("why do you believe it's some flag?", "decompile more and bring
more certainty"). A wrong confident claim costs more trust than an explicit "I can't verify
this yet". When a hypothesis dies, **withdraw it in one sentence and move on** — do not
quietly re-anchor on a new theory.

Also check physical reality before proposing a test: they said "WTF u onto" when asked to
test on battery vs AC — a laptop has a charging port, and the premise (AC-only regression)
was already contradicted by their experience. Verify the premise against what the user has
already reported before spending their time.

## Method: gate → input global → writer → driver

1. **Find the decision and its inputs** (see `modern-standby-wake-path-decompile.md`).
   Grep the disassembly for the global: `grep -n "<va-hex-without-0x>" nt.asm` — comments
   carry the absolute VA, so drop the leading `0x` or you get zero hits.

2. **Prove the value was overwritten.** Read the compiled initial bytes out of `.data`:
   ```python
   # va -> file offset via section headers, then read n bytes
   ```
   If the initial byte is `01` and the runtime logic treats `0` as the bad state, then
   *something is actively writing 0* — that converts speculation into a fact and tells you
   a writer hunt is worthwhile. (Live example: `[nt+0xe0b564]` initial `0x01` = "lid open".)

3. **Find the single writer.** `grep -E "mov\s+byte ptr \[rip[^]]*\][^#]*# 0x<va>"`.
   One writer almost always means a callback, not a code path.

4. **Check if it is a callback slot.** Search for `lea rax, [rip...] # 0x<writer-entry>` —
   if the only reference stores it into `[rbx+0xNN]` of a table being filled, it is a
   registered interface, and the owner of the table is your culprit.

5. **Name the driver.** The PEP/plugin interface is registered by whoever imports
   `PoFxRegisterPlugin`. Scan every driver:
   ```python
   # pefile: iterate System32\drivers\*.sys imports, flag PoFxRegisterPlugin /
   # PoFxRegisterPluginEx. On a typical AMD laptop exactly one hits: AmdMicroPEP.sys.
   ```

6. **Confirm the driver's trigger without source.** Dump its power-setting GUIDs — power
   callback registrations are identifiable from the GUID bytes in `.rdata`:
   - `GUID_CONSOLE_DISPLAY_STATE` `6FE69556-704A-47A0-8F24-C28D936FDA47`
   - `GUID_MONITOR_POWER_ON` `02731015-4510-4526-99E6-E5A17EBD1AEA`
   - `GUID_LIDSWITCH_STATE_CHANGE` `BA3E0F4D-B817-4094-A2D1-D56379E6A0F3`
   AmdMicroPEP 1.0.47.0 contains the first two and **not** the lid GUID — so it reports
   *display state*, not lid state, and the "clamshell" reading is Windows-side.

   Decompiled call chain inside the driver (how to prove the trigger without source):

   ```
   140027e1c  copy GUID_CONSOLE_DISPLAY_STATE → PoRegisterPowerSettingCallback(cb = 0x140027b60)
   140027b60  callback: guid == CONSOLE_DISPLAY_STATE && size == 4 →
                value 0 (display OFF) → 0x140026d10(cl = 1)
                value 1 (display ON)  → 0x140026d10(cl = 0)
              guid == MONITOR_POWER_ON && value 0 → 0x140027d60 / 0x140027d90 → 0x140028120(dl = 1)
   140026d10  notif type = 4 (off) / 5 (on);  call [vtable + 0x58](obj, 1, cl)
   ```

   All three registered GUIDs share the **same** callback, so there is one display-state
   handler, not one per GUID. To locate it: resolve the IAT entry for
   `PoRegisterPowerSettingCallback` with pefile, then grep the objdump for
   `# 0x<IAT-VA>` — those are the three registration sites, and the `lea r8, [rip…]`
   immediately before each is the callback.

7. **Corroborate with the vendor's own release notes.** AMD MicroPEP 1.0.42.0 (Feb 2024):
   *"Provide support of S0i3 entry/exit notification to ISP and PMF"*. Display-off starts
   S0i3 entry ⇒ the notification fires on every screen blank. The driver is doing its
   documented job; the OS is misreading the state.

## Identify the WNF state and its consumer

The gate publishes an 8-byte WNF name read straight out of `ntoskrnl` `.rdata`. Match it
against public tables (`references/wnf-state-lookup.md`, `scripts/wnf-lookup.py`):

| State name | id1 / id2 | Documented meaning |
|---|---|---|
| `WNF_PO_INPUT_SUPPRESS_NOTIFICATION` | `A3BD1875` / `41C6013D` | DC power + lid closed + no external monitor |
| `WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX` | `A3BD3075` / `41C6013D` | power source, lid state, **monitor state**, external monitor state, opted-in policy |

Then find the **consumer** with `scripts/wnf-consumer-scan.py`: scan System32 + drivers for
the 8-byte name. On this build the subscriber is `hidclass.sys`
(`ExSubscribeWnfStateChange` / `ExQueryWnfStateData`) — i.e. suppression is enforced in the
HID stack, not win32k.

**Search the exact identifier on the web, not the symptom.** Kernel state and function names are
globally unique, so one query for `WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX` returned redplait's WNF
id table with the documented input list (power source, lid state, **monitor state**, external
monitor state, opted-in policy) — which is what converted an anonymous gate into a named input
list. Generic searches ("screen won't wake after update") return only forum noise. Once
decompilation hands you a symbol, GUID, or state name, that string is the highest-value query you
have.

## Suppression state semantics (all three measured)

| Published value | Meaning | Input reaches apps | Display-on request issued |
|---|---|---|---|
| 0 | not suppressed | yes | **yes** |
| 1 | suppressed | **no** (dropped) | no |
| 2 | would suppress, disabled by policy | yes | **no** — consumer tests `state != 0` |

This is why `EnableInputSuppression=0` "half-works": it moves 1 → 2. Caps Lock and clicks
come back, panel stays black.

## Workaround decision table (measured on GA403WR, 26H2)

| Lever | Effect | Cost |
|---|---|---|
| `EnableInputSuppression=0` | `Win32k 700` → 0 events since boot; input restored | display still does not wake (state 2) |
| `sc config amdmicropep start= disabled` + reboot | writer gone ⇒ byte stays at compiled default `1` ⇒ no suppression at all | loses AMD S0i3/PMF power-performance brokering (fans, idle draw, boost) |
| `PlatformAoAcOverride=0` + reboot | no Modern Standby session ⇒ no S0i3 entry ⇒ no clamshell | no sleep/hibernate at all |
| `powercfg /change monitor-timeout-ac 0` | never enters the state | screen never blanks |

Precedent worth citing: MS Q&A (Jun 2026, AMD laptop) — same idle-triggered MS failure with
AmdMicroPEP 1.0.44.0 + amdxe, resolved by disabling both drivers.

**Do not actually propose stopping `amdmicropep` to this user.** They pushed back hard:
*"amdmicropep cannot just be stopped it controls critical items in the system!"* It is a
Boot-start driver brokering platform power/performance states — disabling it is an amputation,
not a diagnostic, and presenting it as a "quick test" was the wrong call. Keep it in the table
as a last-resort mitigation only. When you need to *test* whether the PEP is the input, use a
passive instrument instead: `Microsoft-Windows-Kernel-Pep/Diagnostic` (Analytic channel,
`enabled: false` by default, one UAC to enable, revert with `/e:false`) or the feature-rule
test below.

## Dead ends and pitfalls (all hit in practice)

- **Secure Boot pins the debug flag.** `bcdedit /debug on` → *"The value is protected by
  Secure Boot policy"*. No local kernel debugging (`kd -kl`) on a stock laptop.
- **HVCI blocks LiveKD.** Its driver fails to load; symptom is a misleading
  *"symbols are not configured / specified module could not be found"*. Don't chase symbols —
  check `Win32CIM Win32_DeviceGuard.SecurityServicesRunning` first.
- **Feature IDs are not derivable.** `Feature_*` names exist only in the PDB; the binary
  stores a GUID and nothing string-searchable. There is no public GUID→ID mapping for
  niche features. Do **not** invent an ID from a SHA-256 of the GUID and set a registry
  override — that is how a wrong registry write happens. Also verify that the address you
  think is a feature descriptor isn't a power-setting GUID table (adjacent strings like
  "Critical Battery Index" give it away).
- **Modern Standby suspends user-mode processes.** A PowerShell poller stops dead exactly
  at display-off; you cannot sample topology/timers during the dark window from user mode.
  Use event logs after the fact, or kernel-side ETW.
- **Build drift invalidates every address.** After any Windows update, re-check
  `ntoskrnl`/`win32k*` file versions first — 26H2 moved our gate from `0x76e5a6` to
  `0x76f74b`. Symbols from an *older* cached PDB (from a minidump of a previous build) are
  still useful for **naming** functions and subsystems; they are not address-accurate.
- **`cdb -c` mangles a symbol path.** `-c ".sympath srv*...; .reload; !analyze -v; q"`
  swallows the rest into the path and hangs. Pass `-y <srv*path>` and keep `-c` to commands.
- **Minidumps need elevation to read.** Copy `C:\Windows\Minidump\*.dmp` to a temp dir first,
  then analyse non-elevated.
- **PowerShell `*>` redirection writes UTF-16LE.** A log captured with
  `powershell -Command "& tool.exe 60 *> C:\temp\out.log"` reads from WSL as NUL-riddled,
  space-separated text and parses as garbage. Decode with `.decode('utf-16-le')` before
  parsing, or redirect with `Out-File -Encoding utf8`. Do not conclude the tool produced
  nothing — the probe output was there, just in UTF-16.

## Prove whether the CODE changed — diff the kernel builds (WinSxS)

Run this **before** any further decompilation once a regression has a date. It converts
"something changed" into "the code did not change, a value did", and it is fast.

Windows keeps prior kernel builds in the component store:

```powershell
Get-ChildItem 'C:\Windows\WinSxS' -Recurse -Filter 'ntoskrnl.exe' |
  ForEach-Object { $_.VersionInfo.FileVersion + '  ' + $_.LastWriteTime.ToString('yyyy-MM-dd') + '  ' + $_.FullName }
# also: C:\Windows\System32\ntoskrnl.exe is the live one
```

Copy the pre-regression and current builds out to a scratch dir, disassemble both
(`llvm-objdump -d --no-show-raw-insn --x86-asm-syntax=intel`), then compare five things:

1. the decision gate's instruction sequence
2. **the set of callers** (`grep -c "call.*0x<gate>"` on both) — a new caller is the regression
3. the writer of the input global, and its surrounding conditions
4. the compiled `.data` default of that global
5. `grep -c` of the key constants/WNF names

Worked example (GA403WR, 26H2): `9711` (14 Oct, pre) vs `9974` (12 Nov, post) — gate identical,
**the same three callers**, writer identical, default `0x01` identical. Same conclusion for
"what did the update install": query files written inside the update window

```powershell
Get-ChildItem 'C:\Windows\System32','C:\Windows\System32\drivers' -File |
  Where-Object { $_.LastWriteTime -ge '2026-10-27 04:00' -and $_.LastWriteTime -le '2026-10-27 06:00' }
```

— zero results ⇒ the enablement package shipped **no binaries**, it flipped a state. So the
suppression code was not rewritten; an input value changed. **That is the point where static
analysis legitimately ends** — kernel variable values leave no signature in a binary. Say so
plainly instead of decompiling further.

## Measure it live — the WNF probe

`scripts/wnf-state-probe.cs` reads the published state from user mode
(`NtQueryWnfStateData`, no admin for PO_* states, 250 ms sampling, prints only on change).
Compile with `csc.exe` (see the header comment), run it, then have the user let the display
time out. This replaces inference-from-event-log with a direct readout and makes every
candidate fix testable in **one display timeout**.

Measured on GA403WR/26H2 (AC, HDMI attached):

| Time | state | note |
|---|---|---|
| 18:44:15 | 0 | screen on |
| 18:49:29 | **1** | 5 m 14 s after start = the 300 s video-idle timeout, to the second |
| 18:49:46 | 0 | power button only; a mouse click during the dark window changed nothing |

`veto byte` stayed `0` throughout — so the external-display condition never became true, which
is why testing with and without the monitor changed nothing. Quote that byte when the user
insists the monitor should have protected them.

## Which feature did the enablement package flip?

When a regression lands on an enablement package (KB5121794 = 26H2, "a small, quick-to-install
master switch that activates the features"), the question "what did it change" has a registry
answer — the package writes **feature overrides**.

```powershell
# MUST be -Recurse: the tree is Overrides\<priority>\<FeatureID>. A non-recursive listing
# returns only the empty priority keys (0,1,3,4,...) and looks like "no overrides exist",
# which is how an earlier pass of this investigation wrongly concluded there was nothing there.
$all = Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\FeatureManagement\Overrides' `
         -Recurse -ErrorAction SilentlyContinue |
       Where-Object { $_.PSChildName -match '^\d{6,}$' }
$all.Count
# EnabledState = 2 → on, 1 → off, absent → cloud default
```

Ga403WR after 26H2: **5033 overrides, 3860 with `EnabledState=2`**. That is the trip. Each key
holds only `EnabledState` / `EnabledStateOptions` — **no name, no timestamp** — so the culprit
cannot be found by searching for a name or by install date.

Distribution across priority buckets on that machine (enabled / total) — bisect in this order,
largest-installed first, because the eKB writes into the low-priority buckets and `9` looks like
the shipped baseline set:

| priority | enabled / total |
|---|---|
| 0 | 705 / 1173 |
| 4 | 290 / 569 |
| 9 | 2711 / 2738 |
| 15 | 183 / 531 |
| 1 | 5 / 14 |
| 5 | 1 / 3 |
| 8 | 4 / 5 |

**"Is it a feature at all?" — one reboot, binary answer.** Snapshot every `(FeatureID,
EnabledState)` pair to a file (that is the backup), set them all to `1`, reboot, reproduce with
the WNF probe, then restore from the snapshot. `scripts/feature-override-snapshot.ps1` does all
three steps (`-Action snapshot|disable-all|restore`) and handles the `Overrides\<priority>\<id>`
path layout. Behaviour gone ⇒ a feature is responsible and you
bisect buckets; behaviour unchanged ⇒ features are **not** the cause and you stop chasing flags.
Warn first: with thousands of features off, the UI looks like an older build for one boot.

### A staged feature can force `EnableInputSuppression` on

Boot-time policy init (`nt+0xc49a1c`, build 9974):

```
140c49a20  if [0xe67460]==0 or [0xe6745c]==0 → exit (all flags keep defaults)
140c49a3b  eax = [0xe0b7fc]                  ; registry IgnoreLidStateForInputSuppression (-1 = absent)
140c49aab  byte [0xe67948] = 1               ; the gate's `bl` input — always 1 on this machine
140c49ab2  lea  rcx, [GUID 8B664DB5-6865-493D-9E90-24DCC58F5B7E]
140c49ac1  call EmClientQueryRuleState
140c49ac6  cmp  state, 2                     ; feature ENABLED
140c49acd  mov  byte [0xe67954], 1           ; EnableInputSuppression = 1 — REGISTRY IGNORED
140c49ad6  else → eax=[0xe0b7f8]; default 0, -1 = absent, else !=0 ⇒ 1
```

So `EnableInputSuppression` is **not purely a registry policy** — an enabled feature wins. That
gives a decisive test needing one reboot and the WNF probe:

| `EnableInputSuppression=0` + reboot, then state at display-off | Conclusion |
|---|---|
| **2** | registry in control ⇒ no feature forcing it ⇒ the changed input is the clamshell byte |
| **1** | a feature is forcing suppression ⇒ that feature is the tripwire; bisect the enabled set |

### GUID → FeatureID is not derivable (tried exhaustively)

Against all 4938 IDs in the registry, both gate GUIDs were matched using 4 hash algorithms ×
6 encodings (upper/lower/braced/no-dash string, `bytes_le`, `bytes_be`) × 2 endiannesses →
**zero hits**. The ID space is sparse (0 random hits in 2000 samples), so a real match would
have stood out. Feature IDs are *assigned*, not computed — never write an override for a
guessed ID.

## Behavioural discipline when the diff comes back identical

The user's words: *"we are going in circles here. We need to figure what was different before
thats not now."* That landed after three consecutive turns of proposing levers
(`EnableInputSuppression=0`, `PlatformAoAcOverride=0`, driver disable) with no new evidence
between them.

- **Do not re-pitch the same workaround table.** Once the build diff returns identical, the
  next move is an instrument (this probe, an ETW channel), not another lever.
- **Keep an experiment ledger and consult it before every proposal.** Mid-session the
  `EnableInputSuppression=0` + reboot test was proposed again after it had already been run and
  reverted — answered with *"We have already done that shananigan did u forget?"*. The prior
  result (input returned, display stayed dead ⇒ state 2 ⇒ registry in control, so no feature is
  forcing suppression) was the single most load-bearing fact in the whole investigation, and it
  was nearly discarded. Before suggesting a test: search the session/notes for that exact test,
  and if it ran, quote its result and build on it instead of asking again.
- **When the user restates their own experience a third time, treat it as a constraint that
  falsifies your model, not as confusion.** "It never slept and always woke on input", repeated
  after two theories that assumed otherwise, invalidated both.
- **Eliminate inputs one at a time and say which one you are eliminating**: disabling
  `amdmicropep` and watching whether the state still flips to 1 tests exactly one input.
- **Withdraw dead hypotheses in a single line** and leave them withdrawn. Two in this session:
  "WinUtil's S3 toggle was undone" (killed by `Kernel-Power 506` counts showing Modern Standby
  active through September, i.e. before the regression) and "an active external display vetoes
  suppression" (killed by the user: it failed with no monitor and with the OLED too).
- Reconcile contradictory user reports against your own model explicitly — a user saying "it
  never slept and always woke on input" is data, not confusion.

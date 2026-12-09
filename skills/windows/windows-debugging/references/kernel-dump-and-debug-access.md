# Getting kernel evidence on a locked-down machine (hangs, not bugchecks)

Use when the symptom is *"component X stopped responding"* but the box never crashes: no bugcheck,
nothing in the event log names a culprit, and the only way to answer "which component" is a kernel
dump or a live attach. Covers what modern platform security blocks, what still works, and the
headless `cdb` workflow.

---

## 0. Always start with the dumps that already exist (free, no reboot, no risk)

`C:\Windows\Minidump\*.dmp` is ACL'd to Administrators — copy out once, then analyse unelevated:

```powershell
New-Item -ItemType Directory -Force C:\Temp\kd | Out-Null
Copy-Item 'C:\Windows\Minidump\*.dmp' C:\Temp\kd -Force      # needs admin once
```

Analyse with **`cdb`** (headless WinDbg) and read only five lines:

```powershell
$cdb = 'C:\Program Files\WindowsApps\Microsoft.WinDbg_<ver>_x64__8wekyb3d8bbwe\amd64\cdb.exe'
$sym = 'srv*C:\Symbols*https://msdl.microsoft.com/download/symbols'
& $cdb -y $sym -z 'C:\Temp\kd\100726-52359-01.dmp' -c '!analyze -v;q' |
    Out-File -Encoding utf8 'C:\Temp\kd\a.txt'

Select-String -Path C:\Temp\kd\a.txt -Pattern 'BUGCHECK_CODE|FAILURE_BUCKET_ID|IMAGE_NAME|MODULE_NAME|PROCESS_NAME|SYMBOL_NAME'
```

`scripts/triage-minidumps.ps1` does the copy + loop + summary.

**Pitfall that cost a stalled run:** do **not** put `.sympath`/`.reload` inside `-c`. The semicolons
are re-parsed into the symbol path (`Symbol search path is: srv*...; .reload; !analyze -v; q`) and
the debugger then waits forever. Symbols go through `-y`; `-c` holds commands only.

Install the debugger with `winget install --id Microsoft.WinDbg --accept-source-agreements
--accept-package-agreements`. It is a Store package, so `C:\Program Files\WindowsApps` cannot be
*listed* by a normal user (Access denied) even though `Test-Path` on a known subpath is True and
`cdb.exe` executes fine.

Worked example from the GA403WR (three dumps, all unrelated to the wake bug — that is itself the
result: **no dump of the failing state existed**):

| Dump | Code | Bucket |
|---|---|---|
| 080626 | `0x139` | `CORRUPT_LIST_ENTRY` in a game process — app fault |
| 080726 | `0x50` | `AV_stornvme!NVMeHwAdapterControl` — storage driver |
| 100726 | `0x113` subtype `0x19` | `0x113_19_nvlddmkm!unknown_function`, stack `dxgkrnl!DpiFdoHandleSurpriseRemoval → DpiFdoDispatchPnp → nvlddmkm` |

`0x113` = `VIDEO_DXGKRNL_FATAL_ERROR`; **surprise removal** means the GPU fell off the PCI bus.
`Arg3` = vendor ID (`0x10de` NVIDIA), `Arg4` = device ID. This is the same signature reported for
other 2025/26 ASUS laptops (`dxgkrnl!DpiFdoHandleDevicePower → nvlddmkm`) — a display-power-path
fault family, but it predated the symptom on this machine, so it was correlation, not cause.

## 1. Before promising anyone a hang dump, check whether debugging is permitted

Both usual routes can be blocked by platform policy. Check first — otherwise you burn an evening.

```powershell
bcdedit /debug on                      # must succeed for local KD
# → "The value is protected by Secure Boot policy and cannot be modified or deleted."

(Get-CimInstance -Namespace root\Microsoft\Windows\DeviceGuard -ClassName Win32_DeviceGuard).SecurityServicesRunning
# → 2,3,4  means HVCI (Memory Integrity) is running → LiveKD's driver cannot load
```

`kd.exe -kl` answers explicitly when the flag is off:
`Local kernel debugging is disabled by default. You must run "bcdedit -debug on" and reboot`.

LiveKD failure signatures (both seen):
- `WARNING: Symbol server support appears to be unavailable … Use -k <…>\kd.exe` then an
  interactive `_NT_SYMBOL_PATH` prompt → the task hangs with no output file.
- after fixing the prompt: `Ensure that your symbol path is correctly configured… Symbols are
  required in order to initiate a debugging session. The specified module could not be found.`

## 2. The three routes, in order of invasiveness

| Route | What you get | What it costs |
|---|---|---|
| **Crash-on-demand dump** (`CrashOnCtrlScroll`) | full kernel dump of the hung state; `!analyze -v` + `!stacks 2` on all threads | one forced bugcheck `0xE2` at the moment of the hang + a reboot; no security change |
| **Memory Integrity off** (`HVCI` → 0) | LiveKD works: repeatable live kernel snapshots, no crash | security feature off until reverted; reboot |
| **Secure Boot off in BIOS** | `kd -kl` live attach, `!powertriage` | most invasive: BitLocker recovery, anti-cheat, Win11 requirements |

### Crash-on-demand recipe (the default choice)

```
HKLM\SYSTEM\CurrentControlSet\Services\i8042prt\Parameters\CrashOnCtrlScroll = 1   (DWORD)
HKLM\SYSTEM\CurrentControlSet\Services\kbdhid\Parameters\CrashOnCtrlScroll  = 1   (DWORD, USB)
HKLM\SYSTEM\CurrentControlSet\Control\CrashControl\CrashDumpEnabled  → 2 (kernel)  # 3 = complete = RAM-sized
reboot
```

At the hang: **Right-Ctrl + Scroll-Lock, twice** → bugcheck `0xE2` → dump written → machine reboots.
Analyse the same way as §0; the interesting output is not the (synthetic) bugcheck but `!stacks 2`,
then `!thread` / `!irp` on the blocked stacks, plus `!vm` and any `PDC`/`PLM` (`ModernExecServer.dll`)
waits. A watchdog bucket of `0x14F_PLM_IMAGE_ModernExecServer.dll` — "a system component failed to
respond… preventing the system from exiting connected standby" — is the known shape of an MS-exit
stall; that is the phrase to look for when a vendor says "component X failed to respond".

## 3. Running elevated captures without repeated UAC

The user hates repeated consent prompts. Create the task **once** (single UAC), then trigger it as
often as needed from a normal shell — `schtasks /run` on your own task is not privileged:

```powershell
schtasks /create /tn "kd-capture" /tr "powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Tools\kd\capture.ps1" `
         /sc once /st 23:59 /ru $env:USERNAME /rl HIGHEST /f

schtasks /run /tn "kd-capture"          # no elevation needed, runs elevated
```

`scripts/run-elevated-via-task.ps1` wraps this. Two rules:

- **Parameterise via files, not via the task command line** (`label.txt`, `kdcmd.txt`), so one task
  serves every capture and you never have to re-create it (which would cost another UAC).
- **Verify the artifact, not the exit code.** `schtasks /run` returns `SUCCESS` even when the task
  body fails; check the dump/log file size. Two capture attempts were "running" and producing
  nothing (interactive prompt, then missing module) before that check was added.

Also note: `kd.exe` launched from the WindowsApps package path failed with *"The specified module
could not be found"*; copying the package's `amd64` folder to `C:\Tools\Dbg\amd64` and using that
path worked. Copy it before blaming symbols.

## 4. Reporting the result

Name the component and the wait, not the dump: "thread X blocked in `PopSetDisplayState` waiting on
PLM", "dxgkrnl surprise-removal of the display FDO", "`nvlddmkm` faulting in `DpiFdoHandleDevicePower`".
That is the sentence a vendor case needs, and it is the only thing a dump adds over event-log forensics.

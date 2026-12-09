# Vendor firmware & driver-package forensics (testing an EC / "reflash will fix it" hypothesis)

Use when: the case has collapsed to "it must be firmware", the user proposes a
reflash, or you need to know what a vendor driver/BIOS package actually installs.
Companion to `modern-standby-wake-forensics.md` §17–§21 (wake path inventory,
`_PRW`/`_S0W`/`_DSW`, FRTP gate bits).

---

## 0. The mistake this file exists to prevent

**A driver rollback is not a package uninstall.** On GA403WR the ASUS SCI package
`asussci2 3.1.72.0 → 3.1.70.0` was reverted via INF/driver rollback and treated as
"falsified". Wrong: the package ships **~100 user-mode files** (EC DLL, app service,
optimization, software manager) that an INF rollback never touches. The hypothesis was
retracted on bad evidence and had to be reopened.

Rule: before treating "rollback didn't fix it" as a falsification, **enumerate what the
package actually installs** (§1). If it installs more than the driver, the falsification
test is a full uninstall (§1.2).

---

## 1. What does this package really put on disk?

### 1.1 Enumerate the installed payload (DriverStore)

```powershell
# Active driver + INF
Get-CimInstance Win32_PnPSignedDriver | Where-Object { $_.DeviceName -match 'ASUS System Control' } |
  Select-Object DeviceName,DriverVersion,InfName,DriverDate

# Every staged package of that family, with DriverVer from the INF + hashes
Get-ChildItem 'C:\Windows\System32\DriverStore\FileRepository' -Directory -Filter 'asussci2.inf_amd64*' |
  ForEach-Object {
    $inf = Get-ChildItem $_.FullName -Filter *.inf | Select-Object -First 1
    (Select-String -Path $inf.FullName -Pattern 'DriverVer\s*=').Line
    Get-ChildItem $_.FullName -Recurse -File |
      Where-Object Extension -match '^\.(sys|dll|exe|inf)$' |
      ForEach-Object { '{0,-52} {1,9} {2}' -f $_.FullName.Replace($_.DirectoryName,''), $_.Length,
                       (Get-FileHash $_.FullName -Algorithm SHA256).Hash.Substring(0,16) }
  }
```

GA403WR result (why it matters):

```
AsusWmiAcpi.sys                     50,952    ← the ONLY file an INF rollback restores
AsusECDLL\AsusEC_X64.dll         3,120,688    ← ASUS's interface to the embedded controller
AsusECDLL\AsusEC_ARM.dll         3,566,640
AsusAppService\AsusAppService.exe  1,168,432
ASUSOptimization\…                24 files
ASUSSoftwareManager\…            ~28 files
```

Hashes of the same file across two staged versions let you prove whether a "new"
package changed anything at all (here `AsusWmiAcpi.sys` was byte-identical in size
across versions, differing only in build timestamps and string count — a weak suspect,
stated as such rather than declared exonerated).

### 1.2 Full-removal test (the real falsification)

1. Settings → Apps → uninstall *ASUS System Control Interface v3* (and any
   *Component Firmware Update* entry).
2. Remove the staged driver: `pnputil /delete-driver oemNN.inf /uninstall /force`
   (find `oemNN` via `pnputil /enum-drivers` → the `asussci2` one).
3. Confirm the DriverStore folder and the user-mode folders are gone.
4. Reboot, retest one standby cycle, re-read `507` exit reason.

If the symptom survives *that*, the package is falsified. Anything short of it is not.

---

## 2. Identifying an installer without archive tools

Vendors ship Inno/NSIS/7z-SFX installers; `7z`, `unzip` and `innoextract` are often
absent, and installation of them needs root — **ask the user, do not just try**.

```python
b = open(exe,'rb').read()
for sig,name in ((b'7z\xbc\xaf\x27\x1c','7z'),(b'PK\x03\x04','zip'),
                 (b'Nullsoft','NSIS'),(b'Inno Setup','Inno'),(b'InstallShield','IS')):
    i = b.find(sig);  print(name, i if i>=0 else '-')
```

Both ASUS packages here were **Inno Setup with 7z payloads** (7z signature ~4.3 MB in).
You usually don't need to extract them: the *installed* copy of every file is in the
DriverStore, which is readable without root. Prefer §1 over fighting the installer.

---

## 3. Firmware inventory via ESRT (`UEFI\RES_*`)

ESRT is the OS's own list of updatable firmware components. It confirms a flash landed
without trusting the vendor tool's log.

```powershell
Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -like 'UEFI\RES_*' } | ForEach-Object {
  $fv = Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_FirmwareVersion'
  $v  = Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_DriverVersion'
  '{0,-26} {1,-46} fwver={2,-14} drvver={3}' -f $_.FriendlyName,$_.InstanceId,$fv.Data,$v.Data }
```

GA403WR after flashing 312:

| Component | fwver |
|---|---|
| `ROG Zephyrus G14 UEFI` `{75E1F0FA-…}` | **312** ← BIOS, named |
| `Device Firmware` `{900C2B59-…}` | 2453 |
| `Device Firmware` `{7A60E0B6-…}` | 3 |
| `Device Firmware` `{E59C41A3-…}`, `{82B4D02C-…}` | 1, 1 |

Entries without a vendor-registered name render as plain "Device Firmware" — **one of
them may be the EC, but ESRT does not say which. Never assert that it is.**

---

## 4. The Windows-side EC / component-firmware channel

```
HID\VID_0B05&PID_19B6&COL03   "ASUS Component Firmware Update"   service=WUDFRd
```

- This HID collection is how ASUS pushes component (EC/keyboard) firmware from Windows.
  MyASUS/ASUS Software Manager talk over it.
- Its failure mode is visible elsewhere: `Kernel-PnP 219` "\Driver\WUDFRd failed to load"
  on this instance with status `0xC0000365`. A broken channel explains a **silently
  skipped EC/component update** — but check current state before claiming it:
  `Status=OK / Problem=0` means it is healthy *now* (it was transient here).
- Query it as class `Firmware`, not `HIDClass`, when listing (`Get-PnpDevice -Class Firmware`).

---

## 5. Reading a BIOS package (capsule → volumes → EC hints)

```python
import zipfile, lzma, re
# 1) unzip: ASUS ships "<MODEL>AS<ver>.zip" containing one raw image, e.g. GA403WRAS.312
# 2) identify: EFI capsule starts with a 16-byte GUID, header size at 0x10
# 3) find firmware volumes: b'_FVH' occurs at FV+0x28; FvLength at FV+0x20, HeaderLength at FV+0x30
# 4) many FV bodies are LZMA-compressed: decompress with Python's stdlib
d = lzma.LZMADecompressor(format=lzma.FORMAT_ALONE)
blob = d.decompress(img[off:off+20*1024*1024], max_length=24*1024*1024)
```

Pitfalls that cost time here:

- **`max_length` silently truncates.** First attempt capped at 8 MB against a 20 MB volume
  and the FV header then reported a length past the buffer — looked like a parse bug.
- **The FFS walker returns 0 files and it means nothing.** The volume body starts with
  `0xFF` padding before the first file; a walker that stops on an all-`0xFF` GUID reports
  "empty" for a volume that has content (the EC marker sat ~1 MB into that same volume).
  Treat "0 files" as "walker gave up", not "volume is empty".
- Only 1 of 64 `\x5d\x00\x00` (LZMA) offsets decompressed with `FORMAT_ALONE`; the rest are
  false positives or use vendor framing. Do not conclude a payload is absent because most
  streams fail.

What the image *does* prove about the EC:

```
gAmdCpmPkgTokenSpaceGuid → PcdECFwVersion      ← BIOS tracks the EC firmware version
gAmdCpmPkgTokenSpaceGuid → PcdECPcbVersion     ← and the EC PCB revision
24 4A 49 47 24 01 49 49 54 38 39 38 37   →   "$JIG$" 0x01 "IT8987"   ← ITE EC chip marker
```

`IT8987` is an **ITE embedded controller**; `$JIG$` is the factory programming record.
That is evidence the package *knows and versions* the EC — it is **not** proof that a
standalone EC firmware blob is present, nor that a flash rewrote it. Say which one you have.

**String-hunt false positives:** `NUVOTON` appeared in the BIOS volume and looked like an
EC vendor hit — it was a TPM vendor list (`ATMEL, BROADCOM, INFINEON, INTEL, …, TPM
Firmware`). Always print ±200 bytes of context before believing a marker; `ITE` as a bare
token matched x86 opcode bytes six times.

### 5.1 Classify every volume — that is how you *prove* an EC blob is absent

Section 5 gives you markers; this gives you a verdict. An EC firmware image is a
64–128 KB block of dense, string-less code, so classify each volume by **non-`0xFF`
density, entropy and string count**, then scan the whole image for anything shaped like one:

```python
def profile(b, off, ln):
    seg = b[off:off+ln]
    nonff = sum(1 for x in seg if x != 0xFF)          # density
    ss    = re.findall(rb'[\x20-\x7e]{6,}', seg)      # string count
    return nonff, len(ss)                             # plus entropy(seg[0x48:0x48+8192])

# longest non-0xFF runs (>4 KB) inside a region: finds real payloads hidden in padding
start = None
for i, byte in enumerate(seg):
    if byte != 0xFF and start is None: start = i
    elif byte == 0xFF and start is not None:
        if i - start > 4096: print('run', hex(off+start), i-start)
        start = None

# whole-image hunt for an encrypted/compressed EC blob:
# 32 KB windows, entropy > 7.5, no printable string >= 8 chars, not mostly 0xFF
```

GA403WR / BIOS 312 result — every volume accounted for:

| Region | Size | Profile | Content |
|---|---|---|---|
| main FV (LZMA) | 20,418,576 B decoded | code | `IT8987` **0 hits**; `ECFW` 1 hit = only the token name `PcdECFwVersion` |
| `FV @0x019B0800` | 65,536 | 99 non-FF bytes, entropy 0.05 | **empty** |
| `FV @0x019C0800` | 131,072 | 2 % non-FF, entropy 2.22 | NVRAM: `StdDefaults`, `PlatformLang`, `AMITSESetup`, `AsusSCPCVariable` |
| `FV @0x01A00800` / `0x01D00800` | 3 MB ×2 | 20 % non-FF, entropy 1.81 | NVRAM mirrors, `$BOOTEFI$`, `GA403WR`, build date |
| tail 522 KB | 522,240 | **one** string in the whole region | pure `0xFF` + 48 bytes `$JIG$ 0x01 I IT8987` |
| whole image, 32 KB windows | — | high-entropy + string-less | **candidates: 0** |

Verdict, and why it matters:

- **This BIOS package contains no EC firmware image.** The flash had no EC stage to run, so it
  could not repair an EC↔DLL protocol mismatch.
- Therefore "the BIOS flash didn't help" is **not** evidence against an EC hypothesis (§23 of
  the companion file) — it is evidence the flash was never able to reach the EC.
- The EC's only update paths are the component-firmware HID channel (§4) or an ITE JIG
  service reflash (§6).

### 5.2 "Should I have flashed BIOS *before* installing the driver package?"

Asked verbatim, and the answer has three parts:

1. **In principle yes** — firmware → chipset → vendor software, because drivers are written
   against firmware capabilities. A package built for a newer EC than the machine carries
   fails in exactly the silent way this file documents.
2. **The user usually has no control over it** — Windows Update pushes vendor *software* and
   never vendor *BIOS*. GA403WR: BIOS 309 (Sep 2025); SCI 3.1.72.0 built 14 Sep 2026 and
   installed by WU on 27 Oct; BIOS 312 released 22 Sep 2026 but flashed only on 28 Oct.
3. **Here it made no difference** — §5.1 proves the BIOS carries no EC payload, so flashing
   first, second or never leaves the EC byte-identical.

Rule to carry: keep the machine's firmware current from the vendor support page, and do not
let Windows Update be the source of vendor system software. Then check §5.1 before promising
that any flash will touch the EC.

---

## 6. EC restore ladder — what can actually rewrite an EC

Ranked cheapest/safest first. EC firmware is an ITE chip's own flash; it is **not**
rewritten by a Windows driver update, and often not by a plain BIOS reflash of the same version.

| # | Action | Notes |
|---|---|---|
| 1 | **MyASUS → System/Component update** (uses the §4 HID channel) | cheapest check, no flashing risk, no EC version change expected |
| 2 | **Re-run the official BIOS package** with AC connected + battery > 50 % | WinFlash does BIOS *then* EC; a silently-failed EC stage is a real failure mode. Any EC/BIOS version printed at the end is your proof the stage ran |
| 3 | **Downgrade → upgrade** (e.g. 309 → 312) | the EC usually only reflashes on a **version change**, so reflashing the same version can skip it |
| 4 | **Service-centre ITE JIG reflash / RMA** | the `$JIG$` path; the only option for a corrupted or half-written EC |

Relevant precedent (grade it when citing): ASUS ROG forum G614PR — *"EC resets and BIOS
downgrades can't fix this: the keyboard firmware is separate from the BIOS, and only a
successful reflash of the ITE chip brings it back."* Third-party repair write-up (ROG
G513RC): *"Cross-flashed or mismatched BIOS and EC firmware producing incorrect ACPI
tables"* → *"ACPI power-state bug triggered by idle, sleep, or Modern Standby."* Counter-
precedent: ROG 1167041 (G615LP) — BIOS 340 + 40 s EC drain + disabling wake sources all
failed on an ACPI GPE storm. So: plausible lever, not a guaranteed fix.

---

## 7. Hard limits — say these instead of inferring

- **EC runtime values are not readable from user mode.** The FRTP table sits at a physical
  address (`FRTB`) the EC supplies; reading it needs kernel-mode access (RW-Everything or
  a signed driver). Report "these bits gate wake", **never** "the bits are clear".
- **The running EC firmware version** is only exposed via MyASUS / ASUS WMI-ATK, not via
  any path these tools give you. If you cannot read it, say the EC stage is *unverified*.
- A BIOS flash is a **falsification test**, not a fix: record it as one (§17.2 of the
  companion file) and do not offer a second flash as a remedy.

---

## 8. Communication (user-enforced)

- When citing an article/forum post: give the **URL, the verbatim quote, and the grade**
  (official vs third-party; same model vs analogous; quotation vs inference) in the same
  breath. This user asks "point me to that article" and then checks it.
- Lead with the primary evidence you derived yourself (the `iasl` disassembly, the hashes,
  the ESRT table) and list vendor links as context **after** it.
- If you previously overstated something ("the EC isn't setting those bits"), correct it in
  one explicit line before continuing — do not quietly re-frame.
- **When the user says "wait, I don't get it" — re-explain the mechanism from *both ends*
  before adding any new evidence.** "It uses a signed protocol" is hand-waving; the version
  that landed was: the EC holds a public key in *its* firmware, the DLL holds the signing
  side, the two ship through different pipes (BIOS vs Windows Update), and an EC has no
  fallback mode — so a mismatch means silently dropped commands. Expect and answer the
  follow-up "wouldn't the other end just work with it?" explicitly, including the case where
  it would (versions paired) and how that pairing could have been broken here.

---

## 9. "What is PD firmware, and which version am I on?"

Two lookalikes get conflated in conversation; answer both explicitly.

- **`Pcd…` ≠ PD.** `Pcd` = *Platform Configuration Database*, a UEFI build-time token
  namespace. `PcdECFwVersion` / `PcdECPcbVersion` are tokens the BIOS uses to *record* the EC
  version (§5) — they are not versions themselves, and finding them proves nothing about the
  running EC.
- **PD = USB Power Delivery** controller firmware — the MCU negotiating USB-C charging and
  DisplayPort/Thunderbolt. It is a different chip from the EC.

What Windows will and will not tell you:

| Question | Answer |
|---|---|
| Is there a PD/UCSI subsystem? | yes — `ACPI\USBC000` (UCM-UCSI) and `PCI\VEN_1022&DEV_151C` USB4 host router, both `Status=OK` |
| What is the PD firmware version? | **not exposed** by any standard property |
| Which firmware components exist? | ESRT (§3) — but unnamed entries stay unnamed; never pick one and call it the EC/PD |
| EC + PD version numbers | ASUS tooling only (MyASUS → System Information). If MyASUS is absent, say so plainly |

Vendor readback surface — `root\wmi`, class **`AsusAtkWmi_WMNB`**:

```
VERS(Application_version, get_implemented_version, implemented_version_in_BIOS)
DSTS(Device_ID, device_status)             ← read-only status
DEVS(Control_status, Device_ID, result)    ← WRITES device state (can disable hardware)
SPEC, CBIF, MWGF, ANVI, SCDG, GLCD
```

- `VERS` / `DSTS` are the read-only candidates; **`DEVS` is a write** — a wrong `Device_ID`
  switches off hardware (Wi-Fi, camera, touchpad). Never call `DEVS` speculatively.
- Ask for approval even on the read-only methods: these are undocumented vendor methods, on
  a platform that is already misbehaving, and their semantics are unverified.
- Method names are undocumented by ASUS — treat any returned value as unverified unless an
  independent source (MyASUS, ESRT, a vendor file) corroborates it.

Practical ordering when the user wants the numbers: **MyASUS first** (authoritative EC + PD
pair, no risk), vendor-WMI readback second, and never infer a version from ESRT position.

---

## 10. Date the regression to a vendor package, then diff the two versions

"It broke at some point after an update" is not a case an engineer can act on. The winning
artifact is: *component X went from version A to version B at timestamp T, N seconds before
the first failure.* Both halves are obtainable on ASUS laptops without any download.

### 10.1 The vendor keeps its own version log

```
C:\ProgramData\ASUS\EC_Logs\EC_Update.txt      ← appended on every package install
```

GA403WR, verbatim:

```
2026-07-01 08:41:20  [EC_GetDLLVersion] Version: 2.0.0.1
2026-09-15 03:29:23  [EC_GetDLLVersion] Version: 2.0.0.1
2026-10-27 04:45:28  [EC_GetDLLVersion] Version: 2.0.0.4     ← package install
2026-10-28 00:58:40  [EC_GetDLLVersion] Version: 2.0.0.4     ← still new after "rollback"

first permanent wake failure:            2026-10-27 04:46:51.891   (83 s later)
```

Two things to say precisely: this is the **EC DLL** version, *not* the EC firmware version;
and the second 2.0.0.4 line is itself proof the INF rollback never reverted it (§0).

Harvest the rest of `C:\ProgramData\ASUS\` in the same pass — it is the vendor's own audit
trail and it answers "what did the package do, and when":

| Path | Answers |
|---|---|
| `EC_Logs\EC_Update.txt` | EC DLL version per install (above) |
| `…ASUS System Control Interface\InstallerLog\ASCIInstaller.log` | package install/uninstall steps |
| `…\log\setup_asci*.log`, `log\setupapi.dev.log` | INF staging, service registration |
| `…\log\CCTAPI_Log.txt`, `AsusServiceRecovery.log` | which ASUS component ran / restarted |
| `…\AsusSystemDiagnosis\<MODEL>-<serial>-<date>.txt` | the vendor's own diagnostic snapshot |

Sort by mtime — WSL sees NTFS mtimes in **UTC** (a 04:45 IST write shows as 23:15 previous
day), so offset before quoting a timestamp.

### 10.2 An upgrade leaves the old package staged → free A/B

The DriverStore keeps the previous package after an upgrade, so **both versions of the
same DLL are on disk, readable, no installer extraction and no download**:

```
…\FileRepository\asussci2.inf_amd64_<hashNEW>\AsusECDLL\AsusEC_X64.dll   v2.0.0.4  (active)
…\FileRepository\asussci2.inf_amd64_<hashOLD>\AsusECDLL\AsusEC_X64.dll   v2.0.0.1  (previous)
```

- Confirm each with `(Get-Item …).VersionInfo.FileVersion` and the package `DriverVer`.
- **A/B test**: `pnputil /add-driver "<old staged inf>" /install`, reboot, re-read the metric
  that defines the bug. Revert = reinstall the newer vendor package.
- This is the cheapest falsification available once a package is the live hypothesis — and
  because it is vendor-signed and already on disk, it needs no downloads (which is what
  stalled the same investigation earlier).

### 10.3 Binary diff — diff **both** strings and imports

```python
new_s = set(re.findall(rb'[\x20-\x7e]{5,}', open(new,'rb').read()))
old_s = set(re.findall(rb'[\x20-\x7e]{5,}', open(old,'rb').read()))
added, removed = new_s - old_s, old_s - new_s      # then read the printable ones
```

Plus a PE import-table diff (walk the import directory; no external libs needed).

`AsusEC_X64.dll` 2.0.0.1 → 2.0.0.4:

| Signal | 2.0.0.1 | 2.0.0.4 |
|---|---|---|
| `BCryptSignHash`, `BCryptVerifySignature`, `BCryptImportKeyPair` | – | **added** |
| `"Challenge response signature verified"` / **`"Challenge response signature invalid"`** | – | **added** |
| `CheckSignTask`, `"GenerateChallengeNonce failed: 0x%08X"` | – | **added** |
| `ConvertStringSecurityDescriptorToSecurityDescriptorW`, `InitOnceExecuteOnce` | – | added |
| `"(MAPMEM) HalTranslatephysicalAddress"`, `"(MAPMEM) ZwMapViewOfSection failed"` | **present** | **gone** |

Reading: 2.0.0.4 replaced direct physical-memory EC access with a **signed challenge–response
handshake**, and ships its own failure string. An EC firmware that predates that protocol ⇒
`"Challenge response signature invalid"` ⇒ command rejected ⇒ EC-side state (including any
wake-enable bits) never applied. That is the strongest available form of "what in the new
binary can cause this".

**But read §10.7 before building a case on this row.** The full error-string set shows the
challenge–response is enforced *host-side* (`WinVerifyTrust`) and that the material change is
the **transport** — physical-memory mapping → HID — not an EC-side protocol handshake. The
"EC firmware predates the protocol" sentence above was the first, wrong reading.

**Both halves of the diff matter, for a mechanical reason:** *added* capability appears in the
**import table**; *removed* capability often appears only in **strings**, because native APIs
(`ZwMapViewOfSection`, `HalTranslatePhysicalAddress`) are resolved via `GetProcAddress` and
never enter the import directory. Diff imports only and you conclude "nothing was removed".

### 10.4 Triage which of the package's binaries can even touch power/input

Read the INF first — it is the manifest, and it is plain text:

- `asussci2.inf` has **no `[.*AddReg]` section at all** ⇒ the package writes **no registry
  power policy**. That single fact kills a whole class of theory ("the update set ASPM/USB
  suspend/wake keys") without testing anything.
- It installs 7 services: `ATKWMIACPIIO` (`AsusWmiAcpi.sys`, kernel, `StartType=1`) plus
  `ASUSOptimization`, `ASUSSystemDiagnosis`, `ASUSSystemAnalysis`, `ASUSSoftwareManager`,
  `AsusAppService`, `ASUSSwitch` (all user-mode, `StartType=2` = auto), and ships
  `WinFlash.exe` + `NUCUpdateType2ProductNameCPP.dll` (the flasher).
- Then import-scan the user-mode services and keep only the ones importing power / SetupAPI /
  HID APIs. On GA403WR only `AsusOptimization.exe` qualified:

```
POWRPROF: SetSuspendState
power-setting api-set: PowerWriteACValueIndex, PowerWriteDCValueIndex,
                       PowerSetActiveScheme, PowerGetActiveScheme
CFGMGR32: CM_Reenumerate_DevNode_Ex      ← can force a device to re-enumerate
HID:      HidD_SetFeature                 ← feature reports to the ASUS input device
strings:  "SetFeature Auto lock keyboard", AutoLockKeyboard, TOUCHPADPTP,
          GetPrecisionTouchpad, GetSeamlessTouchpad, "Hibernate helper, supported=%d…"
```

An auto-start vendor service that can write power-plan values, force device re-enumeration,
and push HID feature reports to the keyboard/touchpad is the correct suspect list; every
binary without those imports is noise. Enumerate → filter → *then* theorise, instead of
reasoning from the service names.

### 10.5 The updater overwrites your A/B test — disable it *before* you start

`AsusLiveUpdate` (service **`ASUSSoftwareManager`**, shipping `AsusSoftwareManager.exe` +
`AsusLiveUpdate.dll` + `WinFlash.exe`) keeps pushing packages on its own schedule. Mid-session
here the active package silently moved **3.1.72.0 → 3.1.73.0** (`DriverVer 10/19/2026`,
`oem122.inf`), so every earlier "current version" reading was stale and each "rollback" had
already been superseded — and the user reasonably objected that they had never installed any
such thing.

```powershell
Set-Service ASUSSoftwareManager -StartupType Manual; Stop-Service ASUSSoftwareManager -Force
```

Evidence trail when you need to date it: `C:\Windows\INF\setupapi.dev.log` →
`Installing best driver (oem122.inf) on device 'ACPI\ASUS2018'`; the DriverStore folder mtime;
and `…\InstallerLog\ASCIInstaller.log` (`callerAppVersion = 3.1.73.0`).

### 10.5.1 Who actually installed it — WU ships a *Store app* that re-runs the vendor installer

Attribution matters, because the remedy differs. On GA403WR the 3.1.73.0 arrival was **not**
`AsusLiveUpdate`: **Windows Update installed the Store app `B9ECED6F.ASUSPCAssistant 4.0.80.0`**,
and that app's setup ran the SCI installer.

```powershell
Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-WindowsUpdateClient';StartTime=(Get-Date).AddHours(-3)} |
  ForEach-Object { $_.TimeCreated.ToString('HH:mm:ss') + ' Id=' + $_.Id + ' ' + ($_.Message -replace '\s+',' ') }
# 11:00:49 Id=43 Installation Started:    …9N7R5S6B0ZZH-B9ECED6F.ASUSPCAssistant
# 11:00:52 Id=19 Installation Successful: …ASUSPCAssistant
Get-AppxPackage *ASUSPCAssistant* | Select Name,Version,InstallLocation   # manifest mtime = install minute
```

Then `setupapi.dev.log`'s `flq:` copy lines name the **source path and the installer's own minute**:

```
flq: Copying 'C:\Windows\Temp\is-T4FB2.tmp\
      ASUSSystemControlInterfacev3_ASUS_Z_V3.1.73.0_18168\20261029110056\ASUSOptimization\…'
```

`is-XXXX.tmp` = Inno Setup temp dir; `20261029110056` = 2026-10-29 11:00:56. Full chain to
quote: **WU app install 10:59 → vendor installer 11:00:56 → `oem122.inf` bound 11:01:37** —
not "the updater did it".

Consequence: pin the environment before any A/B, or the test is void.

```powershell
Get-AppxPackage *ASUSPCAssistant* | Remove-AppxPackage
Set-Service ASUSSoftwareManager -StartupType Manual; Stop-Service ASUSSoftwareManager -Force
reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching" /v SearchOrderConfig /t REG_DWORD /d 0 /f
reg add "HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate" /v ExcludeWUDriversInQualityUpdate /t REG_DWORD /d 1 /f
```

Revert = delete those two values and re-enable the service. Say out loud that the machine is
being modified *while* it is being debugged — that is the answer to "why did the version change
again?" and it explains why earlier rollbacks appeared to do nothing.

### 10.5.2 Reading the updater's own shortlist (why it shows "keyboard firmware")

`…\AsusSoftwareManager\AsusLiveUpdate\Filter_Updateitems.log` dumps every candidate plus the
filter verdicts; `alulist.txt` is what survived. GA403WR:

```
=== Original Items [7] ===
[1] V1.0.0            Keyboard Hotfix Tool              ← kept
[2] 309               BIOS GA403WR                      ← removed: current 312 is newer
[4] V32.0.15.7297     NVIDIA Graphic Driver             ← removed (no assistant)
[6] V011.82.00.007    Keyboard Firmware Update Tool     ← kept
…filter → Count=(2)
```

Check two things before treating a listed item as relevant:

- **Path = fleet bucket**, not model: `…/LiveUpdate/AutoUpload/**2024**/L_NkeyHotfix_2024_9.exe`
  is generic 2024-lineup content.
- **Version direction**: compare against the installed component
  (`HID\VID_0B05&PID_19B6&COL03` → `11.82.0.11`). The offered `011.82.00.007` is *older*, so
  installing it gains nothing — and a keyboard-controller firmware cannot explain a
  touchpad/USB-mouse wake failure either.

So "MyASUS shows keyboard firmware updates" is an artifact of redundancy filtering, not a
finding. Report what was removed and why, and refuse to install it mid-experiment.

Two related facts worth saying out loud:

- **"I uninstalled all the ASUS bloatware" does not remove any of this.** The seven services
  live inside the *driver package*, not in MyASUS/Armoury; installing the package re-creates
  them and flips their start types back to Automatic (observed: six services disabled → auto
  at 04:45:23, back to disabled at 04:47). `ASUSSoftwareManager` specifically is the updater
  and nothing on the hardware side depends on it — it is safe to disable.
- Re-read active `DriverVersion` **and** `InfPath` immediately before each test, not once at
  the top of the session.

### 10.6 Downgrade ladder (old package already staged)

```powershell
pnputil /enum-drivers | Select-String -Context 0,6 'asussci2'   # map oemNN → DriverVer
pnputil /delete-driver oem122.inf /uninstall /force             # delete the NEWER one(s) first…
pnputil /delete-driver oem76.inf  /uninstall /force             # …all of them, or the old INF loses
pnputil /add-driver "…\asussci2.inf_amd64_<hashOLD>\asussci2.inf" /install
```

Verify four things **before** rebooting: active `DriverVersion`, active `InfPath`, the staged
DLL's `VersionInfo.FileVersion`, and that the ASUS service `PathName`s now point into the *old*
package folder. Then reboot → one standby cycle → re-read the `507` exit reason. Revert =
reinstall the newer vendor installer.

**Version → payload is not monotonic.** On GA403WR `3.1.70.0` ships **no** `AsusECDLL` at all,
so the working `2.0.0.1` DLL came from `3.1.68.0`. Check each staged package for the DLL
instead of assuming the nearest version is "the old one"; expect cosmetic breakage (lighting,
OSD, hotkeys) when running a package older than the BIOS, and say so before the test.

### 10.7 Correction — what the "signed protocol" actually is

The 2.0.0.4 strings refine §10.3, and the refinement matters because the first reading was
wrong. `Ext3rdCmd` is the DLL's own external-EC-command **transport**, not "third-party apps",
and the error ladder names the real failure points:

```
[Ext3rdCmd][HID] ERROR : Open HID Device Fail
[Ext3rdCmd][HID] ReportID=0x%02X: setFeature Fail / getFeature Fail
[Ext3rdCmd][IOCTL] EC_DRV_COMM_FAILED | EC_DLL_NOT_AUTHENTICATED
                   EC_DRV_CHALLENGE_FAILED | EC_DRV_CHALLENGE_SIGN_FAILED
                   EC_DRV_RESPONSE_REJECTED | EC_DRV_VERSION_INCORRECT
```

- The challenge–response is enforced **inside the DLL** and calls `WinVerifyTrust`
  (`WinTrustData`, `dwSignerInfo`, `WVTPolicyGUID`) — Authenticode, host side. So "the EC
  firmware doesn't speak the new protocol" is **not** supported by these strings; the gate is
  in Windows.
- What did change materially is the **transport**: 2.0.0.1 pokes the EC via physical-memory
  mapping (`(MAPMEM) HalTranslatephysicalAddress`, `ZwMapViewOfSection`); 2.0.0.4 talks over
  the ASUS **HID** interface (`Open HID Device Fail`, `HidD_SetFeature/GetFeature`) — the same
  `VID_0B05&PID_19B6&Col03` collection that throws `WUDFRd 0xC0000365` (§4). A broken HID
  channel breaks *all* EC commands, with no fallback path.
- **There is no runtime toggle to disable it.** Grepped for
  `DisableSign|SignEnable|SkipVerify|Bypass|.ini|.json`: zero hits. `RegLegacy` looks like a
  switch but sits beside `regStr / regVer / RegArch / nProcessMachine / dwSignerInfo /
  WinTrustData` — it is a WinTrust struct field, not a setting.
- Patching the DLL to skip the check is technically possible (user-mode, Authenticode not
  enforced on DLL load) but: it invalidates the signature the DLL itself verifies, it is real
  RE work on 3 MB of stripped C++, and it is **pointless** if the fault is
  `Open HID Device Fail` / `EC_DRV_COMM_FAILED`. The supported way to run without the new
  layer is the **older DLL** (§10.2) — say that instead of proposing a patch.

---

## 11. Reading the ACPI tables Windows itself sees

Firmware claims ("the new BIOS changed the lid/panel tables") are only checkable against the
tables the OS actually consumed. All of them are in the registry, readable without elevation.

### 11.1 The dump — and the key-naming trap

```
HKLM\HARDWARE\ACPI\
    DSDT  FADT  FACS  RSDT
    SSDT                     ← only the FIRST SSDT
    SSD1 SSD2 SSD3 … SSDJ    ← the other NINETEEN tables
```

A dump that walks only `SSDT` returns **1 of 20** tables and silently misses the vendor/AMD
tables where the PEP and GPU interfaces live. On GA403WR: `SSDT` + `SSD1`–`SSDJ` = 20 tables.
Repeat the walk for every signature, then decompile:

```powershell
foreach ($sig in @('DSDT','FADT','FACS','RSDT','SSDT') + 1..9 + @(65..74)) { … }
# 1..9  → SSD1..SSD9 ; 65..74 ('A'..'J') → SSDA..SSDJ
```

Each leaf key nests `OEMID\TABLEID\<0,1,2…>` with `REG_BINARY` chunks — concatenate in
**numeric** value-name order, not string order (`10` sorts before `2` lexically).

### 11.2 What the lid actually is

```
Device (LID0) { _HID = PNP0C0D
    Method (_LID) {  If (EC0.ECOK) { Acquire(EC0.MUT0); L = EC0.LIDS; Release
                                     Return (L ? 0 : 1) }   // 0 = closed
                     Else Return (One) } }                  // EC dead → "open"
```

Two consequences worth stating before any theory: `_LID` returns **1 (open) on EC failure**, so
the lid path fails safe and is a poor suspect; and the state is a single EC register bit, which
cross-checks cleanly against a live lid-switch power-setting event.

### 11.3 What the kernel really reads from the FADT

At boot the power manager loads `FACP`, requires `table[0x08] (revision) >= 3`, then reads
`table[0x2D] = Preferred_PM_Profile` into a global. Verified GA403WR: **revision 6, profile 2
(Mobile)** — i.e. textbook laptop, no anomaly to explain.

### 11.4 Dead references in vendor SSDTs

The AMD VGA SSDT calls `\_SB.LID._LID` behind `CondRefOf`, but the DSDT names the device
**`LID0`** — `\_SB.LID` never exists, so every one of those branches is dead. When a vendor
table looks like it consults the lid, check that the path resolves before building a theory on
it; and remember that "no clamshell concept anywhere in ACPI" is itself a useful result — it
moves the suspect to the PEP/EC, not the tables.

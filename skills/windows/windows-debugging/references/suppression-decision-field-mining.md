# Recovering a power/suppression decision from binaries + live stores

Techniques proven while chasing "input never wakes the panel after display-off" on an
ASUS ROG GA403WR (Win11 26H2). Use when a kernel decision has no documented input list.

## A. Mine the telemetry metadata for the decision's field names

Kernels embed TraceLogging field tables as plain strings. Searching for the event name
returns the *complete* input list, in order, right after it:

```python
raw=open(r'C:\Windows\System32\ntoskrnl.exe','rb').read()
i=raw.find(b'InputSuppressionAction')
print(raw[i-200:i+600])
```

Recovered for `InputSuppressionAction`:

```
isLidStateIgnored, isLidClosed, isPowerStateDc, isDisplayOff,
isNoExternalMonitorPresent, isInputSuppressionOptedIn,
inputSuppressionFinalAction, CsSessionId, lidPolicyAllowsAcSuppression
```

Value: gives the exact AND/OR inputs without decompiling the gate. Field names also act
as search keys for the variable that holds each one (see Chapter 10 WNF lookup).

Pitfall: these blobs sit in `.text` region data, so `lea` xref searches find nothing —
read the bytes directly, don't grep the disassembly.

## B. Prove a feature is ABSENT, not merely disabled

```csharp
[DllImport("ntdll.dll")] static extern int RtlQueryFeatureConfiguration(
    uint featureId, uint type /*1=Runtime*/, ref ulong stamp, out CFG cfg);
// CFG = { uint FeatureId; uint CompactState; uint VariantPayload; }
// EnabledState = (CompactState & 0x30) >> 4   (0 default,1 disabled,2 enabled)
// Priority     =  CompactState & 0xF
```

- `0xC0000225` (STATUS_NOT_FOUND) from **both** `RtlQueryFeatureConfiguration` and
  `RtlQueryInternalFeatureConfiguration` ⇒ the feature does not exist in this build.
  Writing a registry override for it is a no-op — do not propose that test.
- Bulk dump: `RtlQueryAllFeatureConfigurations(1, IntPtr.Zero, IntPtr.Zero, out count)`
  then again with an `count * 12` buffer. 5028 entries on 26300.9974; 3900 enabled.
- Priority 1 is `EKB` in `RTL_FEATURE_CONFIGURATION_PRIORITY`, but on this machine it held
  only 14 `KeyTest`/`E2EProxy1xx` scaffolding entries — do not assume EKB switches are
  isolated there.

## C. Name any registry feature override

Registry overrides are keyed by a *transformed* ID, not the catalog ID:

```
key = rol1( bswap( id ^ 0x74161A4E ) ^ 0x8FB23D4F ) ^ 0x833EA8FF      (32-bit)
```

IDA/`Feature_*` names come from on-disk catalogs (no symbols needed):

```
C:\Windows\System32\featurestaging-ext-101.dll  (-102, -103, ...)
  embed JSON blobs:  {"43507710":"Feature_AggressiveInputSuppression", ...}
  ~9.7k name/ID pairs; regex r'\{"\d+":"Feature_[^"]*"(?:,"\d+":"Feature_[^"]*")*\}'
```

Validated: 1615 of 4938 overrides decoded to real names, and the IDs matched a public
24H2 feature-ID gist exactly. ViVeTool cannot help here — it ships a 2023 `.pfs`
dictionary and computes nothing.

## D. Date a driver-package change (DriverStore forensics)

`C:\Windows\System32\DriverStore\FileRepository\<inf>_amd64_<hash>` — **folder
CreationTime is the install time**, and sibling folders hold older versions:

```
asussci2.inf_amd64_40d9f1ecf566b220  created 2026-09-15 03:29  AsusEC_X64.dll v2.0.0.1
asussci2.inf_amd64_197d319fab43e0fe  created 2026-10-27 04:45  AsusEC_X64.dll v2.0.0.4
```

Cross-check against the onset timestamp of the symptom (event log) to find "what changed
that day". Windows binaries may show *no* file writes in that window — package stores and
vendor components are where the real diffs hide. Also check
`C:\ProgramData\ASUS\EC_Logs\EC_Update.txt` (EC DLL version at each service start) and
`C:\ProgramData\ASUS\ASUS System Control Interface\log\*.etl.zip`.

## E. Findings worth remembering (26H2 era)

- Suppression state is published as `WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX`
  (`41C6013D A3BD3075`); 0 = normal, 1 = suppressed (input dropped), 2 = policy-disabled
  (input passes, display request still blocked). `EnableInputSuppression=0` only reaches 2.
- Consumers: `hidclass.sys` (`ExSubscribeWnfStateChange`) and win32k.
- Producer path: display-off → `AmdMicroPEP.sys` power-setting callback
  (`GUID_CONSOLE_DISPLAY_STATE`=0) → PEP platform-state notify → nt writes the "clamshell"
  byte (`[nt+0xe0b564]`, compiled default **1** = lid open) → `PopEvaluateInputSuppressionRequired`.
- Gate: suppression needs lid-closed AND display-off AND no-external-monitor AND opted-in
  AND (DC OR `lidPolicyAllowsAcSuppression`) AND `[nt+0xe67b00]==0`.
- MS spec (Modern Standby wake sources): user input **must** wake the display unless the
  lid is closed and suppression is engaged ⇒ lid-open suppression is a spec violation.

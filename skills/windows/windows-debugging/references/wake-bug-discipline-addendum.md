# Wake-bug discipline — corrections earned the hard way

Applies to long power/standby investigations (see Chapter 10 and
`suppression-decision-field-mining.md`). These are user-facing rules, not technical ones.

## 1. Never substitute workarounds for the root cause when asked to dig

Sequence that works: **measure → name → falsify → then offer fixes.**
If the user says "stop suggesting dumb solutions", "we're going in circles", "DIG IN",
stop producing option tables. Build an instrument (probe/trace) and produce a datum.
A measured value beats five plausible hypotheses.

Corollary: an "option A/B/C" list is only appropriate *after* the mechanism is identified,
and each option needs its measured or documented basis.

## 2. When the user says they don't understand, restart in plain language

Triggers: "Sorry I did not understand any of it", "what is that", "I don't get it".

Do this:
- Drop every symbol, address and flag name for that message.
- Restate the *user-visible* story as a numbered sequence (1..5) of cause → effect.
- Name the one setting that matters and what it does in plain words.
- End with the test and its two possible outcomes in one line each.

Do NOT answer with a denser version of the same explanation, and do not re-list findings.

## 3. Every system change: announce the exact command, then prove the revert

- Before changing anything: state the exact command and its undo in the same message.
- After a failed experiment: revert immediately, unprompted.
- If asked "what change did you do? wtf", answer with a **verified current-state dump**
  (paste the live values: registry DWORDs, service state, power-plan indices), plus an
  explicit inventory of files created and files never touched. Never answer with prose
  reassurance.

## 4. Boot-read values cannot be tested live

`EnableInputSuppression`, `IgnoreLidStateForInputSuppression`, `EnablePowerButtonSuppression`
and (observed) the AC lid policy are copied into kernel globals during the boot init
(`nt+0xc49a20` block). Changing them with `powercfg`/registry **and testing without a
reboot produces an inconclusive result**, not a falsification.

- Either reboot before testing, or label the run "inconclusive — boot-read" *before* the
  user spends minutes on it.
- Telling the user "test failed" without that caveat reads as a wrong answer and costs trust.

## 5. Treat the user's memory as evidence

"The display went off but it never slept, and input always woke it" is a *constraint on the
model*, not noise. Two hypotheses died from ignoring it (external-monitor veto on an HDMI
port; suppression being DC-only). Ask what the machine did *before*, and reconcile.

## 6. Working-file placement (user rule)

Never create working dirs under the drive root — no `C:\Temp`, no `C:\Tools`.
Use `C:\Users\<user>\tools\...` for Windows binaries/probes and
`C:\Users\<user>\AppData\Local\Temp\...` or WSL `~/tmp` for logs and disassembly dumps.
If something was already created at the root, move it and delete the root dir in the same
pass, then report the mapping.

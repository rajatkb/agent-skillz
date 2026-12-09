<#
  acpi_table_dump.ps1 — dump every cached ACPI table (DSDT, FADT, RSDT, SSDT, SSD1..SSDR)
  from the registry to individual .bin files, so they can be string-searched for wake
  declarations (_PRW / GPRW / _DSW) without a kernel debugger.

  Why the registry: Windows caches every table under
      HKLM\HARDWARE\ACPI\<SIG>\<OEMID>\<OEMTABLEID>\<REVISION>
  with the table bytes split into values named by 8-hex-digit offset (00000000, 00000040, ...).
  Concatenating those values in sorted-name order rebuilds the table. A filter anchored on
  '^SSDT$' misses most tables (AMD exposes SSD1..SSDR) — this walks every top-level key.

  Usage (elevated is safest; HKLM\HARDWARE is normally readable):
      powershell -NoProfile -ExecutionPolicy Bypass -File acpi_table_dump.ps1
      powershell ... -File acpi_table_dump.ps1 -OutDir C:\Users\me\AppData\Local\Temp\acpi

  Then, in Python (tables often embed their own ASL source as ASCII comments):
      import os, re
      for f in os.listdir(outdir):
          b = open(os.path.join(outdir, f), 'rb').read()
          for s in re.findall(rb'[\x20-\x7e]{10,}', b):
              if re.search(rb'_PRW|GPRW|_DSW', s): print(f, s.decode('latin1'))
  GPRW(<bit>, <state>): first arg is the GPE bit number, second the wake capability state.
#>
param([string]$OutDir = "$env:TEMP\acpi")

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Get-ChildItem $OutDir -File -ErrorAction SilentlyContinue | Remove-Item -Force

$root = 'HKLM:\HARDWARE\ACPI'
$rows = @()

foreach ($top in (Get-ChildItem $root -ErrorAction SilentlyContinue)) {
    foreach ($k in (Get-ChildItem $top.PSPath -Recurse -ErrorAction SilentlyContinue)) {
        $item  = Get-Item $k.PSPath -ErrorAction SilentlyContinue
        if (-not $item) { continue }
        $names = @($item.Property | Where-Object { $_ -match '^[0-9A-Fa-f]{8}$' })
        if ($names.Count -eq 0) { continue }

        $ms = New-Object System.IO.MemoryStream
        foreach ($n in ($names | Sort-Object)) {
            $b = $item.GetValue($n)
            if ($b -is [byte[]]) { $ms.Write($b, 0, $b.Length) }
        }
        $bytes = $ms.ToArray(); $ms.Dispose()

        $rel   = $k.PSPath -replace '.*HARDWARE\\ACPI\\', ''
        $fname = (($rel -replace '\\', '_') -replace '[^\w\.\-]', '_') + '.bin'
        [System.IO.File]::WriteAllBytes((Join-Path $OutDir $fname), $bytes)

        $sig = [System.Text.Encoding]::ASCII.GetString($bytes[0..3])
        $rows += [pscustomobject]@{ Signature = $sig; Table = $rel; Bytes = $bytes.Length; Chunks = $names.Count; File = $fname }
    }
}

$rows | Sort-Object Signature, Table | Format-Table -Auto
"`n$($rows.Count) tables -> $OutDir"
"Next: string-search the .bin files for _PRW / GPRW / _DSW (see header comment)."

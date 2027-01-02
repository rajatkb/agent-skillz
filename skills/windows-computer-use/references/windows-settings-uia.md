# Driving the Windows Settings app (UWP) and Control Panel dialogs via winappcli UIA

Worked Dec 2026 on Win11 26H2 (build 26300.10253) from WSL. Use the WSL-interop winapp path:
`/mnt/c/Users/<user>/AppData/Local/Microsoft/WindowsApps/winapp.exe` (aliased `WA` below).

## Launching / navigating
- Cold launch to a page: `/mnt/c/Windows/System32/cmd.exe /c start "" "ms-settings:ai-components"`
  (the cmd UNC-cwd warning is benign). Works reliably when Settings is NOT running.
- When Settings is already running, the `ms-settings:` URI often just activates the window at
  Home. Navigate with the in-app search box instead:
  ```bash
  WA=/mnt/c/Users/<user>/AppData/Local/Microsoft/WindowsApps/winapp.exe
  W=$( $WA ui list-windows 2>&1 | grep -oE 'HWND [0-9]+: "Settings"' | head -1 | grep -oE '[0-9]+' )
  $WA ui set-value CommandSearchTextBox "AI components" -w $W
  powershell.exe -Command "\$ws=New-Object -ComObject WScript.Shell; \$ws.AppActivate('Settings')|Out-Null; Start-Sleep 0.4; \$ws.SendKeys('{ENTER}')"
  sleep 2.5
  $WA ui inspect -w $W --depth 16 2>&1 | grep -iE "ListItem|Button \"AI"
  $WA ui invoke <result-ListItem-slug> -w $W
  ```
  (The one-liner PowerShell is only to send Enter after AppActivate — approved in this setup.)

## Window handles / empty UIA tree
- Settings can expose two HWNDs: an `ApplicationFrameWindow` ("Settings", child `win-settings-*`)
  and a `Windows.UI.Core.CoreWindow` ("Settings", child `pn-*`). Pick the one that actually has
  children; re-discover the HWND after each relaunch (handles change).
- If `inspect` returns only the top window ("Found 1 elements") at depth 14-16 even though the
  window is visible, the UIA tree has gone stale after many navigations. Kill and reopen:
  ```bash
  /mnt/c/Windows/System32/taskkill.exe /IM SystemSettings.exe /F
  /mnt/c/Windows/System32/cmd.exe /c start "" "ms-settings:<page>"
  ```
  A cold launch exposes the full tree again and the URI lands on the requested page.

## Reading state
- ToggleSwitch / CheckBox / TreeItem state appears inline: `[on]` / `[off]`
  (e.g. `SystemSettings_C2D_MainToggle_ToggleSwitch Button "Click to Do" [on]`,
  `tri-enablewindowpre-9c9f TreeItem "Enable window preloading for faster launch times" [on]`).
- RadioButton selection: `winapp ui get-property <slug> -w <W>` prints `IsSelected: True|False`
  (also `IsEnabled`, `BoundingRectangle`, etc.).
- ToggleSwitch state the same way: `get-property <ToggleSwitch slug> -w <W>` prints
  `ToggleState: On|Off` — prefer this over parsing the inline `[on]/[off]` tag, which wraps
  onto a second line and gets cut when piped through `grep -A2`.
- ComboBox current value: the collapsed combo contains a `ContentPresenter ListItem "<value>"`
  (e.g. `SystemSettings_DesktopTaskbar_TaskbarSize_ComboBox` → `ContentPresenter ListItem "Small"`).
- Invoke a toggle: `winapp ui invoke <ToggleSwitch slug> -w <W>` — print says
  "Invoked ... via TogglePattern"; then verify both the `[off]` state and the registry side effect
  (e.g. Click to Do toggle writes `HKCU\Software\Microsoft\Windows\Shell\ClickToDo\DisableClickToDo`;
  Start hide-name toggle writes `HKCU\Software\Microsoft\Windows\CurrentVersion\Start\HideUserInformation`).
- Settings list items: `winapp ui search "<text>"` returns `ListItem`/`Button` lines with the
  `^ invoke via: <slug>` hint. Use that slug with `invoke` to open the page.

## Pages / URIs used
- `ms-settings:ai-components` — System → AI components. Header "N AI components found"; item
  classes like `Windows.Workload.ContentExtraction.STX.amd64_ListItem`; detail page shows
  Publisher / Version / Size / Data / Total usage; `Show more settings` tooltip only (no uninstall).
  Entries can duplicate (STX + Stx package identities) — see windows-debloating reference.
- `ms-settings:search-permissions` — Privacy & security → Search permissions: "Indexing status"
  label, "Show suggested search results" group (Web Searches / Microsoft Store toggles), Classic /
  Enhanced RadioButtons, Advanced indexing options.
- `ms-settings:clicktodo` — Click to Do settings page; main toggle
  `SystemSettings_C2D_MainToggle_ToggleSwitch`.
- `ms-settings:taskbar` — Taskbar: `Taskbar position` LocationGridView (`itm-bottom-*` …),
  `Taskbar size` ComboBox (`SystemSettings_DesktopTaskbar_TaskbarSize_ComboBox`, option Small),
  `SystemSettings_Taskbar_Autohide_CheckBox`, "Share any window from my taskbar" checkbox,
  `SystemSettings_DesktopTaskbar_IconSizePreference_ComboBox` (forced `Always` + disabled when
  taskbar size is Small). Registry: `HKCU\…\Explorer\Advanced\TaskbarSize`,
  `TaskbarAnimations`, `IconSizePreference`.
- `ms-settings:personalization-start` — Start: `SystemSettings_Start_LayoutOptions_Pinned/Recent/All_ToggleSwitch`,
  `SystemSettings_Start_StartMenuSize_ComboBox` (Small/…; `HKCU\…\Start\StartMenuSize`),
  `SystemSettings_Start_HideUserInformation_ToggleSwitch` →
  `HKCU\…\Start\HideUserInformation`.
- Screen Tint — no direct URI used: Settings search box query "screen tint" → result
  `itm-screentint-*` → page has `SystemSettings_Accessibility_ScreenTint_IsEnabled_ToggleSwitch`
  (`get-property` → `ToggleState: Off`), a `TintType_ScreenTintColorGrid` list and an
  `Intensity_Slider` ("Strength", default 50). Enabling it disables Color Filters.
- `ms-settings:system` — System page.

## Control Panel dialogs
- File Explorer Options: `/mnt/c/Windows/System32/cmd.exe /c "control.exe folders"` → window
  "File Explorer Options" (dialog HWND, discover via `winapp ui list-windows | grep -i Options`).
  Invoke the `tab-view-*` TabItem (SelectionItemPattern) then `inspect` to read TreeItems such as
  `tri-enablewindowpre-*` `[on]`/`[off]`, `tri-usecheckboxesto-*`, etc.

## Pitfalls
- Do not assume a `ms-settings:` URI navigated — re-inspect the breadcrumb after launch; if it
  shows "Home", use the search-box route.
- Shell-win app windows disappear from `list-windows` if closed; re-list before each step.
- `inspect --depth 12` can miss list items; use depth 16-20 for Settings pages.

# Apoena — Test Plan

## Automated Smoke Tests (Headless)

Core logic modules (`Config.psm1`, `ScheduleRules.psm1`, and `Persistence.psm1`) have no WinForms or Win32 dependencies and can be verified headlessly using PowerShell 5.1+ in an isolated temporary directory:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\tests\Test-CoreModules.ps1
```

Real log files (`src/apoena-log.csv` and `src/apoena-krs-log.csv`) are never modified by the smoke test script.

---

## Manual GUI & OS Regression Checklist

Use this checklist to verify WinForms dialogs, Win32 idle/lock behavior, and system tray integration. For faster iteration, set `FocusSessionMinutes = 0.1` in `src/config.psd1` (6-second focus sessions) and restore it when finished.

### 1. Startup & Single Instance

- [ ] **Fresh start (no prior logs):** Delete or move `src/apoena-log.csv` and `src/apoena-krs-log.csv`, then launch `start-apoena.cmd`. **Daily Key Results Planning** opens automatically.
- [ ] **Startup KR validation:** Clicking **Close / Start Day** with 0 Key Results shows *"You must define at least one Key Result to start your day."* and keeps the planning window open.
- [ ] **Aborting startup:** Clicking the `X` close button with 0 Key Results prompts to exit; **No** keeps the window open, **Yes** exits cleanly, disposes the tray icon, and logs `System` / `Exit`.
- [ ] **First focus session prompt:** After defining at least one KR and clicking **Close / Start Day**, **Start Your First Focus Session** appears, followed by *"Welcome to Apoena! Have a great day at work..."* showing the configured duration.
- [ ] **Single-instance guard:** Launching `start-apoena.cmd` while Apoena is already running shows *"Apoena is already running in the system tray."* without creating a second tray icon.
- [ ] **Same-day restart:** Exiting (`tray -> Exit`) and relaunching on the same day opens **Welcome Back** (*"Apoena was already running today. What happened since it closed?"*), logs `System` / `Resumed`, and continues `SessionIndex` and `DaySequence`.
- [ ] **New-day start:** With `src/apoena-log.csv` containing a previous day's last row, launching Apoena shows the standard welcome dialog, continues `SessionIndex`, and resets `DaySequence` to `1`.

### 2. Daily Key Results & Dual KR IDs

- [ ] **Add KR on startup:** Selecting a category, entering a description, and clicking **Add** displays `[KR-1] (<Category>) <Description>` and writes `KR-1` with `GlobalID = 1` to `src/apoena-krs-log.csv`.
- [ ] **Manage via tray:** Right-clicking the tray icon and selecting **Manage Key Results...** allows adding new KRs mid-day (`KR-2`, `GlobalID = 2`).
- [ ] **Activate unfinished KR from a prior day:** KRs from earlier days with `Status = Active` appear under **Activate Unfinished Key Result** as `[Global ID: N] (<Category>) <Description>`. Clicking **Activate** assigns a new daily `KR-N` ID while preserving the original `GlobalID`.
- [ ] **Quick-add during focus session:** Clicking `[+]` next to the KR dropdown in **Focus Session Complete!** opens **Add Key Result**, saves the new KR, and selects it automatically.
- [ ] **Mark KR completed:** Checking **Mark Key Result as completed** writes a `Status = Done` row for that `GlobalID` in `src/apoena-krs-log.csv` and removes it from active KR lists.

### 3. Focus Session, Keyboard Navigation & Distraction Tracking

- [ ] **Action button validation:** In **Focus Session Complete!**, **Eye Rest (20s)**, **Quick Break**, and **Pause / Away** remain disabled until a KR (or **Unplanned / Distracted**), **What did you accomplish?**, and **What do you plan to do next?** (or **Continue previous task**) are provided.
- [ ] **Keyboard navigation (`AcceptButton` & `Enter`):**
  - Pressing `Enter` in **Start Your First Focus Session** submits **Start Focus** once a plan is entered.
  - Pressing `Enter` in **What did you accomplish?** moves focus to the next control.
  - Pressing `Enter` in **Plan to focus on next Key Result** moves focus to **What do you plan to do next?**.
  - Pressing `Enter` in **What do you plan to do next?** moves focus to **Quick Break** (or **Eye Rest (20s)**).
  - Pressing `Enter` in **Welcome Back** / **Quick Break Over - Welcome Back!** submits **Log and Resume**.
- [ ] **Distraction tracking:** Selecting `[None] Unplanned / Distraction` (on startup or next KR) or checking **Unplanned / Distracted** logs `IsDistraction = True` in `src/apoena-log.csv` and updates the tray tooltip to `Focus: Unplanned / Distraction`.

### 4. Eye Rest, Quick Break & Idle Detection

- [ ] **20-20-20 Eye Rest:** Clicking **Eye Rest (20s)** waits 20 seconds without input, then shows **Break Over** and logs `Eye Rest` / `Complete`. Moving the mouse or pressing a key mid-rest prompts to restart or switch to a physical break.
- [ ] **Quick Break & Return form:** Clicking **Quick Break** opens **Quick Break Type**, enforces `QuickBreakMinMinutes` (with **Lock Now** available), and shows **Quick Break Over - Welcome Back!** with a **Log and Resume** button (no double space or underlined mnemonic character).
- [ ] **Idle detection:** Leaving the system idle past `IdleThresholdMinutes` logs `Focus Session` / `Partial (Idle Detected)`, pauses monitoring until OK, and opens **Welcome Back!** to record an `Away` reason.

### 5. Tray & Exit

- [ ] **Live tooltip:** Hovering over the tray icon displays the remaining focus time and active KR description (truncated cleanly at the WinForms 63-character limit).
- [ ] **Manual pause:** Tray → **Pause / Log Break** logs `Focus Session` / `Partial (Manual Pause)`, enforces `PauseMinMinutes`, and prompts for a return reason.
- [ ] **Clean exit & End of Day:** Selecting `End of Day` on any return form or **Exit** on the tray menu logs `System` / `Exit`, removes the tray icon, and releases `Global\ApoenaMutex` so Apoena can be relaunched immediately.

### 6. CSV Integrity

- [ ] **15-column schema:** Every row in `src/apoena-log.csv` has 15 columns matching the header: `Timestamp,TimezoneOffset,EventCategory,EventDetail,SessionIndex,DaySequence,DurationSeconds,Accomplished,Planned,Notes,LoggingDurationSecs,ScheduleContext,KeyResultID,IsDistraction,GlobalID`.
- [ ] **RFC 4180 quoting & locale-safe decimals:** Commas and double quotes in free-text fields (`Accomplished`, `Planned`, `Notes`) are wrapped in `"..."` with doubled internal quotes (`""`), and `DurationSeconds` / `LoggingDurationSecs` always use `.` as the decimal separator.

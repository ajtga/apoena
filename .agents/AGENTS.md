# Apoena — Project Rules & Conventions

## Project Overview

Apoena is a modular Windows Forms productivity tool written in PowerShell.
It logs focus sessions to a local CSV, enforces focus via Daily Key Results,
suggests periodic wellness breaks (including 20-20-20 eye rests), and runs
silently in the system tray.

## Runtime & Dependencies

| Item | Version / Detail |
|---|---|
| PowerShell | 5.1+ (`#Requires -Version 5.1` enforced) |
| .NET Assemblies | `System.Windows.Forms`, `System.Drawing` (no NuGet packages) |
| P/Invoke | `user32.dll` (`GetLastInputInfo`, `LockWorkStation`, `FlashWindowEx`) |
| OS | Windows 10 or later |
| External dependencies | None — the project is fully self-contained |

## Project Structure

| Path | Purpose |
|---|---|
| `src/apoena.ps1` | Thin entry point, mutex guard, startup sequence, and main loop |
| `src/modules/Win32.psm1` | P/Invoke definitions and Win32 API wrappers |
| `src/modules/Config.psm1` | Config loading (`Get-ApoenaConfig`) and `$AppState` factory (`New-AppState`) |
| `src/modules/ScheduleRules.psm1` | Pure time-based schedule and threshold predicates (no UI/Win32 dependencies) |
| `src/modules/Persistence.psm1` | CSV log I/O, crash recovery, and Key Result CRUD (no UI/Win32 dependencies) |
| `src/modules/Forms.psm1` | WinForms dialogs, break enforcement, and end-of-day handling |
| `src/modules/Tray.psm1` | System tray `NotifyIcon` lifecycle and context menu |
| `src/config.psd1` | User config (gitignored); overrides defaults |
| `src/config.example.psd1` | Checked-in config template |
| `src/apoena-log.csv` | Runtime session log output (gitignored) |
| `src/apoena-krs-log.csv` | Runtime Key Result log output (gitignored) |
| `start-apoena.cmd` | Silent launcher (no visible console) |
| `TESTING.md` | Manual test plan |

## CSV Logging Rules

- **Format:** RFC 4180-compliant CSV.
- **Escaping:** All free-text fields (Accomplished, Planned, Notes, and any
  future text column) MUST be wrapped in double quotes. Internal double quotes
  are escaped by doubling them (`""`) as per RFC 4180. The `ConvertTo-CsvSafe`
  function is the single owner of this logic — callers must NOT add manual
  quoting.
- **Numeric formatting:** All numeric values written to CSV MUST use
  `[System.Globalization.CultureInfo]::InvariantCulture` for string conversion
  to guarantee a dot (`.`) decimal separator regardless of the system locale.
- **Encoding:** UTF-8.
- **Schema changes:** New columns must be appended at the end. Existing column
  order must never change, to preserve backward compatibility with user data.

## GUI / WinForms Rules

- **Ampersand (`&`) in labels:** WinForms interprets `&` as a mnemonic prefix
  (keyboard shortcut underline). Never use a bare `&` in button or label text
  to represent the word "and" — spell it out or use `&&` to display a literal
  ampersand.
- **TopMost:** All popup forms must set `TopMost = $true` to ensure they
  appear above full-screen applications.

## Concurrency

- **Single instance:** Only one Apoena process may run at a time. This is
  enforced via a named Mutex (`Global\ApoenaMutex`). The mutex must
  remain held for the entire lifetime of the process.
- **Log writer:** Only the single running instance writes to `apoena-log.csv`.
  No file-locking mechanism is used beyond the single-instance guarantee.

## Code Style

- PowerShell 5.1 compatible syntax only (no `??=`, no ternary `? :`).
- Prefer `[DateTime]::Now` over `Get-Date` inside hot loops for performance.
- Implementation lives in `src/modules/*.psm1`; public functions must be explicitly exported via `Export-ModuleMember`.
- Runtime state is centralized in the `$AppState` hashtable (`New-AppState`). Avoid `$global:` variables except where PowerShell 5.1 event-handler closures or mutex lifetime require them (explicitly prefix with `$global:` if used).

## Terminal Shell (Windows)

- The default shell is **PowerShell 5.1**.
- Use `;` to chain commands, **not** `&&` (`&&` is only supported in
  PowerShell 7+).
- The `#` character starts a comment in PowerShell. When git commit messages
  or other arguments need a literal `#`, use single-quoted strings or escape
  with a backtick (`` `# ``).

## Development & Execution

- **Background GUI Tasks:** Avoid launching interactive/GUI scripts (like `apoena.ps1`) in the background, since the agent cannot interact with the GUI and it locks global resources. If you must run the application for startup verification, always ensure you terminate/kill the background task immediately afterward to release the global mutex (`Global\ApoenaMutex`) and prevent blocking the user.

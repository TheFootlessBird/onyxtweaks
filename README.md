# ONYX Optimiser

A free, open-source Windows 10/11 optimiser for gaming and everyday speed: **2,000+ individually
reversible tweaks**, an AI "Tweak my PC" assistant, NVIDIA driver profiles, a Storage hub, a BIOS adviser
and network tools, in one portable app. MIT licensed. No accounts and no telemetry.

Everything that used to be paid (the 611 VIP tweaks, the BIOS adviser, the Storage hub, Deep Cleanup and
the network cleaner/optimiser) is included here and free.

## Download and run

1. Download the latest zip from [onyxtweaks.pages.dev](https://onyxtweaks.pages.dev/#download)
   (or **Code -> Download ZIP** on this page) and extract the whole folder. The site lists the zip's
   SHA-256 on its [Security page](https://onyxtweaks.pages.dev/security) so you can verify it.
2. Run `Optimiser.exe` and accept the UAC prompt. `Optimiser.bat` does the same thing if you prefer a script.
3. Nothing changes until you flip a switch, press **Apply recommended**, or confirm a cleanup.

Requirements: Windows 10 or 11 (x64), Windows PowerShell 5.1 (built in), administrator rights. winget
is needed for the App Store page, and internet access for downloads and the AI assistant.

## What's inside

| Page | What it does |
| --- | --- |
| Home | One-click recommended setup (desktop and laptop versions), 10 presets, live CPU/RAM/disk/network monitor, memory cleaner |
| Optimisations | 2,035 tweaks across power, CPU, GPU, memory, network, input, privacy, services, UI and storage, each with Safe / Medium / Risky tiers and its own revert |
| Tweak my PC (AI) | Describe your PC use in plain words; the assistant builds a plan from the catalog and every item is re-checked locally before it runs |
| Games | Per-game profiles (Fortnite, CS2, Rainbow Six Siege and more) and NVIDIA Profile Inspector latency tiers |
| Storage | Deep Cleanup (119 targets), privacy cleanup, large files, duplicates, space analyzer, project cleanup, startup items, maintenance and history |
| BIOS | Board- and socket-specific BIOS guidance (XMP/EXPO, Resizable BAR, C-states and so on) with ticks you can save |
| Network | Network cleaner, TCP optimiser, DNS switcher, DHCP refresh and a Wi-Fi / adapter fixer |
| Apps / Store / Tools / Design | App remover with trace cleanup, a winget store, external tools and desktop customisation |

## Safety

- Every tweak shows exactly what it runs: open the card's tooltip, or read it in `packs/` and `modules/`.
- Changes are logged and can be reverted from the Log page. Tweaks with no automatic revert are marked
  **One-way**.
- The **Risky** tier is opt-in only, and Apply recommended never stages it. Some Risky tweaks deliberately
  lower security (UAC, Windows Update, Defender) for people who want that trade-off. Read before you flip.
- Create a restore point first. The welcome screen has a one-click button for it.
- Use at your own risk. The software is provided "as is" under the MIT licence.

### What the AI assistant sends

"Tweak my PC" sends a summary of this PC to a public, keyless model endpoint (OVHcloud AI Endpoints, with
Kilo as a fallback): OS, CPU, GPU, RAM, disks, power plan, network adapters, installed apps, running
processes, startup entries, detected games, plus your answers and the tweak catalog. No account, name or
licence data is sent. The assistant only runs when you use it.

## If it won't start

- Extract the whole zip first (right-click > **Extract All**). Running from inside the zip loses settings.
- Start `Optimiser.exe` or `Optimiser.bat`. Avoid right-click > **Run with PowerShell**, which breaks on
  folder names that contain an apostrophe.
- Say Yes to the UAC prompt. If Windows asks for a different administrator's password, ONYX runs as that
  account and per-user tweaks change that account's settings, not yours (ONYX warns you).
- "Already running": only one copy can be open, so switch to the existing ONYX window.
- "Constrained Language" or a script-policy error means a work or school policy blocks PowerShell. ONYX
  can't run there; ask the PC's administrator.
- In a read-only folder (CD, network share, protected folder) ONYX keeps settings and logs in
  `%LOCALAPPDATA%\ONYX-Optimiser\data`. Folder names with `[ ]` or very long paths run through a short
  link in `%LOCALAPPDATA%\ONYX-Optimiser\run`, which you can delete any time.
- Errors are logged to `data\onyx-errors.log` (or the `%LOCALAPPDATA%` folder above). A damaged settings
  file is renamed to `*.corrupt` and ONYX starts fresh.

## Project layout

```
Optimiser.ps1      main program (PowerShell 5.1 + WPF): UI, catalog loader, tweak runner, self-test
Optimiser.exe      launcher (source in launcher/, build with launcher/build.ps1)
Optimiser.bat      script launcher (same effect as the exe)
modules/           feature modules: tweak catalogs (tweaks*.ps1, games.ps1 ...), storage, network,
                   BIOS adviser, AI assistant, app store, NVIDIA profiles
packs/             text tweak packs (### TWEAK blocks with NAME / CAT / RISK / APPLY / REVERT)
data/apps.json     app store catalog
tools/npi/         NVIDIA Profile Inspector (third party, MIT)
```

## Development

Run the headless self-test before every change you send. It builds the whole UI without showing it,
parses every payload and prints a summary. It never applies tweaks.

```powershell
powershell -NoProfile -STA -ExecutionPolicy Bypass -File Optimiser.ps1 -SelfTest
powershell -NoProfile -STA -ExecutionPolicy Bypass -File Optimiser.ps1 -StorageTest
powershell -NoProfile -STA -ExecutionPolicy Bypass -File Optimiser.ps1 -SelfTest -Snapshot .\shots
```

Expect `SELFTEST OK`, `AUDIT ... duplicate-ids=0 ... parse-errors=0`, `PAYLOAD LINT: hits=0` and, for the
storage test, `STORAGE-TEST: PASS`. `-Snapshot <dir>` renders every page to PNG.

Rules worth knowing before you edit:

- **Tweak IDs are positional.** Pack tweaks get `<pack>-<n>` in load order, and saved state and game
  profiles refer to them. Append new blocks at the end of a pack (or add a new pack that sorts last),
  and never reorder or delete blocks: retire one by replacing its payload with a `Write-Output` no-op.
- The duplicate filter drops a pack block whose registry values are all set by earlier blocks. Blocks
  marked `# DEDUPE: skip` are always kept, which is what keeps today's IDs stable.
- Keep `.ps1` files ASCII, or UTF-8 **with** a BOM. Windows PowerShell 5.1 reads BOM-less files as ANSI.
- `New-Item <registry key> -Force` on an existing key wipes it, so guard it with `Test-Path`.
- A payload line that starts with `FAILED:` or `ERROR:` marks the tweak as failed.

Issues and pull requests are welcome.

## Licence

MIT, see [LICENSE](LICENSE). Bundled and on-demand third-party tools keep their own licences, see
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

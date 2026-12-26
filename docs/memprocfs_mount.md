# MemProcFS mount procedure and troubleshooting (ku5p plugin)

## Prerequisites

| Item | Check |
|---|---|
| Npcap | Installed; `C:\Windows\System32\Npcap\wpcap.dll` exists |
| Device | `VEN_10EE:DEV_9034` shows up in the Npcap device list (e.g. `\Device\NPF_{...}`; run `python scripts/packet_pc.py --list` to find yours) |
| BME | PCI cmd `0x004` bit2 = 1 (check `reg 0x004` output of `ku5p_selftest.exe 0x2C0000000`) |
| IOMMU | OFF (rebooted after changing the setting) |
| Dokan v2 | `dokan2.dll` + driver (required for the `M:\` mount; install `Dokan_x64.msi` elevated if missing) |
| Plugin DLL | Copy `leechcore_device_ku5p.dll` into the **same folder as `leechcore.dll`** |

DLL resolution (as implemented in `leechcore.c`): `Util_GetPathLib()` (the directory of `leechcore.dll`)
+ `leechcore_device_` + the `-device` value + `.dll` -> `LoadLibrary` -> `GetProcAddress("LcPluginCreate")`.
`-device ku5p` resolves to the plugin.

## Steps

```powershell
# 1) Unpack a MemProcFS prebuilt release (leechcore.dll included)
#    https://github.com/ufrisk/MemProcFS/releases  e.g. memprocfs_xxx.zip -> C:\tools\memprocfs
# 2) Put the plugin next to leechcore.dll
copy <repo>\leechcore_device_ku5p\build\leechcore_device_ku5p.dll C:\tools\memprocfs\
# 3) Mount (foreground; Ctrl+C to stop)
cd C:\tools\memprocfs
memprocfs.exe -device ku5p -v
```

On success `M:\` appears with a process list under `M:\name\`, plus `M:\forensic\` and friends.

## What to expect (startup cost)

- Control-path ceiling is 15.5MB/s; LeechCore serialises LRU/threads (`fMultiThread=FALSE`).
- MemProcFS may read tens of thousands of pages at startup; taking about a minute is normal. Use `-v` for progress.
- Known UR pages (status=4 -> `f=FALSE`) are concentrated below 4GB (`0xA0000..`, `0x60000000..`). Seeing status=4 in
  the log is expected (MemProcFS treats the page as not-present).

## Troubleshooting quick table

| Symptom | Likely cause | Check / fix |
|---|---|---|
| `could not load device` / `unable to find device` | DLL in a different folder than `leechcore.dll` / wrong name | `dir C:\tools\memprocfs\leechcore_device_ku5p.dll`, check the spelling of `-device ku5p` |
| Plugin loads but open fails | No `wpcap.dll` / Npcap GUID mismatch | `ku5p_selftest.exe 0x2C0000000` prints `open failed: ...` -> set `KU5P_NPF_DEV` (or edit `KU5P_GUID_DEV_DEFAULT` in `ku5p_eth.c`); list devices with `python scripts/packet_pc.py --list` |
| `BME != 1` error | BME not set after a cold boot | Re-run the runbook (cold boot -> remove/scan -> BME=1). Check `0x004` bit2 |
| Empty or very thin process list | Outside the memmap / real RAM excluded / bad window state | `python scripts/remap_pc.py --list 0x100000000,0x2C0000000,0x208FFFF000` to see status=0; `ku5p_selftest.exe --mix` for the pipeline mapping |
| Reads timing out repeatedly | Wedge / status=1 timeout | Check whether `ku5p_selftest.exe 0x2C0000000` returns status=1. There is no RTL wedge mitigation; reload/reboot |
| `0x004 = 0x20100006` | Status.bit13 = Received Master Abort (sticky) | Harmless. BME check uses bit2 only. W1C clears it but is optional |
| Crashes right after mounting | Plugin memmap registration failed (`LcMemMap_AddRange` unresolved) | If `-v` shows `LcMemMap_AddRange not found`, use the `leechcore.dll` from the latest release |
| Loader error `0xc0000135` etc. | Missing MSVC runtime (`/MD` link) | Install the VC++ redistributable or rebuild with `/MT` |

## Isolation order

1. `ku5p_selftest.exe 0x2C0000000` -> raw transport (Npcap + 0xCAFE + window)
2. `ku5p_selftest.exe --mix` -> pipeline mapping (good/UR interleaved)
3. `memprocfs.exe -device ku5p -v` -> LeechCore plugin ABI (LcPluginCreate -> ReadScatter -> memmap)
4. Process enumeration -> contents of `M:\name\` and `M:\forensic\`

## Log

- Measured 2026-12-26 (verified by calling the VMM library directly):
  - `memprocfs.Vmm(['-device','ku5p'])` -> init **34.4 s**, `KU5P: opened (PCI command 0x004=20100006, BME=1)`
  - `process_list()` = **294 processes** (System/Registry/smss/wininit/svchost/notepad...)
  - notepad.exe pid 16000, DTB `0x128c1e9000` (matches the manual walk), VA `0xB7BA0FF6C0`
    -> `b'C\x00a\x00n\x00 \x00r\x00e\x00a\x00d\x00 \x00t\x00h\x00i\x00s\x00 \x00f\x00r\x00o\x00'`
    (UTF-16 "Can read this fro...") = process memory read through the real VMM.
  - The 30-40 s startup is slow VAD queries (`VAD: SLOW QUERY ... TIME: 3141ms`) and is expected.
- **2026-12-26 mount succeeded** (after installing Dokan v2, `MemProcFS.exe -device ku5p`):
  - `M:\` appeared (`pid/` 311 processes, `name/Notepad.exe-16000`, `sys/`, `forensic/`, `registry/`).
  - `M:\sys\computername.txt` = `<hostname>` (masked), `time-boot.txt` = 2026-12-25 20:42 UTC (consistent).
  - **`M:\name\Notepad.exe-16000\memory.vmem` seek(0xB7BA0FF6C0) -> `Can read this from KU5`**
    = the demo string retrieved through a mounted-file read. pid 16000 / DTB 0x128c1e9000 match the manual walk.
  - `cat win-path.txt` = `\Device\HarddiskVolume5\Program Files\WindowsApps\Microsoft.WindowsNotepad_...`
- `MemProcFS.exe -device ku5p -v` without Dokan exits silently with rc=1 after process enumeration (no error
  line in the log) - the one confusing pitfall. Cause: **Dokan (v2) not installed** - the MemProcFS README says
  "Mounting the file system requires the Dokany file system library". Installing Dokan v2
  (`Dokan_x64.msi`, v2.3.1.1000) elevated and re-running gives the `M:\` mount.
- Memmap registered by the plugin: `0x0..0xA0000` / `0x100000..0x48313000` / `0x100000000..0x2090000000`.

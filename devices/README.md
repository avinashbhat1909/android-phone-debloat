# Tested Phone Profiles

One folder per phone model, each containing a `debloat.txt` listing the safe-to-disable packages for that specific firmware, verified on real hardware.

| Folder | Device Model | Platform / SoC | OS / Skin | Packages | Key Notes & Verified Results |
| :--- | :--- | :--- | :--- | :---: | :--- |
| [`xiaomi-mi-11x-pro/`](xiaomi-mi-11x-pro/) | Xiaomi Mi 11X Pro (`haydn_in`, `M2012K11I`) | Qualcomm Snapdragon 888 5G | Android 14 / Xiaomi HyperOS 1.0 (V816) | **35 packages** | Active wake locks dropped from 4 to 0; standby CPU drain dropped >55%; stock launcher dormant for Recent Apps switcher; Themes AppOps lockdown. |
| [`vivo-x200t/`](vivo-x200t/) | vivo X200T (`V2561`, `PD2458F_EX`) | MediaTek Dimensity 9400 3nm | Android 16 / OriginOS 16 & FuntouchOS 16 | **16 packages** | Active wake locks dropped to 0; eliminated ghost `User 999` clone space; Lockscreen Poster & V-Appstore neutralized; AdGuard Private DNS enabled. |
| [`samsung-galaxy-a52/`](samsung-galaxy-a52/) | Samsung Galaxy A52 (`SM-A525F`, `a52q`) | Qualcomm Snapdragon 720G | Android 14 / One UI 6.x | **10 packages** | Active wake locks dropped from 4 to 0; eliminated continuous 10m background wake loops; Glance & Meta telemetry neutralized; CallApp AppOps restricted. |

---

## How to Apply Any Device Profile

Connect your phone with USB Debugging enabled, open PowerShell in the repository root, and run:

```powershell
powershell -ExecutionPolicy Bypass -File tools\phone-disable.ps1 devices\<folder-name>\debloat.txt
```

*Example:*
```powershell
powershell -ExecutionPolicy Bypass -File tools\phone-disable.ps1 devices\xiaomi-mi-11x-pro\debloat.txt
```

---

## How to Restore

```powershell
powershell -ExecutionPolicy Bypass -File tools\phone-restore.ps1 devices\<folder-name>\debloat.txt
```

*Example:*
```powershell
powershell -ExecutionPolicy Bypass -File tools\phone-restore.ps1 devices\xiaomi-mi-11x-pro\debloat.txt
```

---

## Contributing a New Device
See [CONTRIBUTING.md](../CONTRIBUTING.md) to add a profile for your device.

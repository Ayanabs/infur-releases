# Infur

Prebuilt binary releases and installers for **Infur**.

## Quick Install

### Linux / macOS
```bash
curl -fsSL https://raw.githubusercontent.com/Ayanabs/infur-releases/main/install.sh | sh
```

### Windows (PowerShell)
```powershell
irm https://raw.githubusercontent.com/Ayanabs/infur-releases/main/install.ps1 | iex
```

The installer automatically detects your OS, CPU architecture, SIMD capabilities, RAM, and NVIDIA GPU (VRAM & compute capability), downloads the matching verified binary, and configures your environment.

## Verify
```bash
infur --help
infur hw-probe
```
